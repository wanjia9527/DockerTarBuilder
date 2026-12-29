#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

DOCKER_IMAGES="${DOCKER_IMAGES-}"
LIST_TAGS="$(to_lower "$(trim_str "${LIST_TAGS-false}")")"
SCAN_VULNERABILITIES="$(to_lower "$(trim_str "${SCAN_VULNERABILITIES-false}")")"
SCAN_PLATFORM="$(to_lower "$(trim_str "${SCAN_PLATFORM-linux/amd64}")")"
SOURCE_REGISTRY="$(trim_str "${SOURCE_REGISTRY-docker.io}")"
SOURCE_USERNAME="${SOURCE_USERNAME-}"
SOURCE_PASSWORD="${SOURCE_PASSWORD-}"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
SKOPEO_BIN="${SKOPEO_BIN:-skopeo}"
TRIVY_CMD="${TRIVY_CMD-}"
SPLIT_WARN_BYTES=$(( 1900 * 1024 * 1024 ))

if [[ -z "$(trim_str "$DOCKER_IMAGES")" ]]; then
  printf 'Error: DOCKER_IMAGES is required.\n' >&2
  exit 1
fi
if ! validate_platform "$SCAN_PLATFORM"; then
  printf 'Error: invalid SCAN_PLATFORM: %s\n' "$SCAN_PLATFORM" >&2
  exit 1
fi
if ! command -v "$SKOPEO_BIN" >/dev/null 2>&1; then
  printf 'Error: %s not found on PATH.\n' "$SKOPEO_BIN" >&2
  exit 1
fi

parsed_images="$("${SCRIPT_DIR}/parse_images.sh" "$DOCKER_IMAGES" "$WORKSPACE_ROOT")"
mapfile -t images <<< "$parsed_images"

mkdir -p "$META_DIR"

if [[ -n "$SOURCE_USERNAME" && -n "$SOURCE_PASSWORD" ]]; then
  printf 'Logging in to source registry: %s\n' "$SOURCE_REGISTRY"
  printf '%s' "$SOURCE_PASSWORD" | "$SKOPEO_BIN" login "$SOURCE_REGISTRY" -u "$SOURCE_USERNAME" --password-stdin
fi

strip_tag_or_digest() {
  local ref="$1"
  if [[ "$ref" == *"@"* ]]; then
    printf '%s' "${ref%%@*}"
    return 0
  fi
  local last_segment="${ref##*/}"
  if [[ "$last_segment" == *":"* ]]; then
    printf '%s' "${ref%:*}"
  else
    printf '%s' "$ref"
  fi
}

summary_file="${META_DIR}/inspect-summary.md"
{
  printf '## Docker Image Inspection Report\n\n'
  printf -- '- **Images Inspected**: `%d`\n' "${#images[@]}"
  printf -- '- **List Tags**: `%s` | **CVE Scan**: `%s` (`%s`)\n\n' "$LIST_TAGS" "$SCAN_VULNERABILITIES" "$SCAN_PLATFORM"
} > "$summary_file"

for entry in "${images[@]}"; do
  IFS=$'\t' read -r image _dst < <(split_image_retag "$entry")
  repo_no_tag="$(strip_tag_or_digest "$image")"
  printf 'Inspecting %s ...\n' "$image"

  {
    printf '### `%s`\n\n' "$image"
  } >> "$summary_file"

  raw_manifest="$("$SKOPEO_BIN" inspect --raw --retry-times 3 "docker://${image}")"
  is_list="$(printf '%s' "$raw_manifest" | jq '((.manifests // []) | length) > 0')"

  if [[ "$is_list" == "true" ]]; then
    {
      printf '| Platform | Compressed Size | Digest | Release Note |\n'
      printf '| --- | --- | --- | --- |\n'
    } >> "$summary_file"

    mapfile -t plat_rows < <(printf '%s' "$raw_manifest" | jq -r '
      .manifests[]
      | select(.platform.os != null and .platform.os != "unknown" and .platform.architecture != null and .platform.architecture != "unknown")
      | [
          (.platform.os + "/" + .platform.architecture + (if (.platform.variant // "") != "" then "/" + .platform.variant else "" end)),
          .digest
        ]
      | @tsv
    ')

    for row in "${plat_rows[@]}"; do
      IFS=$'\t' read -r plat digest <<< "$row"
      child_bytes=0
      if child_manifest="$("$SKOPEO_BIN" inspect --raw --retry-times 3 "docker://${repo_no_tag}@${digest}" 2>/dev/null)"; then
        child_bytes="$(printf '%s' "$child_manifest" | jq -r '([.layers[]?.size // 0] | add) // 0')"
      fi
      note="ok"
      if (( child_bytes > SPLIT_WARN_BYTES )); then
        note="⚠️ >1900 MiB (will auto-split in Release)"
      fi
      short_digest="${digest:0:19}"
      printf '| `%s` | %s | `%s...` | %s |\n' "$plat" "$(human_size "$child_bytes")" "$short_digest" "$note" >> "$summary_file"
    done
    printf '\n' >> "$summary_file"
  else
    single_bytes="$(printf '%s' "$raw_manifest" | jq -r '([.layers[]?.size // 0] | add) // 0')"
    meta_json="$("$SKOPEO_BIN" inspect --no-tags --retry-times 3 "docker://${image}" 2>/dev/null || printf '{}')"
    s_os="$(printf '%s' "$meta_json" | jq -r '.Os // "unknown"')"
    s_arch="$(printf '%s' "$meta_json" | jq -r '.Architecture // "unknown"')"
    s_digest="$(printf '%s' "$meta_json" | jq -r '.Digest // ""')"
    s_created="$(printf '%s' "$meta_json" | jq -r '.Created // ""')"
    note="ok"
    if (( single_bytes > SPLIT_WARN_BYTES )); then
      note="⚠️ >1900 MiB (will auto-split in Release)"
    fi
    {
      printf '| Platform | Compressed Size | Digest | Created | Release Note |\n'
      printf '| --- | --- | --- | --- | --- |\n'
      printf '| `%s/%s` | %s | `%s...` | `%s` | %s |\n\n' \
        "$s_os" "$s_arch" "$(human_size "$single_bytes")" "${s_digest:0:19}" "$s_created" "$note"
    } >> "$summary_file"
  fi

  if [[ "$LIST_TAGS" == "true" ]]; then
    if tags_json="$("$SKOPEO_BIN" list-tags --retry-times 3 "docker://${repo_no_tag}" 2>/dev/null)"; then
      total_tags="$(printf '%s' "$tags_json" | jq '(.Tags // []) | length')"
      recent_tags="$(printf '%s' "$tags_json" | jq -r '(.Tags // []) | reverse | .[0:30] | join(", ")')"
      {
        printf '#### Available Tags (total: `%s`, showing latest 30)\n\n' "$total_tags"
        printf '```text\n%s\n```\n\n' "${recent_tags:-<none>}"
      } >> "$summary_file"
    else
      printf '#### Available Tags\n\nCould not retrieve tags for `%s`.\n\n' "$repo_no_tag" >> "$summary_file"
    fi
  fi

  if [[ "$SCAN_VULNERABILITIES" == "true" ]]; then
    trivy_json=""
    if [[ -n "$TRIVY_CMD" ]]; then
      trivy_json="$("$TRIVY_CMD" image --platform "$SCAN_PLATFORM" --severity HIGH,CRITICAL --format json --quiet "$image")"
    else
      trivy_json="$(docker run --rm aquasec/trivy:latest image --platform "$SCAN_PLATFORM" --severity HIGH,CRITICAL --format json --quiet "$image")"
    fi
    crit_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL")] | length')"
    high_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "HIGH")] | length')"
    {
      printf '#### Vulnerability Summary (`%s`)\n\n' "$SCAN_PLATFORM"
      printf -- '- **CRITICAL**: `%s` | **HIGH**: `%s`\n\n' "$crit_count" "$high_count"
    } >> "$summary_file"
    if (( crit_count + high_count > 0 )); then
      {
        printf '| CVE | Package | Installed | Fixed | Severity |\n'
        printf '| --- | --- | --- | --- | --- |\n'
        printf '%s' "$trivy_json" | jq -r '
          [.Results[]?.Vulnerabilities[]?]
          | sort_by(if .Severity == "CRITICAL" then 0 else 1 end)
          | .[0:15][]
          | "| `\(.VulnerabilityID // "")` | `\(.PkgName // "")` | `\(.InstalledVersion // "")` | `\(.FixedVersion // "none")` | **\(.Severity // "")** |"
        '
        printf '\n'
      } >> "$summary_file"
    else
      printf 'No HIGH or CRITICAL vulnerabilities detected.\n\n' >> "$summary_file"
    fi
  fi
done

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Inspection report written to %s\n' "$summary_file"
