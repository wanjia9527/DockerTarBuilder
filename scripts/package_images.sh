#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

DOCKER_IMAGES="${DOCKER_IMAGES-}"
PLATFORMS="${PLATFORMS-}"
COMPRESSION="$(to_lower "$(trim_str "${COMPRESSION-gzip}")")"
MERGE_IMAGES="$(to_lower "$(trim_str "${MERGE_IMAGES-false}")")"
OUTPUT_MODE="$(to_lower "$(trim_str "${OUTPUT_MODE-release}")")"
SPLIT_SIZE_MB="$(trim_str "${SPLIT_SIZE_MB-1900}")"
FORCE_SPLIT="$(to_lower "$(trim_str "${FORCE_SPLIT-false}")")"
PULL_POLICY="$(to_lower "$(trim_str "${PULL_POLICY-always}")")"
CLEANUP_DOCKER_IMAGES="$(to_lower "$(trim_str "${CLEANUP_DOCKER_IMAGES-true}")")"
EXPORT_ENGINE="$(to_lower "$(trim_str "${EXPORT_ENGINE-docker}")")"
ARCHIVE_FORMAT="$(to_lower "$(trim_str "${ARCHIVE_FORMAT-docker-archive}")")"
SKOPEO_BIN="${SKOPEO_BIN:-skopeo}"
OUTPUT_DIR="$(trim_str "${OUTPUT_DIR-./dist}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
RELEASE_TAG="$(trim_str "${RELEASE_TAG-}")"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"

if [[ -z "$(trim_str "$DOCKER_IMAGES")" ]]; then
  printf 'Error: DOCKER_IMAGES is required.\n' >&2
  exit 1
fi
if [[ -z "$(trim_str "$PLATFORMS")" ]]; then
  printf 'Error: PLATFORMS is required.\n' >&2
  exit 1
fi
if [[ ! "$SPLIT_SIZE_MB" =~ ^[0-9]+$ ]]; then
  printf 'Error: SPLIT_SIZE_MB must be a non-negative integer (got: %s).\n' "$SPLIT_SIZE_MB" >&2
  exit 1
fi
if [[ "$OUTPUT_MODE" != "release" && "$OUTPUT_MODE" != "artifact" ]]; then
  printf 'Error: OUTPUT_MODE must be release or artifact (got: %s).\n' "$OUTPUT_MODE" >&2
  exit 1
fi
if [[ "$PULL_POLICY" != "always" && "$PULL_POLICY" != "if-not-present" && "$PULL_POLICY" != "never" ]]; then
  printf 'Error: PULL_POLICY must be always, if-not-present, or never (got: %s).\n' "$PULL_POLICY" >&2
  exit 1
fi
if [[ "$EXPORT_ENGINE" != "docker" && "$EXPORT_ENGINE" != "skopeo" ]]; then
  printf 'Error: EXPORT_ENGINE must be docker or skopeo (got: %s).\n' "$EXPORT_ENGINE" >&2
  exit 1
fi
if [[ "$ARCHIVE_FORMAT" != "docker-archive" && "$ARCHIVE_FORMAT" != "oci-archive" ]]; then
  printf 'Error: ARCHIVE_FORMAT must be docker-archive or oci-archive (got: %s).\n' "$ARCHIVE_FORMAT" >&2
  exit 1
fi
if [[ "$EXPORT_ENGINE" == "docker" && "$ARCHIVE_FORMAT" == "oci-archive" ]]; then
  printf 'Error: ARCHIVE_FORMAT=oci-archive requires EXPORT_ENGINE=skopeo.\n' >&2
  exit 1
fi
if [[ "$EXPORT_ENGINE" == "skopeo" ]] && ! command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
  printf 'Error: %s is required when EXPORT_ENGINE=skopeo but was not found on PATH.\n' "$SKOPEO_BIN" >&2
  exit 1
fi
if [[ -z "$OUTPUT_DIR" || "$OUTPUT_DIR" == "/" || -z "$META_DIR" || "$META_DIR" == "/" ]]; then
  printf 'Error: invalid OUTPUT_DIR or META_DIR.\n' >&2
  exit 1
fi

ext="$(compression_ext "$COMPRESSION")"

parsed_images="$("${SCRIPT_DIR}/parse_images.sh" "$DOCKER_IMAGES" "$WORKSPACE_ROOT")"
mapfile -t images <<< "$parsed_images"

# Parse and validate platforms.
normalized_platforms="${PLATFORMS//，/,}"
normalized_platforms="${normalized_platforms//$'\n'/,}"
normalized_platforms="${normalized_platforms//$'\t'/,}"
normalized_platforms="${normalized_platforms// /,}"
declare -a raw_platforms=()
IFS=',' read -r -a raw_platforms <<< "$normalized_platforms"
declare -A seen_platforms=()
declare -a platforms=()
for p in "${raw_platforms[@]}"; do
  p="$(to_lower "$(trim_str "$p")")"
  [[ -z "$p" ]] && continue
  if ! validate_platform "$p"; then
    printf 'Error: invalid platform: %s\n' "$p" >&2
    exit 1
  fi
  if [[ -z "${seen_platforms[$p]+x}" ]]; then
    seen_platforms["$p"]=1
    platforms+=("$p")
  fi
done

if (( ${#platforms[@]} == 0 )); then
  printf 'Error: no valid platforms found in PLATFORMS.\n' >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR" "$META_DIR"
find "$OUTPUT_DIR" -mindepth 1 -delete
find "$META_DIR" -mindepth 1 -delete

print_available_platforms() {
  local image="$1"
  local manifest_json available
  if ! manifest_json="$(docker manifest inspect "$image" 2>/dev/null)"; then
    printf 'Could not inspect manifest for %s (check image name, tag, network, or login credentials).\n' "$image" >&2
    return 0
  fi
  available="$(printf '%s' "$manifest_json" | jq -r '
    if .manifests then
      [.manifests[] | select(.platform.os != null and .platform.os != "unknown")
        | (.platform.os + "/" + .platform.architecture + (if .platform.variant then "/" + .platform.variant else "" end))]
      | unique | join(", ")
    elif .config then
      "single-arch manifest"
    else
      "unknown"
    end
  ' 2>/dev/null || printf 'unknown')"
  printf 'Available platforms for %s: %s\n' "$image" "$available" >&2
}

pull_image_with_diagnostics() {
  local image="$1"
  local platform="$2"

  case "$PULL_POLICY" in
    never)
      if ! docker image inspect "$image" >/dev/null 2>&1; then
        printf 'Error: PULL_POLICY=never and image %s is not present locally.\n' "$image" >&2
        return 1
      fi
      printf 'Using local image %s (PULL_POLICY=never)\n' "$image"
      ;;
    if-not-present)
      if docker image inspect "$image" >/dev/null 2>&1; then
        printf 'Using cached local image %s\n' "$image"
      else
        if ! retry_cmd 3 5 -- docker pull --platform "$platform" "$image"; then
          print_available_platforms "$image"
          return 1
        fi
      fi
      ;;
    always)
      if ! retry_cmd 3 5 -- docker pull --platform "$platform" "$image"; then
        print_available_platforms "$image"
        return 1
      fi
      ;;
  esac
}

inspect_image_json() {
  local src_image="$1"
  local dst_image="$2"
  local raw
  raw="$(docker image inspect "$src_image" --format '{{json .}}')"
  printf '%s' "$raw" | jq -c --arg img "$src_image" --arg saved_as "$dst_image" '{
    image: $img,
    saved_as: $saved_as,
    id: (.Id // ""),
    digest: ((.RepoDigests // [])[0] // ""),
    os: (.Os // ""),
    arch: (.Architecture // ""),
    variant: (.Variant // ""),
    size: (.Size // 0)
  }'
}

inspect_remote_skopeo_json() {
  local src_image="$1"
  local dst_image="$2"
  shift 2
  local -a gflags=("$@")
  local raw
  if raw="$("$SKOPEO_BIN" "${gflags[@]}" inspect --no-tags --retry-times 3 "docker://${src_image}" 2>/dev/null)"; then
    printf '%s' "$raw" | jq -c --arg img "$src_image" --arg saved_as "$dst_image" '{
      image: $img,
      saved_as: $saved_as,
      id: "",
      digest: (.Digest // ""),
      os: (.Os // ""),
      arch: (.Architecture // ""),
      variant: "",
      size: (([.LayersData[]?.Size // 0] | add) // 0)
    }'
  else
    jq -cn --arg img "$src_image" --arg saved_as "$dst_image" '{
      image: $img,
      saved_as: $saved_as,
      id: "",
      digest: "",
      os: "",
      arch: "",
      variant: "",
      size: 0
    }'
  fi
}

ensure_archive_tag() {
  local ref="$1"
  if [[ "$ref" == *"@"* ]]; then
    printf '%s' "$ref"
    return 0
  fi
  local last_segment="${ref##*/}"
  if [[ "$last_segment" == *":"* ]]; then
    printf '%s' "$ref"
  else
    printf '%s:latest' "$ref"
  fi
}

should_split=false
if (( SPLIT_SIZE_MB > 0 )) && [[ "$OUTPUT_MODE" == "release" || "$FORCE_SPLIT" == "true" ]]; then
  should_split=true
fi
split_threshold_bytes=$(( SPLIT_SIZE_MB * 1024 * 1024 ))

# Build archive record JSON line and store deliverable files in OUTPUT_DIR.
records_file="$(mktemp)"
declare -a tmp_cleanup=("$records_file")
cleanup_all() {
  local item
  for item in "${tmp_cleanup[@]-}"; do
    if [[ -n "$item" ]]; then
      rm -rf "$item"
    fi
  done
}
trap cleanup_all EXIT

record_and_maybe_split() {
  local archive_path="$1"
  local platform="$2"
  local arch_suffix="$3"
  local images_json="$4"
  local raw_size="$5"
  local rec_engine="$6"
  local rec_format="$7"

  local original_filename archive_size original_sha256
  original_filename="$(basename "$archive_path")"
  archive_size="$(stat -c%s "$archive_path")"
  original_sha256="$(sha256sum "$archive_path" | awk '{print $1}')"

  local split_flag=false
  local files_json="[]"

  if [[ "$should_split" == "true" ]] && (( archive_size > split_threshold_bytes )); then
    split_flag=true
    printf 'Splitting %s (%s > %s MiB threshold)...\n' "$original_filename" "$(human_size "$archive_size")" "$SPLIT_SIZE_MB"
    split -b "${SPLIT_SIZE_MB}M" -d -a 2 "$archive_path" "${archive_path}.part"
    rm -f "$archive_path"
    local part_entries=()
    local part_path part_name part_size part_sha
    for part_path in "${archive_path}.part"*; do
      part_name="$(basename "$part_path")"
      part_size="$(stat -c%s "$part_path")"
      part_sha="$(sha256sum "$part_path" | awk '{print $1}')"
      part_entries+=("$(jq -cn --arg name "$part_name" --argjson size "$part_size" --arg sha256 "$part_sha" '{name:$name,size:$size,sha256:$sha256}')")
    done
    files_json="$(printf '%s\n' "${part_entries[@]}" | jq -s '.')"
  else
    files_json="$(jq -cn --arg name "$original_filename" --argjson size "$archive_size" --arg sha256 "$original_sha256" '[{name:$name,size:$size,sha256:$sha256}]')"
  fi

  jq -cn \
    --arg platform "$platform" \
    --arg arch_suffix "$arch_suffix" \
    --arg compression "$COMPRESSION" \
    --arg engine "$rec_engine" \
    --arg archive_format "$rec_format" \
    --arg original_filename "$original_filename" \
    --argjson original_size "$archive_size" \
    --arg original_sha256 "$original_sha256" \
    --argjson raw_size "$raw_size" \
    --argjson split "$split_flag" \
    --argjson images "$images_json" \
    --argjson files "$files_json" \
    '{
      platform: $platform,
      arch_suffix: $arch_suffix,
      compression: $compression,
      engine: $engine,
      archive_format: $archive_format,
      original_filename: $original_filename,
      original_size: $original_size,
      original_sha256: $original_sha256,
      raw_size: $raw_size,
      split: $split,
      images: $images,
      files: $files
    }' >> "$records_file"
}

for platform in "${platforms[@]}"; do
  arch_suffix="$(platform_to_arch_suffix "$platform")"
  printf '=== Processing platform: %s (suffix: %s, engine: %s, format: %s) ===\n' \
    "$platform" "$arch_suffix" "$EXPORT_ENGINE" "$ARCHIVE_FORMAT"

  use_engine="$EXPORT_ENGINE"
  if [[ "$MERGE_IMAGES" == "true" ]] && (( ${#images[@]} > 1 )); then
    if [[ "$EXPORT_ENGINE" == "skopeo" ]]; then
      if [[ "$ARCHIVE_FORMAT" == "oci-archive" ]]; then
        printf 'Error: MERGE_IMAGES=true with multiple images is not supported for ARCHIVE_FORMAT=oci-archive.\n' >&2
        exit 1
      fi
      printf 'Note: MERGE_IMAGES=true with multiple images uses docker engine (skopeo exports single images).\n'
      use_engine="docker"
    fi
  fi

  if [[ "$MERGE_IMAGES" == "true" ]] && (( ${#images[@]} > 1 )); then
    declare -a meta_entries=()
    declare -a save_refs=()
    declare -a cleanup_refs=()
    total_raw_size=0
    for entry in "${images[@]}"; do
      IFS=$'\t' read -r src_img dst_img < <(split_image_retag "$entry")
      pull_image_with_diagnostics "$src_img" "$platform"
      info_json="$(inspect_image_json "$src_img" "$dst_img")"
      meta_entries+=("$info_json")
      img_size="$(printf '%s' "$info_json" | jq -r '.size // 0')"
      total_raw_size=$(( total_raw_size + img_size ))
      cleanup_refs+=("$src_img")
      if [[ "$dst_img" != "$src_img" ]]; then
        printf 'Retagging %s -> %s\n' "$src_img" "$dst_img"
        docker tag "$src_img" "$dst_img"
        cleanup_refs+=("$dst_img")
      fi
      save_refs+=("$dst_img")
    done
    images_json="$(printf '%s\n' "${meta_entries[@]}" | jq -s '.')"
    archive_name="merged-${#images[@]}images-${arch_suffix}${ext}"
    archive_path="${OUTPUT_DIR}/${archive_name}"
    printf 'Saving %d merged images -> %s (compression: %s)\n' "${#images[@]}" "$archive_path" "$COMPRESSION"
    if ! docker save "${save_refs[@]}" | compress_stream "$COMPRESSION" > "$archive_path"; then
      rm -f "$archive_path"
      printf 'Error: failed to save/compress merged images for %s\n' "$platform" >&2
      exit 1
    fi
    if [[ "$CLEANUP_DOCKER_IMAGES" == "true" ]]; then
      for ref in "${cleanup_refs[@]}"; do
        docker rmi "$ref" >/dev/null 2>&1 || true
      done
    fi
    record_and_maybe_split "$archive_path" "$platform" "$arch_suffix" "$images_json" "$total_raw_size" "$use_engine" "docker-archive"
  else
    for entry in "${images[@]}"; do
      IFS=$'\t' read -r src_img dst_img < <(split_image_retag "$entry")
      base_name="$(sanitize_image_filename "$dst_img" "$arch_suffix")"
      if [[ "$use_engine" == "skopeo" ]]; then
        IFS=$'\t' read -r p_os p_arch p_var < <(split_platform_parts "$platform")
        declare -a skopeo_global=(--override-os "$p_os" --override-arch "$p_arch")
        if [[ -n "${p_var-}" ]]; then
          skopeo_global+=(--override-variant "$p_var")
        fi

        src_transport=""
        case "$PULL_POLICY" in
          never)
            if ! docker image inspect "$src_img" >/dev/null 2>&1; then
              printf 'Error: PULL_POLICY=never and image %s is not present locally.\n' "$src_img" >&2
              exit 1
            fi
            src_transport="docker-daemon:${src_img}"
            info_json="$(inspect_image_json "$src_img" "$dst_img")"
            ;;
          if-not-present)
            if docker image inspect "$src_img" >/dev/null 2>&1; then
              src_transport="docker-daemon:${src_img}"
              info_json="$(inspect_image_json "$src_img" "$dst_img")"
            else
              src_transport="docker://${src_img}"
              info_json="$(inspect_remote_skopeo_json "$src_img" "$dst_img" "${skopeo_global[@]}")"
            fi
            ;;
          always)
            src_transport="docker://${src_img}"
            info_json="$(inspect_remote_skopeo_json "$src_img" "$dst_img" "${skopeo_global[@]}")"
            ;;
        esac

        images_json="$(printf '%s\n' "$info_json" | jq -s '.')"
        raw_size="$(printf '%s' "$info_json" | jq -r '.size // 0')"

        if [[ "$ARCHIVE_FORMAT" == "oci-archive" ]]; then
          archive_path="${OUTPUT_DIR}/${base_name}-oci${ext}"
        else
          archive_path="${OUTPUT_DIR}/${base_name}${ext}"
        fi

        tmp_skopeo_dir="$(mktemp -d)"
        tmp_cleanup+=("$tmp_skopeo_dir")
        tmp_tar="${tmp_skopeo_dir}/image.tar"
        archive_tag="$(ensure_archive_tag "$dst_img")"
        dest_transport="${ARCHIVE_FORMAT}:${tmp_tar}:${archive_tag}"

        printf 'Exporting %s -> %s via skopeo (%s -> %s)\n' "$src_img" "$archive_path" "$src_transport" "$ARCHIVE_FORMAT"
        if ! "$SKOPEO_BIN" "${skopeo_global[@]}" copy --retry-times 3 "$src_transport" "$dest_transport"; then
          rm -rf "$tmp_skopeo_dir"
          printf 'Error: skopeo export failed for %s (%s)\n' "$src_img" "$platform" >&2
          exit 1
        fi
        if ! compress_stream "$COMPRESSION" < "$tmp_tar" > "$archive_path"; then
          rm -f "$archive_path"
          rm -rf "$tmp_skopeo_dir"
          printf 'Error: compression failed for %s (%s)\n' "$src_img" "$platform" >&2
          exit 1
        fi
        rm -rf "$tmp_skopeo_dir"

        if [[ "$CLEANUP_DOCKER_IMAGES" == "true" && "$src_transport" == docker-daemon:* ]]; then
          docker rmi "$src_img" >/dev/null 2>&1 || true
        fi
        record_and_maybe_split "$archive_path" "$platform" "$arch_suffix" "$images_json" "$raw_size" "skopeo" "$ARCHIVE_FORMAT"
      else
        pull_image_with_diagnostics "$src_img" "$platform"
        info_json="$(inspect_image_json "$src_img" "$dst_img")"
        images_json="$(printf '%s\n' "$info_json" | jq -s '.')"
        raw_size="$(printf '%s' "$info_json" | jq -r '.size // 0')"
        save_target="$src_img"
        if [[ "$dst_img" != "$src_img" ]]; then
          printf 'Retagging %s -> %s\n' "$src_img" "$dst_img"
          docker tag "$src_img" "$dst_img"
          save_target="$dst_img"
        fi
        archive_path="${OUTPUT_DIR}/${base_name}${ext}"
        printf 'Saving %s (as %s) -> %s (compression: %s)\n' "$src_img" "$save_target" "$archive_path" "$COMPRESSION"
        if ! docker save "$save_target" | compress_stream "$COMPRESSION" > "$archive_path"; then
          rm -f "$archive_path"
          printf 'Error: failed to save/compress %s for %s\n' "$src_img" "$platform" >&2
          exit 1
        fi
        if [[ "$CLEANUP_DOCKER_IMAGES" == "true" ]]; then
          docker rmi "$src_img" >/dev/null 2>&1 || true
          if [[ "$dst_img" != "$src_img" ]]; then
            docker rmi "$dst_img" >/dev/null 2>&1 || true
          fi
        fi
        record_and_maybe_split "$archive_path" "$platform" "$arch_suffix" "$images_json" "$raw_size" "docker" "docker-archive"
      fi
    done
  fi
done

platforms_csv="$(IFS=','; printf '%s' "${platforms[*]}")"
if [[ -n "$RELEASE_TAG" ]]; then
  final_release_tag="$RELEASE_TAG"
else
  final_release_tag="$(platform_to_release_tag "$platforms_csv")"
fi

if (( ${#platforms[@]} > 1 )); then
  tag_label="MULTI"
  arch_label="multi"
else
  arch_label="$(platform_to_arch_suffix "${platforms[0]}")"
  tag_label="$(to_upper "$arch_label")"
fi

build_time_utc="$(date -u +'%Y-%m-%d %H:%M:%S UTC')"
build_time_cn="$(TZ='Asia/Shanghai' date +'%Y-%m-%d %H:%M')"
release_name="${build_time_cn} Build (${tag_label})"

mapfile -t deliverable_files < <(find "$OUTPUT_DIR" -maxdepth 1 -type f | sort)
file_count="${#deliverable_files[@]}"
single_file_path=""
if (( file_count == 1 )); then
  single_file_path="${deliverable_files[0]}"
fi

if (( ${#images[@]} == 1 && ${#platforms[@]} == 1 )); then
  IFS=$'\t' read -r _single_src single_dst < <(split_image_retag "${images[0]}")
  artifact_name="docker-$(sanitize_image_filename "$single_dst" "$arch_label")"
else
  artifact_name="docker-${#images[@]}images-${arch_label}-$(date -u +'%Y%m%d-%H%M%S')"
fi
# GitHub artifact names must stay concise and avoid problematic characters.
artifact_name="${artifact_name:0:100}"

archives_json="$(jq -s '.' "$records_file")"
platforms_json="$(printf '%s\n' "${platforms[@]}" | jq -R '.' | jq -s '.')"

jq -n \
  --arg repository "${GITHUB_REPOSITORY-wanjia9527/DockerTarBuilder}" \
  --arg build_time_utc "$build_time_utc" \
  --arg build_time_cn "$build_time_cn" \
  --arg output_mode "$OUTPUT_MODE" \
  --arg compression "$COMPRESSION" \
  --arg engine "$EXPORT_ENGINE" \
  --arg archive_format "$ARCHIVE_FORMAT" \
  --argjson merge_images "$( [[ "$MERGE_IMAGES" == "true" ]] && printf 'true' || printf 'false' )" \
  --argjson split_size_mb "$SPLIT_SIZE_MB" \
  --arg release_tag "$final_release_tag" \
  --arg release_name "$release_name" \
  --arg artifact_name "$artifact_name" \
  --argjson file_count "$file_count" \
  --arg single_file_path "$single_file_path" \
  --argjson platforms "$platforms_json" \
  --argjson archives "$archives_json" \
  '{
    repository: $repository,
    build_time_utc: $build_time_utc,
    build_time_cn: $build_time_cn,
    output_mode: $output_mode,
    compression: $compression,
    engine: $engine,
    archive_format: $archive_format,
    merge_images: $merge_images,
    split_size_mb: $split_size_mb,
    release_tag: $release_tag,
    release_name: $release_name,
    artifact_name: $artifact_name,
    file_count: $file_count,
    single_file_path: $single_file_path,
    platforms: $platforms,
    archives: $archives
  }' > "${META_DIR}/metadata.json"

printf 'Packaged %d deliverable file(s) into %s (metadata: %s/metadata.json)\n' "$file_count" "$OUTPUT_DIR" "$META_DIR"

if [[ -n "${GITHUB_OUTPUT-}" ]]; then
  {
    printf 'file_count=%s\n' "$file_count"
    printf 'single_file_path=%s\n' "$single_file_path"
    printf 'artifact_name=%s\n' "$artifact_name"
    printf 'release_tag=%s\n' "$final_release_tag"
    printf 'release_name=%s\n' "$release_name"
  } >> "$GITHUB_OUTPUT"
fi
