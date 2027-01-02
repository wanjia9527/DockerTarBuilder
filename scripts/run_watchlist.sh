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
EXPORT_RELEASE="$(to_lower "$(trim_str "${EXPORT_RELEASE-}")")"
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
default_export_release="$(printf '%s' "$watchlist_json" | jq -r 'if (.defaults.export_release // false) then "true" else "false" end')"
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

strip_image_tag_or_digest() {
  local ref="$1"
  if [[ "$ref" == *"@"* ]]; then
    ref="${ref%%@*}"
  else
    local last_seg="${ref##*/}"
    if [[ "$last_seg" == *":"* ]]; then
      ref="${ref%:*}"
    fi
  fi
  printf '%s' "$ref"
}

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
updated_images_file="${META_DIR}/updated-images.txt"
result_json_file="${META_DIR}/watchlist-result.json"

: > "$updated_images_file"

{
  printf '## Scheduled Watchlist Sync Summary\n\n'
  printf -- '- **Watchlist**: `%s` | **Target**: `%s/%s`\n' "$WATCHLIST_FILE" "$(to_lower "$TARGET_REGISTRY")" "$(to_lower "$TARGET_NAMESPACE")"
  printf -- '- **Force Sync**: `%s` | **Dry Run**: `%s`\n\n' "$FORCE_SYNC" "$DRY_RUN"
  printf '| Source | Destination | Platform | Digest | Status |\n'
  printf '| --- | --- | --- | --- | --- |\n'
} > "$summary_file"

total=0
synced=0
skipped=0
would_sync=0
failed=0
updated_items_jsonl="$(mktemp)"
release_candidates_jsonl="$(mktemp)"
trap 'rm -f "$updated_items_jsonl" "$release_candidates_jsonl"' EXIT

process_watchlist_entry() {
  local source_img="$1"
  local plat="$2"
  local preserve="$3"
  local target_name="$4"
  local item_export_release="$5"

  if ! validate_image_ref "$source_img"; then
    printf 'Error: invalid watchlist source image: %s\n' "$source_img" >&2
    exit 1
  fi
  if [[ -n "$target_name" ]] && ! validate_image_ref "$target_name"; then
    printf 'Error: invalid target_name for %s: %s\n' "$source_img" "$target_name" >&2
    exit 1
  fi

  local dest_img
  dest_img="$(resolve_watchlist_dest "$source_img" "$preserve" "$target_name")"

  local -a global_flags=()
  local -a copy_flags=()
  if [[ "$plat" == "all" ]]; then
    copy_flags=(--all)
  else
    local p_os="" p_arch="" p_variant=""
    IFS=$'\t' read -r p_os p_arch p_variant < <(split_platform_parts "$plat")
    global_flags=(--override-os "$p_os" --override-arch "$p_arch")
    if [[ -n "${p_variant-}" ]]; then
      global_flags+=(--override-variant "$p_variant")
    fi
  fi

  total=$(( total + 1 ))

  local src_digest=""
  local dst_digest=""
  local short_digest="-"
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
      return 0
    fi
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    printf '[DRY RUN] Would sync %s -> %s (%s)\n' "$source_img" "$dest_img" "$plat"
    printf '| `%s` | `%s` | `%s` | `%s` | would-sync |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
    would_sync=$(( would_sync + 1 ))
    return 0
  fi

  printf 'Syncing %s -> %s (%s)\n' "$source_img" "$dest_img" "$plat"
  if "$SKOPEO_BIN" "${global_flags[@]}" copy --retry-times 3 "${copy_flags[@]}" "docker://${source_img}" "docker://${dest_img}"; then
    printf '| `%s` | `%s` | `%s` | `%s` | synced |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
    synced=$(( synced + 1 ))

    local export_entry="$source_img"
    if [[ -n "$target_name" ]]; then
      export_entry="${source_img}=>${target_name}"
    fi
    printf '%s\n' "$export_entry" >> "$updated_images_file"

    local is_export_bool="false"
    if [[ "$item_export_release" == "true" || "$EXPORT_RELEASE" == "true" ]]; then
      is_export_bool="true"
      jq -n --arg e "$export_entry" '$e' >> "$release_candidates_jsonl"
    fi

    jq -n \
      --arg source "$source_img" \
      --arg destination "$dest_img" \
      --arg platform "$plat" \
      --arg digest "${src_digest}" \
      --argjson export_release "$is_export_bool" \
      '{source: $source, destination: $destination, platform: $platform, digest: $digest, export_release: $export_release}' \
      >> "$updated_items_jsonl"
  else
    printf 'Error: failed to sync %s -> %s\n' "$source_img" "$dest_img" >&2
    printf '| `%s` | `%s` | `%s` | `%s` | failed |\n' "$source_img" "$dest_img" "$plat" "$short_digest" >> "$summary_file"
    failed=$(( failed + 1 ))
  fi
}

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
  item_export_release="$(to_lower "$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" --arg der "$default_export_release" 'if has("images") and (.images[$idx] | has("export_release")) then (if .images[$idx].export_release then "true" else "false" end) else $der end')")")"
  target_name="$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" '.images[$idx].target_name // ""')")"
  tag_pattern="$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" '.images[$idx].tag_pattern // ""')")"
  max_tags="$(trim_str "$(printf '%s' "$watchlist_json" | jq -r --argjson idx "$i" '.images[$idx].max_tags // 3')")"

  if [[ "$plat" != "all" ]] && ! validate_platform "$plat"; then
    printf 'Error: invalid platform for %s: %s\n' "$source_img" "$plat" >&2
    exit 1
  fi
  if [[ -n "$target_name" ]] && ! validate_image_ref "$target_name"; then
    printf 'Error: invalid target_name for %s: %s\n' "$source_img" "$target_name" >&2
    exit 1
  fi

  if [[ -n "$tag_pattern" ]]; then
    if [[ ! "$max_tags" =~ ^[1-9][0-9]*$ ]]; then
      printf 'Error: max_tags must be an integer >= 1 for %s (got: %s)\n' "$source_img" "$max_tags" >&2
      exit 1
    fi
    repo_base="$(strip_image_tag_or_digest "$source_img")"
    target_base=""
    if [[ -n "$target_name" ]]; then
      target_base="$(strip_image_tag_or_digest "$target_name")"
    fi

    if ! command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
      printf 'Warning: %s not found; cannot discover tags for %s\n' "$SKOPEO_BIN" "$repo_base" >&2
      continue
    fi

    if ! tags_json="$("$SKOPEO_BIN" list-tags "docker://${repo_base}" 2>/dev/null)"; then
      printf 'Error: failed to list tags for %s\n' "$repo_base" >&2
      printf '| `%s` | `-` | `%s` | `-` | failed (list-tags) |\n' "$repo_base" "$plat" >> "$summary_file"
      total=$(( total + 1 ))
      failed=$(( failed + 1 ))
      continue
    fi

    mapfile -t matched_tags < <(
      printf '%s' "$tags_json" \
        | jq -r '.Tags[]?' \
        | grep -E -- "$tag_pattern" \
        | sort -Vu \
        | tail -n "$max_tags" || true
    )

    if (( ${#matched_tags[@]} == 0 )); then
      printf 'No tags matched pattern %s for %s\n' "$tag_pattern" "$repo_base"
      printf '| `%s` | `-` | `%s` | `-` | skipped (no matching tags) |\n' "${repo_base} (${tag_pattern})" "$plat" >> "$summary_file"
      continue
    fi

    for discovered_tag in "${matched_tags[@]}"; do
      [[ -z "$discovered_tag" ]] && continue
      expanded_source="${repo_base}:${discovered_tag}"
      expanded_target=""
      if [[ -n "$target_base" ]]; then
        expanded_target="${target_base}:${discovered_tag}"
      fi
      process_watchlist_entry "$expanded_source" "$plat" "$preserve" "$expanded_target" "$item_export_release"
    done
  else
    process_watchlist_entry "$source_img" "$plat" "$preserve" "$target_name" "$item_export_release"
  fi
done

printf '\nTotals: total=%d, synced=%d, skipped=%d, would_sync=%d, failed=%d\n' "$total" "$synced" "$skipped" "$would_sync" "$failed" >> "$summary_file"

dry_run_bool="false"
if [[ "$DRY_RUN" == "true" ]]; then
  dry_run_bool="true"
fi

jq -n \
  --argjson total "$total" \
  --argjson synced "$synced" \
  --argjson skipped "$skipped" \
  --argjson would_sync "$would_sync" \
  --argjson failed "$failed" \
  --argjson dry_run "$dry_run_bool" \
  --slurpfile updated_items "$updated_items_jsonl" \
  --slurpfile release_candidates "$release_candidates_jsonl" \
  '{
    total: $total,
    synced: $synced,
    skipped: $skipped,
    would_sync: $would_sync,
    failed: $failed,
    dry_run: $dry_run,
    updated_items: $updated_items,
    release_candidates: $release_candidates
  }' > "$result_json_file"

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Watchlist summary written to %s\n' "$summary_file"
printf 'Watchlist result JSON written to %s\n' "$result_json_file"

if (( failed > 0 )); then
  exit 1
fi
