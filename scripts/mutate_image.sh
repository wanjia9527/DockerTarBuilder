#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

CRANE_BIN="${CRANE_BIN:-crane}"
SOURCE_IMAGE="$(trim_str "${SOURCE_IMAGE-}")"
TARGET_IMAGE="$(trim_str "${TARGET_IMAGE-}")"
PLATFORM="$(to_lower "$(trim_str "${PLATFORM-linux/amd64}")")"
ENV_VARS="${ENV_VARS-}"
LABELS="${LABELS-}"
ENTRYPOINT="${ENTRYPOINT-}"
CMD="${CMD-}"
WORKDIR="$(trim_str "${WORKDIR-}")"
IMAGE_USER="$(trim_str "${IMAGE_USER-}")"
APPEND_FILES_DIR="$(trim_str "${APPEND_FILES_DIR-}")"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
OUTPUT_MODE="$(to_lower "$(trim_str "${OUTPUT_MODE-registry}")")"
COMPRESSION="$(to_lower "$(trim_str "${COMPRESSION-gzip}")")"
SPLIT_SIZE_MB="$(trim_str "${SPLIT_SIZE_MB-1900}")"
OUTPUT_DIR="$(trim_str "${OUTPUT_DIR-./dist}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
RELEASE_TAG="$(trim_str "${RELEASE_TAG-}")"

if ! validate_image_ref "$SOURCE_IMAGE"; then
  printf 'Error: invalid or empty SOURCE_IMAGE: %s\n' "$SOURCE_IMAGE" >&2
  exit 1
fi
if ! validate_image_ref "$TARGET_IMAGE"; then
  printf 'Error: invalid or empty TARGET_IMAGE: %s\n' "$TARGET_IMAGE" >&2
  exit 1
fi
if ! validate_platform "$PLATFORM"; then
  printf 'Error: invalid PLATFORM: %s\n' "$PLATFORM" >&2
  exit 1
fi
if [[ "$OUTPUT_MODE" != "registry" && "$OUTPUT_MODE" != "release" && "$OUTPUT_MODE" != "artifact" ]]; then
  printf 'Error: OUTPUT_MODE must be registry, release, or artifact (got: %s).\n' "$OUTPUT_MODE" >&2
  exit 1
fi
if [[ ! "$SPLIT_SIZE_MB" =~ ^[0-9]+$ ]]; then
  printf 'Error: SPLIT_SIZE_MB must be a non-negative integer (got: %s).\n' "$SPLIT_SIZE_MB" >&2
  exit 1
fi

ext="$(compression_ext "$COMPRESSION")"

resolve_within_root() {
  local root_dir="$1"
  local rel_path="$2"
  python3 - "$root_dir" "$rel_path" <<'PY'
import os
import sys

root_real = os.path.realpath(sys.argv[1])
candidate = sys.argv[2]
target_real = os.path.realpath(os.path.join(root_real, candidate))
try:
    common = os.path.commonpath([root_real, target_real])
except ValueError:
    sys.exit(3)
if common != root_real:
    sys.exit(3)
print(target_real)
PY
}

tmp_dir="$(mktemp -d)"
cleanup() {
  if [[ -n "$tmp_dir" && -d "$tmp_dir" ]]; then
    rm -rf "$tmp_dir"
  fi
}
trap cleanup EXIT

declare -a mutate_args=(--platform "$PLATFORM")
declare -a applied_changes=()

if [[ -n "$(trim_str "$ENV_VARS")" ]]; then
  normalized_env="${ENV_VARS//$'\r'/}"
  normalized_env="${normalized_env//$'\n'/,}"
  normalized_env="${normalized_env//，/,}"
  declare -a raw_env=()
  IFS=',' read -r -a raw_env <<< "$normalized_env"
  for pair in "${raw_env[@]}"; do
    pair="$(trim_str "$pair")"
    [[ -z "$pair" ]] && continue
    if [[ "$pair" != *"="* ]]; then
      printf 'Error: invalid ENV_VARS entry (expected KEY=VALUE): %s\n' "$pair" >&2
      exit 1
    fi
    key="${pair%%=*}"
    if ! ( LC_ALL=C; [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ); then
      printf 'Error: invalid ENV_VARS key: %s\n' "$key" >&2
      exit 1
    fi
    mutate_args+=(--env "$pair")
    applied_changes+=("env: ${key}")
  done
fi

if [[ -n "$(trim_str "$LABELS")" ]]; then
  normalized_labels="${LABELS//$'\r'/}"
  normalized_labels="${normalized_labels//$'\n'/,}"
  normalized_labels="${normalized_labels//，/,}"
  declare -a raw_labels=()
  IFS=',' read -r -a raw_labels <<< "$normalized_labels"
  for pair in "${raw_labels[@]}"; do
    pair="$(trim_str "$pair")"
    [[ -z "$pair" ]] && continue
    if [[ "$pair" != *"="* ]]; then
      printf 'Error: invalid LABELS entry (expected KEY=VALUE): %s\n' "$pair" >&2
      exit 1
    fi
    key="${pair%%=*}"
    if [[ -z "$key" ]] || ! ( LC_ALL=C; [[ "$key" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] ); then
      printf 'Error: invalid LABELS key: %s\n' "$key" >&2
      exit 1
    fi
    mutate_args+=(--label "$pair")
    applied_changes+=("label: ${key}")
  done
fi

if [[ -n "$(trim_str "$ENTRYPOINT")" ]]; then
  mutate_args+=(--entrypoint "$ENTRYPOINT")
  applied_changes+=("entrypoint: ${ENTRYPOINT}")
fi
if [[ -n "$(trim_str "$CMD")" ]]; then
  mutate_args+=(--cmd "$CMD")
  applied_changes+=("cmd: ${CMD}")
fi
if [[ -n "$WORKDIR" ]]; then
  mutate_args+=(--workdir "$WORKDIR")
  applied_changes+=("workdir: ${WORKDIR}")
fi
if [[ -n "$IMAGE_USER" ]]; then
  mutate_args+=(--user "$IMAGE_USER")
  applied_changes+=("user: ${IMAGE_USER}")
fi

if [[ -n "$APPEND_FILES_DIR" ]]; then
  if ! append_abs="$(resolve_within_root "$WORKSPACE_ROOT" "$APPEND_FILES_DIR")"; then
    printf 'Error: APPEND_FILES_DIR escapes WORKSPACE_ROOT: %s\n' "$APPEND_FILES_DIR" >&2
    exit 1
  fi
  if [[ ! -d "$append_abs" ]]; then
    printf 'Error: APPEND_FILES_DIR does not exist or is not a directory: %s\n' "$APPEND_FILES_DIR" >&2
    exit 1
  fi
  append_tar="${tmp_dir}/append-layer.tar"
  tar -C "$append_abs" -cf "$append_tar" .
  mutate_args+=(--append "$append_tar")
  applied_changes+=("append: ${APPEND_FILES_DIR}")
fi

mkdir -p "$META_DIR"

printf 'Mutating %s -> %s (%s) using crane...\n' "$SOURCE_IMAGE" "$TARGET_IMAGE" "$PLATFORM"
"$CRANE_BIN" mutate "$SOURCE_IMAGE" -t "$TARGET_IMAGE" "${mutate_args[@]}"

if [[ "$OUTPUT_MODE" == "registry" ]]; then
  summary_file="${META_DIR}/mutate-summary.md"
  {
    printf '## Daemonless Image Mutation Summary\n\n'
    printf -- '- **Source Image**: `%s`\n' "$SOURCE_IMAGE"
    printf -- '- **Target Image**: `%s`\n' "$TARGET_IMAGE"
    printf -- '- **Platform**: `%s`\n' "$PLATFORM"
    printf -- '- **Output Mode**: `registry`\n'
    if (( ${#applied_changes[@]} > 0 )); then
      printf -- '- **Mutations**: %s\n' "$(IFS=', '; printf '%s' "${applied_changes[*]}")"
    fi
    printf '\n```bash\ndocker pull %s\n```\n' "$TARGET_IMAGE"
  } > "$summary_file"

  if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
    cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [[ -n "${GITHUB_OUTPUT-}" ]]; then
    {
      printf 'source_image=%s\n' "$SOURCE_IMAGE"
      printf 'target_image=%s\n' "$TARGET_IMAGE"
      printf 'platform=%s\n' "$PLATFORM"
      printf 'output_mode=registry\n'
      printf 'file_count=0\n'
    } >> "$GITHUB_OUTPUT"
  fi
  printf 'Mutated image pushed directly to registry: %s\n' "$TARGET_IMAGE"
  exit 0
fi

# Offline archive export (release or artifact)
mkdir -p "$OUTPUT_DIR"
arch_suffix="$(platform_to_arch_suffix "$PLATFORM")"
base_name="$(sanitize_image_filename "$TARGET_IMAGE" "$arch_suffix")"
raw_tar="${tmp_dir}/image.tar"
archive_path="${OUTPUT_DIR}/${base_name}${ext}"

printf 'Pulling mutated image %s (%s) for offline packaging...\n' "$TARGET_IMAGE" "$PLATFORM"
"$CRANE_BIN" pull --platform "$PLATFORM" "$TARGET_IMAGE" "$raw_tar"

if [[ ! -f "$raw_tar" ]]; then
  printf 'Error: crane pull did not produce tarball: %s\n' "$raw_tar" >&2
  exit 1
fi

raw_size="$(wc -c < "$raw_tar" | tr -d '[:space:]')"

printf 'Compressing -> %s (compression: %s)\n' "$archive_path" "$COMPRESSION"
if ! compress_stream "$COMPRESSION" < "$raw_tar" > "$archive_path"; then
  rm -f "$archive_path"
  printf 'Error: failed to compress mutated image archive: %s\n' "$archive_path" >&2
  exit 1
fi

original_filename="$(basename "$archive_path")"
original_size="$(wc -c < "$archive_path" | tr -d '[:space:]')"
original_sha256="$(sha256sum "$archive_path" | awk '{print $1}')"

is_split=false
files_json="[]"
if (( SPLIT_SIZE_MB > 0 )); then
  split_limit_bytes=$(( SPLIT_SIZE_MB * 1024 * 1024 ))
  if (( original_size > split_limit_bytes )); then
    is_split=true
    printf 'Archive %s (%d bytes) exceeds %d MiB; splitting...\n' "$original_filename" "$original_size" "$SPLIT_SIZE_MB"
    split -b "${SPLIT_SIZE_MB}m" -d -a 2 "$archive_path" "${archive_path}.part"
    rm -f "$archive_path"
    mapfile -t parts < <(find "$OUTPUT_DIR" -maxdepth 1 -type f -name "${original_filename}.part*" | sort)
    files_tmp="${tmp_dir}/files.jsonl"
    : > "$files_tmp"
    for part in "${parts[@]}"; do
      part_name="$(basename "$part")"
      part_size="$(wc -c < "$part" | tr -d '[:space:]')"
      part_sha="$(sha256sum "$part" | awk '{print $1}')"
      jq -n \
        --arg name "$part_name" \
        --argjson size "$part_size" \
        --arg sha256 "$part_sha" \
        '{name: $name, size: $size, sha256: $sha256}' >> "$files_tmp"
    done
    files_json="$(jq -s '.' "$files_tmp")"
  fi
fi

if [[ "$is_split" == "false" ]]; then
  files_json="$(jq -n \
    --arg name "$original_filename" \
    --argjson size "$original_size" \
    --arg sha256 "$original_sha256" \
    '[{name: $name, size: $size, sha256: $sha256}]')"
fi

final_release_tag="$RELEASE_TAG"
if [[ -z "$final_release_tag" ]]; then
  final_release_tag="$(platform_to_release_tag "$PLATFORM")"
fi

build_time_utc="$(date -u +'%Y-%m-%d %H:%M:%S UTC')"
build_time_cn="$(TZ='Asia/Shanghai' date +'%Y-%m-%d %H:%M')"
tag_label="$(to_upper "$arch_suffix")"
release_name="${build_time_cn} Mutate (${tag_label})"

mapfile -t deliverable_files < <(find "$OUTPUT_DIR" -maxdepth 1 -type f | sort)
file_count="${#deliverable_files[@]}"
single_file_path=""
if (( file_count == 1 )); then
  single_file_path="${deliverable_files[0]}"
fi

artifact_name="docker-${base_name}"
artifact_name="${artifact_name:0:100}"

images_json="$(jq -n \
  --arg src "$SOURCE_IMAGE" \
  --arg dst "$TARGET_IMAGE" \
  --argjson size "$raw_size" \
  '[{image: $src, saved_as: $dst, size: $size}]')"

archives_json="$(jq -n \
  --arg platform "$PLATFORM" \
  --arg arch_suffix "$arch_suffix" \
  --arg archive_format "docker-archive" \
  --arg compression "$COMPRESSION" \
  --arg original_filename "$original_filename" \
  --argjson original_size "$original_size" \
  --arg original_sha256 "$original_sha256" \
  --argjson raw_size "$raw_size" \
  --argjson split "$is_split" \
  --argjson images "$images_json" \
  --argjson files "$files_json" \
  '[{
    platform: $platform,
    arch_suffix: $arch_suffix,
    archive_format: $archive_format,
    compression: $compression,
    original_filename: $original_filename,
    original_size: $original_size,
    original_sha256: $original_sha256,
    raw_size: $raw_size,
    split: $split,
    images: $images,
    files: $files
  }]')"

platforms_json="$(jq -n --arg p "$PLATFORM" '[$p]')"

jq -n \
  --arg repository "${GITHUB_REPOSITORY-wanjia9527/DockerTarBuilder}" \
  --arg build_time_utc "$build_time_utc" \
  --arg build_time_cn "$build_time_cn" \
  --arg output_mode "$OUTPUT_MODE" \
  --arg compression "$COMPRESSION" \
  --arg engine "crane" \
  --arg archive_format "docker-archive" \
  --argjson merge_images false \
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

if [[ -n "${GITHUB_OUTPUT-}" ]]; then
  {
    printf 'file_count=%s\n' "$file_count"
    printf 'single_file_path=%s\n' "$single_file_path"
    printf 'artifact_name=%s\n' "$artifact_name"
    printf 'release_tag=%s\n' "$final_release_tag"
    printf 'release_name=%s\n' "$release_name"
    printf 'target_image=%s\n' "$TARGET_IMAGE"
  } >> "$GITHUB_OUTPUT"
fi

printf 'Packaged mutated image into %s (%d file(s), metadata: %s/metadata.json)\n' "$OUTPUT_DIR" "$file_count" "$META_DIR"
