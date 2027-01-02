#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

DOCKER_IMAGES="${DOCKER_IMAGES-}"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
SCAN_PLATFORM="$(to_lower "$(trim_str "${SCAN_PLATFORM-linux/amd64}")")"
MAX_CRITICAL="$(trim_str "${MAX_CRITICAL-0}")"
MAX_HIGH="$(trim_str "${MAX_HIGH--1}")"
IGNORE_UNFIXED="$(to_lower "$(trim_str "${IGNORE_UNFIXED-false}")")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
TRIVY_CMD="${TRIVY_CMD:-trivy}"

if [[ -z "$(trim_str "$DOCKER_IMAGES")" ]]; then
  printf 'Error: DOCKER_IMAGES is required.\n' >&2
  exit 1
fi
if ! validate_platform "$SCAN_PLATFORM"; then
  printf 'Error: invalid SCAN_PLATFORM: %s\n' "$SCAN_PLATFORM" >&2
  exit 1
fi
if [[ ! "$MAX_CRITICAL" =~ ^[0-9]+$ ]]; then
  printf 'Error: MAX_CRITICAL must be a non-negative integer (got: %s).\n' "$MAX_CRITICAL" >&2
  exit 1
fi
if [[ ! "$MAX_HIGH" =~ ^-?[0-9]+$ ]]; then
  printf 'Error: MAX_HIGH must be an integer >= -1 (got: %s).\n' "$MAX_HIGH" >&2
  exit 1
fi
if ! command -v "$TRIVY_CMD" >/dev/null 2>&1; then
  printf 'Error: %s not found on PATH.\n' "$TRIVY_CMD" >&2
  exit 1
fi

parsed_images="$("${SCRIPT_DIR}/parse_images.sh" "$DOCKER_IMAGES" "$WORKSPACE_ROOT")"
mapfile -t images <<< "$parsed_images"

mkdir -p "$META_DIR"

summary_file="${META_DIR}/cve-gate-summary.md"
high_policy="unlimited"
if (( MAX_HIGH >= 0 )); then
  high_policy="<= ${MAX_HIGH}"
fi

{
  printf '## CVE Security Gate Report\n\n'
  printf -- '- **Platform**: `%s` | **Max CRITICAL**: `<= %s` | **Max HIGH**: `%s` | **Ignore Unfixed**: `%s`\n\n' \
    "$SCAN_PLATFORM" "$MAX_CRITICAL" "$high_policy" "$IGNORE_UNFIXED"
  printf '| Image | CRITICAL | HIGH | Status |\n'
  printf '| --- | --- | --- | --- |\n'
} > "$summary_file"

total_critical=0
total_high=0
gate_failed=false

for entry in "${images[@]}"; do
  IFS=$'\t' read -r image _dst < <(split_image_retag "$entry")
  printf 'Scanning %s for HIGH/CRITICAL CVEs (%s)...\n' "$image" "$SCAN_PLATFORM"

  declare -a trivy_args=(
    image
    --platform "$SCAN_PLATFORM"
    --severity "HIGH,CRITICAL"
    --format json
    --quiet
  )
  if [[ "$IGNORE_UNFIXED" == "true" ]]; then
    trivy_args+=(--ignore-unfixed)
  fi
  trivy_args+=("$image")

  trivy_json="$("$TRIVY_CMD" "${trivy_args[@]}")"

  if [[ "$IGNORE_UNFIXED" == "true" ]]; then
    crit_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL" and ((.FixedVersion // "") != ""))] | length')"
    high_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "HIGH" and ((.FixedVersion // "") != ""))] | length')"
  else
    crit_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL")] | length')"
    high_count="$(printf '%s' "$trivy_json" | jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "HIGH")] | length')"
  fi

  total_critical=$(( total_critical + crit_count ))
  total_high=$(( total_high + high_count ))

  img_status="PASS"
  if (( crit_count > MAX_CRITICAL )); then
    img_status="FAIL"
    gate_failed=true
  fi
  if (( MAX_HIGH >= 0 && high_count > MAX_HIGH )); then
    img_status="FAIL"
    gate_failed=true
  fi

  printf '| `%s` | `%d` | `%d` | **%s** |\n' "$image" "$crit_count" "$high_count" "$img_status" >> "$summary_file"
done

if (( total_critical > MAX_CRITICAL )); then
  gate_failed=true
fi
if (( MAX_HIGH >= 0 && total_high > MAX_HIGH )); then
  gate_failed=true
fi

overall_status="PASS"
if [[ "$gate_failed" == "true" ]]; then
  overall_status="FAIL"
fi

{
  printf '\n'
  printf -- '- **Total CRITICAL**: `%d` | **Total HIGH**: `%d` | **Gate Result**: **%s**\n' \
    "$total_critical" "$total_high" "$overall_status"
} >> "$summary_file"

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'CVE gate report written to %s (result: %s, CRITICAL=%d, HIGH=%d)\n' \
  "$summary_file" "$overall_status" "$total_critical" "$total_high"

if [[ "$gate_failed" == "true" ]]; then
  printf 'Error: CVE gate failed (CRITICAL=%d, max=%d; HIGH=%d, max=%s).\n' \
    "$total_critical" "$MAX_CRITICAL" "$total_high" "$high_policy" >&2
  exit 2
fi
