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
  local image="$1"
  local raw
  raw="$(docker image inspect "$image" --format '{{json .}}')"
  printf '%s' "$raw" | jq -c --arg img "$image" '{
    image: $img,
    id: (.Id // ""),
    digest: ((.RepoDigests // [])[0] // ""),
    os: (.Os // ""),
    arch: (.Architecture // ""),
    variant: (.Variant // ""),
    size: (.Size // 0)
  }'
}

should_split=false
if (( SPLIT_SIZE_MB > 0 )) && [[ "$OUTPUT_MODE" == "release" || "$FORCE_SPLIT" == "true" ]]; then
  should_split=true
fi
split_threshold_bytes=$(( SPLIT_SIZE_MB * 1024 * 1024 ))

# Build archive record JSON line and store deliverable files in OUTPUT_DIR.
records_file="$(mktemp)"
trap 'rm -f "$records_file"' EXIT

record_and_maybe_split() {
  local archive_path="$1"
  local platform="$2"
  local arch_suffix="$3"
  local images_json="$4"
  local raw_size="$5"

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
  printf '=== Processing platform: %s (suffix: %s) ===\n' "$platform" "$arch_suffix"

  if [[ "$MERGE_IMAGES" == "true" ]] && (( ${#images[@]} > 1 )); then
    declare -a meta_entries=()
    total_raw_size=0
    for image in "${images[@]}"; do
      pull_image_with_diagnostics "$image" "$platform"
      info_json="$(inspect_image_json "$image")"
      meta_entries+=("$info_json")
      img_size="$(printf '%s' "$info_json" | jq -r '.size // 0')"
      total_raw_size=$(( total_raw_size + img_size ))
    done
    images_json="$(printf '%s\n' "${meta_entries[@]}" | jq -s '.')"
    archive_name="merged-${#images[@]}images-${arch_suffix}${ext}"
    archive_path="${OUTPUT_DIR}/${archive_name}"
    printf 'Saving %d merged images -> %s (compression: %s)\n' "${#images[@]}" "$archive_path" "$COMPRESSION"
    if ! docker save "${images[@]}" | compress_stream "$COMPRESSION" > "$archive_path"; then
      rm -f "$archive_path"
      printf 'Error: failed to save/compress merged images for %s\n' "$platform" >&2
      exit 1
    fi
    if [[ "$CLEANUP_DOCKER_IMAGES" == "true" ]]; then
      for image in "${images[@]}"; do
        docker rmi "$image" >/dev/null 2>&1 || true
      done
    fi
    record_and_maybe_split "$archive_path" "$platform" "$arch_suffix" "$images_json" "$total_raw_size"
  else
    for image in "${images[@]}"; do
      pull_image_with_diagnostics "$image" "$platform"
      info_json="$(inspect_image_json "$image")"
      images_json="$(printf '%s\n' "$info_json" | jq -s '.')"
      raw_size="$(printf '%s' "$info_json" | jq -r '.size // 0')"
      base_name="$(sanitize_image_filename "$image" "$arch_suffix")"
      archive_path="${OUTPUT_DIR}/${base_name}${ext}"
      printf 'Saving %s -> %s (compression: %s)\n' "$image" "$archive_path" "$COMPRESSION"
      if ! docker save "$image" | compress_stream "$COMPRESSION" > "$archive_path"; then
        rm -f "$archive_path"
        printf 'Error: failed to save/compress %s for %s\n' "$image" "$platform" >&2
        exit 1
      fi
      if [[ "$CLEANUP_DOCKER_IMAGES" == "true" ]]; then
        docker rmi "$image" >/dev/null 2>&1 || true
      fi
      record_and_maybe_split "$archive_path" "$platform" "$arch_suffix" "$images_json" "$raw_size"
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
  artifact_name="docker-$(sanitize_image_filename "${images[0]}" "$arch_label")"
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
