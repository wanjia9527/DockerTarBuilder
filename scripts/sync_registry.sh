#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

DOCKER_IMAGES="${DOCKER_IMAGES-}"
TARGET_REGISTRY="$(trim_str "${TARGET_REGISTRY-}")"
TARGET_NAMESPACE="$(trim_str "${TARGET_NAMESPACE-}")"
PLATFORM="$(to_lower "$(trim_str "${PLATFORM-all}")")"
PRESERVE_PATH="$(to_lower "$(trim_str "${PRESERVE_PATH-false}")")"
SOURCE_REGISTRY="$(trim_str "${SOURCE_REGISTRY-docker.io}")"
SOURCE_USERNAME="${SOURCE_USERNAME-}"
SOURCE_PASSWORD="${SOURCE_PASSWORD-}"
TARGET_USERNAME="${TARGET_USERNAME-}"
TARGET_PASSWORD="${TARGET_PASSWORD-}"
DRY_RUN="$(to_lower "$(trim_str "${DRY_RUN-false}")")"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
SKOPEO_BIN="${SKOPEO_BIN:-skopeo}"

if [[ -z "$(trim_str "$DOCKER_IMAGES")" ]]; then
  printf 'Error: DOCKER_IMAGES is required.\n' >&2
  exit 1
fi
if [[ -z "$TARGET_REGISTRY" ]]; then
  printf 'Error: TARGET_REGISTRY is required.\n' >&2
  exit 1
fi
if [[ -z "$TARGET_NAMESPACE" ]]; then
  printf 'Error: TARGET_NAMESPACE is required.\n' >&2
  exit 1
fi
if [[ "$PLATFORM" != "all" ]] && ! validate_platform "$PLATFORM"; then
  printf 'Error: invalid PLATFORM: %s (expected "all" or os/arch[/variant]).\n' "$PLATFORM" >&2
  exit 1
fi
if [[ "$DRY_RUN" != "true" ]] && ! command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
  printf 'Error: %s not found on PATH.\n' "$SKOPEO_BIN" >&2
  exit 1
fi

parsed_images="$("${SCRIPT_DIR}/parse_images.sh" "$DOCKER_IMAGES" "$WORKSPACE_ROOT")"
mapfile -t images <<< "$parsed_images"

mkdir -p "$META_DIR"

if [[ "$DRY_RUN" != "true" ]]; then
  if [[ -n "$SOURCE_USERNAME" && -n "$SOURCE_PASSWORD" ]]; then
    printf 'Logging in to source registry: %s\n' "$SOURCE_REGISTRY"
    printf '%s' "$SOURCE_PASSWORD" | "$SKOPEO_BIN" login "$SOURCE_REGISTRY" -u "$SOURCE_USERNAME" --password-stdin
  fi
  if [[ -n "$TARGET_USERNAME" && -n "$TARGET_PASSWORD" ]]; then
    printf 'Logging in to target registry: %s\n' "$TARGET_REGISTRY"
    printf '%s' "$TARGET_PASSWORD" | "$SKOPEO_BIN" login "$TARGET_REGISTRY" -u "$TARGET_USERNAME" --password-stdin
  fi
fi

declare -a global_flags=()
declare -a copy_flags=()
if [[ "$PLATFORM" == "all" ]]; then
  copy_flags=(--all)
else
  IFS=$'\t' read -r p_os p_arch p_variant < <(split_platform_parts "$PLATFORM")
  global_flags=(--override-os "$p_os" --override-arch "$p_arch")
  if [[ -n "${p_variant-}" ]]; then
    global_flags+=(--override-variant "$p_variant")
  fi
fi

resolve_sync_dest() {
  local src_img="$1"
  local dst_override="$2"
  if [[ "$dst_override" == "$src_img" ]]; then
    compute_target_image "$src_img" "$TARGET_REGISTRY" "$TARGET_NAMESPACE" "$PRESERVE_PATH"
    return 0
  fi

  local name_part="$dst_override"
  local suffix=""
  if [[ "$name_part" == *"@"* ]]; then
    suffix="@${name_part#*@}"
    name_part="${name_part%%@*}"
  else
    local last_segment="${name_part##*/}"
    if [[ "$last_segment" == *":"* ]]; then
      suffix=":${last_segment##*:}"
      name_part="${name_part%:*}"
    else
      suffix=":latest"
    fi
  fi

  if [[ "$name_part" == *"/"* ]]; then
    local first_segment="${name_part%%/*}"
    if [[ "$first_segment" == *"."* || "$first_segment" == *":"* || "$first_segment" == "localhost" ]]; then
      local rest="${name_part#*/}"
      printf '%s/%s%s' "$(to_lower "$first_segment")" "$(to_lower "$rest")" "$suffix"
      return 0
    fi
  fi

  local reg_lower ns_lower
  reg_lower="$(to_lower "${TARGET_REGISTRY%/}")"
  ns_lower="$(to_lower "${TARGET_NAMESPACE#/}")"
  ns_lower="${ns_lower%/}"
  name_part="$(to_lower "${name_part#/}")"
  printf '%s/%s/%s%s' "$reg_lower" "$ns_lower" "$name_part" "$suffix"
}

summary_file="${META_DIR}/sync-summary.md"
{
  printf '## Registry Sync Summary\n\n'
  printf -- '- **Target Registry**: `%s`\n' "$(to_lower "$TARGET_REGISTRY")"
  printf -- '- **Namespace**: `%s`\n' "$(to_lower "$TARGET_NAMESPACE")"
  printf -- '- **Platform**: `%s` | **Preserve Path**: `%s` | **Dry Run**: `%s`\n\n' "$PLATFORM" "$PRESERVE_PATH" "$DRY_RUN"
  printf '| Source Image | Destination Image | Status |\n'
  printf '| --- | --- | --- |\n'
} > "$summary_file"

declare -a pull_commands=()
for entry in "${images[@]}"; do
  IFS=$'\t' read -r src_img dst_override < <(split_image_retag "$entry")
  dest="$(resolve_sync_dest "$src_img" "$dst_override")"
  printf 'Syncing %s -> %s (platform: %s)\n' "$src_img" "$dest" "$PLATFORM"
  if [[ "$DRY_RUN" == "true" ]]; then
    printf '[DRY RUN] %s %s copy --retry-times 3 %s docker://%s docker://%s\n' \
      "$SKOPEO_BIN" "${global_flags[*]}" "${copy_flags[*]}" "$src_img" "$dest"
    status="dry-run"
  else
    "$SKOPEO_BIN" "${global_flags[@]}" copy --retry-times 3 "${copy_flags[@]}" "docker://${src_img}" "docker://${dest}"
    status="synced"
  fi
  printf '| `%s` | `%s` | %s |\n' "$src_img" "$dest" "$status" >> "$summary_file"
  pull_commands+=("docker pull ${dest}"$'\n'"docker tag ${dest} ${src_img}")
done

{
  printf '\n### Pull & Retag Commands\n\n```bash\n'
  for block in "${pull_commands[@]}"; do
    printf '%s\n\n' "$block"
  done
  printf '```\n'
} >> "$summary_file"

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Sync summary written to %s\n' "$summary_file"
