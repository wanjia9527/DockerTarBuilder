#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

WATCHLIST_FILE="$(trim_str "${WATCHLIST_FILE-watchlist.yml}")"
TARGET_REGISTRY="$(trim_str "${TARGET_REGISTRY-ghcr.io}")"
TARGET_NAMESPACE="$(trim_str "${TARGET_NAMESPACE-}")"
TARGET_USERNAME="${TARGET_USERNAME-}"
TARGET_PASSWORD="${TARGET_PASSWORD-}"
SOURCE_REGISTRY="$(trim_str "${SOURCE_REGISTRY-docker.io}")"
SOURCE_USERNAME="${SOURCE_USERNAME-}"
SOURCE_PASSWORD="${SOURCE_PASSWORD-}"
FORCE_SYNC="$(to_lower "$(trim_str "${FORCE_SYNC-false}")")"
DRY_RUN="$(to_lower "$(trim_str "${DRY_RUN-false}")")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
SKOPEO_BIN="${SKOPEO_BIN:-skopeo}"

if [[ ! -f "$WATCHLIST_FILE" ]]; then
  printf 'Error: watchlist file not found: %s\n' "$WATCHLIST_FILE" >&2
  exit 1
fi
if [[ -z "$TARGET_REGISTRY" || -z "$TARGET_NAMESPACE" ]]; then
  printf 'Error: TARGET_REGISTRY and TARGET_NAMESPACE are required.\n' >&2
  exit 1
fi
if [[ "$DRY_RUN" != "true" ]] && ! command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
  printf 'Error: %s not found on PATH.\n' "$SKOPEO_BIN" >&2
  exit 1
fi

yq_to_json() {
  local file="$1"
  local yq_ver
  yq_ver="$(yq --version 2>&1 || true)"
  if printf '%s' "$yq_ver" | grep -qi 'mikefarah'; then
    yq eval -o=json '.' "$file"
  else
    yq '.' "$file"
  fi
}

watchlist_json="$(yq_to_json "$WATCHLIST_FILE")"
default_platform="$(printf '%s' "$watchlist_json" | jq -r '.defaults.platform // "all"')"
default_preserve="$(printf '%s' "$watchlist_json" | jq -r 'if (.defaults.preserve_path // false) then "true" else "false" end')"
item_count="$(printf '%s' "$watchlist_json" | jq '(.images // []) | length')"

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

get_image_digest() {
  local ref="$1"
  local platform="$2"
  shift 2
  local -a gflags=("$@")
  if [[ "$platform" == "all" ]]; then
    local raw_manifest hex
    if raw_manifest="$("$SKOPEO_BIN" inspect --raw --retry-times 3 "docker://${ref}" 2>/dev/null)" && [[ -n "$raw_manifest" ]]; then
      hex="$(printf '%s' "$raw_manifest" | sha256sum | awk '{print $1}')"
      printf 'sha256:%s' "$hex"
    fi
  else
    "$SKOPEO_BIN" "${gflags[@]}" inspect --no-tags --retry-times 3 --format '{{.Digest}}' "docker://${ref}" 2>/dev/null || true
  fi
}

resolve_watchlist_dest() {
  local src="$1"
  local preserve="$2"
  local target_name="$3"
  if [[ -z "$target_name" ]]; then
    compute_target_image "$src" "$TARGET_REGISTRY" "$TARGET_NAMESPACE" "$preserve"
    return 0
  fi
  local name_part="$target_name"
  local suffix=""
  if [[ "$name_part" == *"@"* ]]; then
    suffix="@${name_part#*@}"
    name_part="${name_part%%@*}"
  else
    local last_seg="${name_part##*/}"
    if [[ "$last_seg" == *":"* ]]; then
      suffix=":${last_seg##*:}"
      name_part="${name_part%:*}"
    else
      suffix=":latest"
    fi
  fi
  if [[ "$name_part" == *"/"* ]]; then
    local first_seg="${name_part%%/*}"
    if [[ "$first_seg" == *"."* || "$first_seg" == *":"* || "$first_seg" == "localhost" ]]; then
      printf '%s/%s%s' "$(to_lower "$first_seg")" "$(to_lower "${name_part#*/}")" "$suffix"
      return 0
    fi
  fi
  local reg_lower ns_lower
  reg_lower="$(to_lower "${TARGET_REGISTRY%/}")"
  ns_lower="$(to_lower "${TARGET_NAMESPACE#/}")"
  ns_lower="${ns_lower%/}"
  printf '%s/%s/%s%s' "$reg_lower" "$ns_lower" "$(to_lower "${name_part#/}")" "$suffix"
}

summary_file="${META_DIR}/watchlist-summary.md"
{
  printf '## Scheduled Watchlist Sync Summary\n\n'
  printf -- '- **Watchlist**: `%s` | **Target**: `%s/%s`\n' "$WATCHLIST_FILE" "$(to_lower "$TARGET_REGISTRY")" "$(to_lower "$TARGET_NAMESPACE")"
  printf -- '- **Force Sync**: `%s` | **Dry Run**: `%s`\n\n' "$FORCE_SYNC" "$DRY_RUN"
  printf '| Source | Destination | Platform | Digest | Status |\n'
  printf '| --- | --- | --- | --- | --- |\n'
} > "$summary_file"

synced=0
skipped=0
would_sync=0

for (( i = 0; i < item_count; i++ )); do
  enabled="$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" 'if (.images[$idx].enabled == false) then "false" else "true" end')"
  source_img="$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" '.images[$idx].source // ""')")"
  if [[ "$enabled" != "true" ]]; then
    printf 'Skipping disabled watchlist entry: %s\n' "$source_img"
    continue
  fi
  if ! validate_image_ref "$source_img"; then
    printf 'Error: invalid watchlist source image: %s\n' "$source_img" >&2
    exit 1
  fi

  plat="$(to_lower "$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" --arg dp "$default_platform" '.images[$idx].platform // $dp')")")"
  preserve="$(to_lower "$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" --arg dpr "$default_preserve" 'if has("images") and (.images[$idx] | has("preserve_path")) then (if .images[$idx].preserve_path then "true" else "false" end) else $dpr end')")")"
  target_name="$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" '.images[$idx].target_name // ""')")"

  if [[ "$plat" != "all" ]] && ! validate_platform "$plat"; then
    printf 'Error: invalid platform for %s: %s\n' "$source_img" "$plat" >&2
    exit 1
  fi
  if [[ -n "$target_name" ]] && ! validate_image_ref "$target_name"; then
    printf 'Error: invalid target_name for %s: %s\n' "$source_img" "$target_name" >&2
    exit 1
  fi

  dest_img="$(resolve_watchlist_dest "$source_img" "$preserve" "$target_name")"

  declare -a global_flags=()
  declare -a copy_flags=()
  if [[ "$plat" == "all" ]]; then
    copy_flags=(--all)
  else
    IFS=$'\t' read -r p_os p_arch p_variant < <(split_platform_parts "$plat")
    global_flags=(--override-os "$p_os" --override-arch "$p_arch")
    if [[ -n "${p_variant-}" ]]; then
      global_flags+=(--override-variant "$p_variant")
    fi
  fi

  src_digest=""
  dst_digest=""
  short_digest="-"
  if [[ "$FORCE_SYNC" != "true" ]] && command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
    src_digest="$(get_image_digest "$source_img" "$plat" "${global_flags[@]}")"
    dst_digest="$(get_image_digest "$dest_img" "$plat" "${global_flags[@]}")"
    if [[ -n "$src_digest" ]]; then
      short_digest="${src_digest:0:19}..."
    fi
    if [[ -n "$src_digest" && -n "$dst_digest" && "$src_digest" == "$dst_digest" ]]; then
      printf 'Up-to-date, skipping %s -> %s (%s)\n' "$source_img" "$dest_img" "$src_digest"
      printf '| `%s` | `%s` | `%s` | `%s` | skipped (up-to-date) |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
      skipped=$(( skipped + 1 ))
      continue
    fi
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    printf '[DRY RUN] Would sync %s -> %s (%s)\n' "$source_img" "$dest_img" "$plat"
    printf '| `%s` | `%s` | `%s` | `%s` | would-sync |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
    would_sync=$(( would_sync + 1 ))
  else
    printf 'Syncing %s -> %s (%s)\n' "$source_img" "$dest_img" "$plat"
    "$SKOPEO_BIN" "${global_flags[@]}" copy --retry-times 3 "${copy_flags[@]}" "docker://${source_img}" "docker://${dest_img}"
    printf '| `%s` | `%s` | `%s` | `%s` | synced |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
    synced=$(( synced + 1 ))
  fi
done

printf '\nTotals: synced=%d, skipped=%d, would_sync=%d\n' "$synced" "$skipped" "$would_sync" >> "$summary_file"

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Watchlist summary written to %s\n' "$summary_file"
