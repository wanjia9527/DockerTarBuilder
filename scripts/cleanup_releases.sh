#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

GH_REPOSITORY="$(trim_str "${GH_REPOSITORY-${GITHUB_REPOSITORY-}}")"
TAG_NAME="$(trim_str "${TAG_NAME-all}")"
OLDER_THAN_DAYS="$(trim_str "${OLDER_THAN_DAYS-30}")"
KEEP_LATEST_N="$(trim_str "${KEEP_LATEST_N-5}")"
DRY_RUN="$(to_lower "$(trim_str "${DRY_RUN-true}")")"
GH_BIN="${GH_BIN:-gh}"
NOW_EPOCH="$(trim_str "${NOW_EPOCH-}")"

if ! ( LC_ALL=C; [[ "$GH_REPOSITORY" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] ); then
  printf 'Error: invalid or missing GH_REPOSITORY: %s\n' "$GH_REPOSITORY" >&2
  exit 1
fi
if [[ ! "$OLDER_THAN_DAYS" =~ ^[0-9]+$ ]]; then
  printf 'Error: OLDER_THAN_DAYS must be a non-negative integer (got: %s).\n' "$OLDER_THAN_DAYS" >&2
  exit 1
fi
if [[ ! "$KEEP_LATEST_N" =~ ^[0-9]+$ ]]; then
  printf 'Error: KEEP_LATEST_N must be a non-negative integer (got: %s).\n' "$KEEP_LATEST_N" >&2
  exit 1
fi
if [[ "$DRY_RUN" != "true" && "$DRY_RUN" != "false" ]]; then
  printf 'Error: DRY_RUN must be true or false (got: %s).\n' "$DRY_RUN" >&2
  exit 1
fi
if [[ -z "$NOW_EPOCH" ]]; then
  NOW_EPOCH="$(date -u +%s)"
fi
if [[ ! "$NOW_EPOCH" =~ ^[0-9]+$ ]]; then
  printf 'Error: NOW_EPOCH must be a non-negative integer (got: %s).\n' "$NOW_EPOCH" >&2
  exit 1
fi

threshold_sec=$(( OLDER_THAN_DAYS * 86400 ))

# --paginate outputs one JSON array per page; merge with jq -s 'add // []'.
releases_json="$("$GH_BIN" api --paginate "repos/${GH_REPOSITORY}/releases" | jq -s 'add // []')"

filtered_releases="$(printf '%s' "$releases_json" | jq -c --arg tag "$TAG_NAME" '
  if ($tag | ascii_downcase) == "all" then
    [.[] | select((.tag_name // "") | startswith("DockerTarBuilder-"))]
  else
    [.[] | select((.tag_name // "") == $tag)]
  end
')"

release_count="$(printf '%s' "$filtered_releases" | jq 'length')"

deleted_count=0
freed_bytes=0
summary_rows=()

for (( r = 0; r < release_count; r++ )); do
  rel_tag="$(printf '%s' "$filtered_releases" | jq -r --argjson idx "$r" '.[$idx].tag_name')"
  # Sort assets newest first by updated_at (fallback created_at).
  sorted_assets="$(printf '%s' "$filtered_releases" | jq -c --argjson idx "$r" '
    .[$idx].assets | sort_by(.updated_at // .created_at // "") | reverse
  ')"
  asset_count="$(printf '%s' "$sorted_assets" | jq 'length')"

  for (( a = 0; a < asset_count; a++ )); do
    asset_id="$(printf '%s' "$sorted_assets" | jq -r --argjson idx "$a" '.[$idx].id')"
    asset_name="$(printf '%s' "$sorted_assets" | jq -r --argjson idx "$a" '.[$idx].name')"
    asset_size="$(printf '%s' "$sorted_assets" | jq -r --argjson idx "$a" '.[$idx].size // 0')"
    asset_updated="$(printf '%s' "$sorted_assets" | jq -r --argjson idx "$a" '.[$idx].updated_at // .[$idx].created_at // ""')"

    if (( a < KEEP_LATEST_N )); then
      summary_rows+=("| \`${rel_tag}\` | \`${asset_name}\` | $(human_size "$asset_size") | \`${asset_updated}\` | kept (latest ${KEEP_LATEST_N}) |")
      continue
    fi

    if [[ -z "$asset_updated" ]]; then
      summary_rows+=("| \`${rel_tag}\` | \`${asset_name}\` | $(human_size "$asset_size") | \`(empty)\` | kept (no timestamp) |")
      continue
    fi

    asset_epoch="$(date -u -d "$asset_updated" +%s)"
    age_sec=$(( NOW_EPOCH - asset_epoch ))

    if (( age_sec > threshold_sec )); then
      if [[ "$DRY_RUN" == "true" ]]; then
        printf '[DRY RUN] Would delete %s / %s (id=%s, size=%s, updated=%s)\n' \
          "$rel_tag" "$asset_name" "$asset_id" "$(human_size "$asset_size")" "$asset_updated"
        summary_rows+=("| \`${rel_tag}\` | \`${asset_name}\` | $(human_size "$asset_size") | \`${asset_updated}\` | would-delete |")
      else
        printf 'Deleting %s / %s (id=%s, size=%s, updated=%s)...\n' \
          "$rel_tag" "$asset_name" "$asset_id" "$(human_size "$asset_size")" "$asset_updated"
        "$GH_BIN" api -X DELETE "repos/${GH_REPOSITORY}/releases/assets/${asset_id}"
        summary_rows+=("| \`${rel_tag}\` | \`${asset_name}\` | $(human_size "$asset_size") | \`${asset_updated}\` | deleted |")
      fi
      deleted_count=$(( deleted_count + 1 ))
      freed_bytes=$(( freed_bytes + asset_size ))
    else
      summary_rows+=("| \`${rel_tag}\` | \`${asset_name}\` | $(human_size "$asset_size") | \`${asset_updated}\` | kept (within ${OLDER_THAN_DAYS}d) |")
    fi
  done
done

summary_md="$(mktemp)"
trap 'rm -f "$summary_md"' EXIT

{
  printf '## Release Asset Cleanup Summary\n\n'
  printf -- '- **Repository**: `%s`\n' "$GH_REPOSITORY"
  printf -- '- **Tag Filter**: `%s` | **Older Than**: `%s days` | **Keep Latest**: `%s` | **Dry Run**: `%s`\n' \
    "$TAG_NAME" "$OLDER_THAN_DAYS" "$KEEP_LATEST_N" "$DRY_RUN"
  if [[ "$DRY_RUN" == "true" ]]; then
    printf -- '- **Matched for Deletion (Dry Run)**: `%d` asset(s), `%s`\n\n' "$deleted_count" "$(human_size "$freed_bytes")"
  else
    printf -- '- **Deleted**: `%d` asset(s), `%s` freed\n\n' "$deleted_count" "$(human_size "$freed_bytes")"
  fi
  if (( ${#summary_rows[@]} > 0 )); then
    printf '| Tag | Asset | Size | Updated At | Action |\n'
    printf '| --- | --- | --- | --- | --- |\n'
    printf '%s\n' "${summary_rows[@]}"
  else
    printf 'No matching release assets found.\n'
  fi
} > "$summary_md"

cat "$summary_md"
if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_md" >> "$GITHUB_STEP_SUMMARY"
fi
