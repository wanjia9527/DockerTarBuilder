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

declare -a platform_flags=()
if [[ "$PLATFORM" == "all" ]]; then
  platform_flags=(--all)
else
  IFS='/' read -r p_os p_arch p_variant <<< "$PLATFORM"
  platform_flags=(--override-os "$p_os" --override-arch "$p_arch")
  if [[ -n "${p_variant-}" ]]; then
    platform_flags+=(--override-variant "$p_variant")
  fi
fi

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
for image in "${images[@]}"; do
  dest="$(compute_target_image "$image" "$TARGET_REGISTRY" "$TARGET_NAMESPACE" "$PRESERVE_PATH")"
  printf 'Syncing %s -> %s (platform: %s)\n' "$image" "$dest" "$PLATFORM"
  if [[ "$DRY_RUN" == "true" ]]; then
    printf '[DRY RUN] %s copy --retry-times 3 %s docker://%s docker://%s\n' \
      "$SKOPEO_BIN" "${platform_flags[*]}" "$image" "$dest"
    status="dry-run"
  else
    "$SKOPEO_BIN" copy --retry-times 3 "${platform_flags[@]}" "docker://${image}" "docker://${dest}"
    status="synced"
  fi
  printf '| `%s` | `%s` | %s |\n' "$image" "$dest" "$status" >> "$summary_file"
  pull_commands+=("docker pull ${dest}"$'\n'"docker tag ${dest} ${image}")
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
