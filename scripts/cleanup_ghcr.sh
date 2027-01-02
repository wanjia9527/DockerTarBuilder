#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

GH_REPOSITORY="$(trim_str "${GH_REPOSITORY-${GITHUB_REPOSITORY-}}")"
OWNER="$(trim_str "${OWNER-${GH_OWNER-${GITHUB_REPOSITORY_OWNER-}}}")"
if [[ -z "$OWNER" && "$GH_REPOSITORY" == *"/"* ]]; then
  OWNER="${GH_REPOSITORY%%/*}"
fi
OWNER_TYPE="$(to_lower "$(trim_str "${OWNER_TYPE-auto}")")"
PACKAGE_NAMES="$(trim_str "${PACKAGE_NAMES-all}")"
OLDER_THAN_DAYS="$(trim_str "${OLDER_THAN_DAYS-30}")"
KEEP_LATEST_N="$(trim_str "${KEEP_LATEST_N-5}")"
UNTAGGED_ONLY="$(to_lower "$(trim_str "${UNTAGGED_ONLY-true}")")"
DRY_RUN="$(to_lower "$(trim_str "${DRY_RUN-true}")")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
GH_BIN="${GH_BIN:-gh}"
NOW_EPOCH="$(trim_str "${NOW_EPOCH-}")"

if ! ( LC_ALL=C; [[ "$OWNER" =~ ^[A-Za-z0-9._-]+$ ]] ); then
  printf 'Error: invalid or missing OWNER: %s\n' "$OWNER" >&2
  exit 1
fi
if [[ "$OWNER_TYPE" != "auto" && "$OWNER_TYPE" != "user" && "$OWNER_TYPE" != "org" ]]; then
  printf 'Error: OWNER_TYPE must be auto, user, or org (got: %s).\n' "$OWNER_TYPE" >&2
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
if [[ "$UNTAGGED_ONLY" != "true" && "$UNTAGGED_ONLY" != "false" ]]; then
  printf 'Error: UNTAGGED_ONLY must be true or false (got: %s).\n' "$UNTAGGED_ONLY" >&2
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

mkdir -p "$META_DIR"
threshold_sec=$(( OLDER_THAN_DAYS * 86400 ))

url_encode_slash() {
  local s="$1"
  printf '%s' "${s//\//%2F}"
}

api_base=""
packages_json="[]"
fetch_packages() {
  local kind="$1"
  local base=""
  if [[ "$kind" == "user" ]]; then
    base="users/${OWNER}"
  else
    base="orgs/${OWNER}"
  fi
  local out
  if out="$("$GH_BIN" api --paginate "${base}/packages?package_type=container" 2>/dev/null | jq -s 'add // []')"; then
    api_base="$base"
    packages_json="$out"
    return 0
  fi
  return 1
}

if [[ "$OWNER_TYPE" == "user" ]]; then
  fetch_packages "user" || { printf 'Error: failed to list GHCR packages for user %s\n' "$OWNER" >&2; exit 1; }
elif [[ "$OWNER_TYPE" == "org" ]]; then
  fetch_packages "org" || { printf 'Error: failed to list GHCR packages for org %s\n' "$OWNER" >&2; exit 1; }
else
  if ! fetch_packages "user"; then
    fetch_packages "org" || { printf 'Error: failed to list GHCR packages for user or org %s\n' "$OWNER" >&2; exit 1; }
  fi
fi

# Build list of target package names.
declare -a target_packages=()
if [[ "$(to_lower "$PACKAGE_NAMES")" == "all" ]]; then
  mapfile -t target_packages < <(printf '%s' "$packages_json" | jq -r '.[]?.name // empty' | sort -u)
else
  normalized_pkgs="${PACKAGE_NAMES//$'\n'/,}"
  normalized_pkgs="${normalized_pkgs//，/,}"
  IFS=',' read -r -a raw_pkgs <<< "$normalized_pkgs"
  for p in "${raw_pkgs[@]}"; do
    p="$(trim_str "$p")"
    [[ -z "$p" ]] && continue
    target_packages+=("$p")
  done
fi

deleted_count=0
kept_count=0
summary_rows=()

for pkg in "${target_packages[@]}"; do
  pkg_enc="$(url_encode_slash "$pkg")"
  if ! versions_json="$("$GH_BIN" api --paginate "${api_base}/packages/container/${pkg_enc}/versions" 2>/dev/null | jq -s 'add // []')"; then
    printf 'Warning: failed to list versions for package %s\n' "$pkg" >&2
    summary_rows+=("| \`${pkg}\` | \`-\` | \`-\` | \`-\` | error (list versions) |")
    continue
  fi

  sorted_versions="$(printf '%s' "$versions_json" | jq -c 'sort_by(.updated_at // .created_at // "") | reverse')"
  ver_count="$(printf '%s' "$sorted_versions" | jq 'length')"

  for (( v = 0; v < ver_count; v++ )); do
    ver_id="$(printf '%s' "$sorted_versions" | jq -r --argjson idx "$v" '.[$idx].id')"
    ver_name="$(printf '%s' "$sorted_versions" | jq -r --argjson idx "$v" '.[$idx].name // "-"')"
    ver_updated="$(printf '%s' "$sorted_versions" | jq -r --argjson idx "$v" '.[$idx].updated_at // .[$idx].created_at // ""')"
    tag_count="$(printf '%s' "$sorted_versions" | jq -r --argjson idx "$v" '((.[$idx].metadata.container.tags // []) | length)')"
    tag_label="$(printf '%s' "$sorted_versions" | jq -r --argjson idx "$v" 'if ((.[$idx].metadata.container.tags // []) | length) > 0 then ((.[$idx].metadata.container.tags // []) | join(", ")) else "(untagged)" end')"

    short_name="$ver_name"
    if (( ${#short_name} > 22 )); then
      short_name="${short_name:0:19}..."
    fi

    if (( v < KEEP_LATEST_N )); then
      kept_count=$(( kept_count + 1 ))
      summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`${ver_updated}\` | kept (latest ${KEEP_LATEST_N}) |")
      continue
    fi

    if [[ "$UNTAGGED_ONLY" == "true" ]] && (( tag_count > 0 )); then
      kept_count=$(( kept_count + 1 ))
      summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`${ver_updated}\` | kept (tagged) |")
      continue
    fi

    if [[ -z "$ver_updated" ]]; then
      kept_count=$(( kept_count + 1 ))
      summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`(empty)\` | kept (no timestamp) |")
      continue
    fi

    ver_epoch="$(date -u -d "$ver_updated" +%s)"
    age_sec=$(( NOW_EPOCH - ver_epoch ))

    if (( age_sec > threshold_sec )); then
      if [[ "$DRY_RUN" == "true" ]]; then
        printf '[DRY RUN] Would delete %s version id=%s (%s, updated=%s)\n' "$pkg" "$ver_id" "$tag_label" "$ver_updated"
        summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`${ver_updated}\` | would-delete |")
      else
        printf 'Deleting %s version id=%s (%s, updated=%s)...\n' "$pkg" "$ver_id" "$tag_label" "$ver_updated"
        "$GH_BIN" api --method DELETE "${api_base}/packages/container/${pkg_enc}/versions/${ver_id}"
        summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`${ver_updated}\` | deleted |")
      fi
      deleted_count=$(( deleted_count + 1 ))
    else
      kept_count=$(( kept_count + 1 ))
      summary_rows+=("| \`${pkg}\` | \`${short_name}\` | \`${tag_label}\` | \`${ver_updated}\` | kept (within ${OLDER_THAN_DAYS}d) |")
    fi
  done
done

summary_file="${META_DIR}/ghcr-cleanup-summary.md"
{
  printf '## GHCR Package Cleanup Summary\n\n'
  printf -- '- **Owner**: `%s` (`%s`)\n' "$OWNER" "$api_base"
  printf -- '- **Packages**: `%s` | **Untagged Only**: `%s` | **Older Than**: `%s days` | **Keep Latest**: `%s` | **Dry Run**: `%s`\n' \
    "$PACKAGE_NAMES" "$UNTAGGED_ONLY" "$OLDER_THAN_DAYS" "$KEEP_LATEST_N" "$DRY_RUN"
  if [[ "$DRY_RUN" == "true" ]]; then
    printf -- '- **Matched for Deletion (Dry Run)**: `%d` version(s) | **Kept**: `%d`\n\n' "$deleted_count" "$kept_count"
  else
    printf -- '- **Deleted**: `%d` version(s) | **Kept**: `%d`\n\n' "$deleted_count" "$kept_count"
  fi
  if (( ${#summary_rows[@]} > 0 )); then
    printf '| Package | Version | Tags | Updated At | Action |\n'
    printf '| --- | --- | --- | --- | --- |\n'
    printf '%s\n' "${summary_rows[@]}"
  else
    printf 'No matching GHCR package versions found.\n'
  fi
} > "$summary_file"

cat "$summary_file"
if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi
