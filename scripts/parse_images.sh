#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

raw_input="${1-${DOCKER_IMAGES-}}"
workspace_root="${2-${WORKSPACE_ROOT-.}}"

if [[ -z "$(trim_str "$raw_input")" ]]; then
  printf 'Error: docker image list input is empty.\n' >&2
  exit 1
fi

resolve_workspace_file() {
  local base_dir="$1"
  local rel_path="$2"
  python3 - "$base_dir" "$rel_path" <<'PY'
import os
import sys

base_real = os.path.realpath(sys.argv[1])
candidate = sys.argv[2]
if not candidate:
    sys.exit(2)
target_real = os.path.realpath(os.path.join(base_real, candidate))
try:
    common = os.path.commonpath([base_real, target_real])
except ValueError:
    sys.exit(3)
if common != base_real or target_real == base_real:
    sys.exit(3)
print(target_real)
PY
}

extract_compose_images() {
  local file_path="$1"
  if [[ "${FORCE_AWK_YAML-false}" != "true" ]] && command -v yq >/dev/null 2>&1; then
    local yq_ver
    yq_ver="$(yq --version 2>&1 || true)"
    if printf '%s' "$yq_ver" | grep -qi 'mikefarah'; then
      yq eval -o=json '.' "$file_path" | jq -r '(.services // {})[]?.image // empty'
      return $?
    else
      yq -r '(.services // {})[]?.image // empty' "$file_path"
      return $?
    fi
  fi

  # Fallback pure awk parser for docker-compose.yml when yq is unavailable.
  awk '
    /^services:[[:space:]]*(#.*)?$/ { in_services=1; next }
    in_services && /^[^[:space:]#]/ { in_services=0 }
    in_services && /^[[:space:]]+image:[[:space:]]*/ {
      line = $0
      sub(/^[[:space:]]+image:[[:space:]]*/, "", line)
      first = substr(line, 1, 1)
      if (first == "\"" || first == "\x27") {
        quote = first
        line = substr(line, 2)
        idx = index(line, quote)
        if (idx > 0) {
          line = substr(line, 1, idx - 1)
        }
      } else {
        sub(/[[:space:]]+#.*$/, "", line)
      }
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      gsub(/\r/, "", line)
      if (line != "") {
        print line
      }
    }
  ' "$file_path"
}

is_k8s_manifest() {
  local file_path="$1"
  if grep -qE '^services:[[:space:]]*(#.*)?$' "$file_path"; then
    return 1
  fi
  grep -qE '^apiVersion:[[:space:]]*[^[:space:]#]+' "$file_path" \
    && grep -qE '^kind:[[:space:]]*[^[:space:]#]+' "$file_path"
}

extract_k8s_images() {
  local file_path="$1"
  if [[ "${FORCE_AWK_YAML-false}" != "true" ]] && command -v yq >/dev/null 2>&1; then
    local yq_ver jq_filter
    jq_filter='[.. | objects | (.initContainers?, .containers?, .ephemeralContainers?) | arrays | .[]? | .image? | strings] | .[]'
    yq_ver="$(yq --version 2>&1 || true)"
    if printf '%s' "$yq_ver" | grep -qi 'mikefarah'; then
      yq eval -o=json '.' "$file_path" | jq -r "$jq_filter"
      return $?
    else
      yq -r "$jq_filter" "$file_path"
      return $?
    fi
  fi

  # Fallback pure awk parser for Kubernetes manifests (multi-doc --- supported).
  awk '
    /^---([[:space:]]|$)/ { in_c=0; c_indent=-1; next }
    /^[[:space:]]*(#.*)?$/ { next }
    {
      match($0, /^[[:space:]]*/)
      cur_indent = RLENGTH
      if ($0 ~ /^[[:space:]]*(containers|initContainers|ephemeralContainers):[[:space:]]*(#.*)?$/) {
        in_c = 1
        c_indent = cur_indent
        next
      }
      if (in_c) {
        trimmed = substr($0, cur_indent + 1)
        if (cur_indent < c_indent || (cur_indent == c_indent && trimmed !~ /^-[[:space:]]+/)) {
          in_c = 0
          c_indent = -1
          next
        }
        if (trimmed ~ /^(-[[:space:]]+)?image:[[:space:]]*/) {
          line = trimmed
          sub(/^(-[[:space:]]+)?image:[[:space:]]*/, "", line)
          first = substr(line, 1, 1)
          if (first == "\"" || first == "\x27") {
            quote = first
            line = substr(line, 2)
            idx = index(line, quote)
            if (idx > 0) {
              line = substr(line, 1, idx - 1)
            }
          } else {
            sub(/[[:space:]]+#.*$/, "", line)
          }
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
          gsub(/\r/, "", line)
          if (line != "") {
            print line
          }
        }
      }
    }
  ' "$file_path"
}

extract_helm_images() {
  local helm_spec="$1"
  local helm_cmd="${HELM_BIN:-helm}"
  if ! command -v "$helm_cmd" >/dev/null 2>&1; then
    printf 'Error: helm binary not found (%s). Required for helm: tokens.\n' "$helm_cmd" >&2
    exit 1
  fi

  local tmp_rendered
  tmp_rendered="$(mktemp)"
  tmp_files+=("$tmp_rendered")

  if [[ "$helm_spec" == file:* ]]; then
    local rel_path resolved
    rel_path="$(trim_str "${helm_spec#file:}")"
    if [[ -z "$rel_path" ]]; then
      printf 'Error: empty path in helm:file: token.\n' >&2
      exit 1
    fi
    if ! resolved="$(resolve_workspace_file "$workspace_root" "$rel_path")"; then
      printf 'Error: helm chart path escapes workspace root or is invalid: %s\n' "$rel_path" >&2
      exit 1
    fi
    if [[ ! -d "$resolved" && ! -f "$resolved" ]]; then
      printf 'Error: referenced helm chart does not exist: %s\n' "$rel_path" >&2
      exit 1
    fi
    if ! "$helm_cmd" template release "$resolved" > "$tmp_rendered"; then
      printf 'Error: helm template failed for local chart: %s\n' "$rel_path" >&2
      exit 1
    fi
  elif [[ "$helm_spec" == oci://* ]]; then
    local oci_raw="${helm_spec#oci://}"
    local oci_ref="$oci_raw"
    local chart_ver=""
    if [[ "$oci_raw" == *"@"* ]]; then
      oci_ref="${oci_raw%%@*}"
      chart_ver="${oci_raw#*@}"
      if [[ -z "$chart_ver" || "$chart_ver" == *"@"* ]]; then
        printf 'Error: invalid version in helm OCI reference: %s\n' "$helm_spec" >&2
        exit 1
      fi
    fi
    if ! validate_image_ref "$oci_ref"; then
      printf 'Error: invalid helm OCI chart reference: %s\n' "$helm_spec" >&2
      exit 1
    fi
    local -a helm_args=(template release "oci://${oci_ref}")
    if [[ -n "$chart_ver" ]]; then
      if [[ ! "$chart_ver" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        printf 'Error: invalid helm chart version: %s\n' "$chart_ver" >&2
        exit 1
      fi
      helm_args+=(--version "$chart_ver")
    fi
    if ! "$helm_cmd" "${helm_args[@]}" > "$tmp_rendered"; then
      printf 'Error: helm template failed for OCI chart: %s\n' "$helm_spec" >&2
      exit 1
    fi
  elif [[ "$helm_spec" == https://* ]]; then
    if [[ "$helm_spec" != *"#"* ]]; then
      printf 'Error: helm:https:// token must be formatted as helm:https://<repo_url>#<chart_name>[@<version>]: %s\n' "$helm_spec" >&2
      exit 1
    fi
    local repo_url="${helm_spec%%#*}"
    local chart_spec="${helm_spec#*#}"
    if ! validate_https_url "$repo_url"; then
      printf 'Error: invalid or disallowed helm repository URL (must be public https://): %s\n' "$repo_url" >&2
      exit 1
    fi
    local chart_name="$chart_spec"
    local chart_ver=""
    if [[ "$chart_spec" == *"@"* ]]; then
      chart_name="${chart_spec%%@*}"
      chart_ver="${chart_spec#*@}"
      if [[ -z "$chart_ver" || "$chart_ver" == *"@"* ]]; then
        printf 'Error: invalid version in helm chart spec: %s\n' "$chart_spec" >&2
        exit 1
      fi
    fi
    if [[ -z "$chart_name" || ! "$chart_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
      printf 'Error: invalid helm chart name: %s\n' "$chart_name" >&2
      exit 1
    fi
    local -a helm_args=(template release "$chart_name" --repo "$repo_url")
    if [[ -n "$chart_ver" ]]; then
      if [[ ! "$chart_ver" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        printf 'Error: invalid helm chart version: %s\n' "$chart_ver" >&2
        exit 1
      fi
      helm_args+=(--version "$chart_ver")
    fi
    if ! "$helm_cmd" "${helm_args[@]}" > "$tmp_rendered"; then
      printf 'Error: helm template failed for remote chart: %s\n' "$helm_spec" >&2
      exit 1
    fi
  else
    printf 'Error: unsupported helm: token format (expected helm:file:, helm:oci://, or helm:https://...#<chart>): %s\n' "$helm_spec" >&2
    exit 1
  fi

  extract_k8s_images "$tmp_rendered"
}

extract_text_images() {
  local file_path="$1"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    line="${line%%#*}"
    line="$(trim_str "$line")"
    [[ -z "$line" ]] && continue
    # Support comma-separated entries inside text files too
    local normalized="${line//，/,}"
    local -a items=()
    local IFS=','
    read -r -a items <<< "$normalized"
    for item in "${items[@]}"; do
      item="$(trim_str "$item")"
      [[ -n "$item" ]] && printf '%s\n' "$item"
    done
  done < "$file_path"
}

append_extracted_refs() {
  local extracted_raw="$1"
  local -a extracted=()
  mapfile -t extracted <<< "$extracted_raw"
  local img
  for img in "${extracted[@]}"; do
    img="$(trim_str "$img")"
    [[ -z "$img" ]] && continue
    candidate_refs+=("$img")
  done
}

declare -a tmp_files=()
cleanup_tmp() {
  local f
  for f in "${tmp_files[@]-}"; do
    if [[ -n "$f" ]]; then
      rm -f "$f"
    fi
  done
}
trap cleanup_tmp EXIT

# Normalize separators: Chinese comma, tab, newline -> comma (do NOT split on ';').
normalized="${raw_input//，/,}"
normalized="${normalized//$'\n'/,}"
normalized="${normalized//$'\r'/,}"
normalized="${normalized//$'\t'/,}"

declare -a raw_tokens=()
IFS=',' read -r -a raw_tokens <<< "$normalized"

declare -a candidate_refs=()
for token in "${raw_tokens[@]}"; do
  token="$(trim_str "$token")"
  [[ -z "$token" ]] && continue
  # Split space-separated tokens within a comma-separated chunk.
  read -r -a sub_tokens <<< "$token"
  for sub in "${sub_tokens[@]}"; do
    sub="$(trim_str "$sub")"
    [[ -z "$sub" ]] && continue
    if [[ "$sub" == helm:* ]]; then
      helm_spec="$(trim_str "${sub#helm:}")"
      if [[ -z "$helm_spec" ]]; then
        printf 'Error: empty specification in helm: token.\n' >&2
        exit 1
      fi
      extracted_raw="$(extract_helm_images "$helm_spec")"
      append_extracted_refs "$extracted_raw"
    elif [[ "$sub" == k8s:file:* ]]; then
      rel_path="$(trim_str "${sub#k8s:file:}")"
      if [[ -z "$rel_path" ]]; then
        printf 'Error: empty path in k8s:file: token.\n' >&2
        exit 1
      fi
      if ! resolved="$(resolve_workspace_file "$workspace_root" "$rel_path")"; then
        printf 'Error: file path escapes workspace root or is invalid: %s\n' "$rel_path" >&2
        exit 1
      fi
      if [[ ! -f "$resolved" || ! -r "$resolved" ]]; then
        printf 'Error: referenced image file does not exist or is unreadable: %s\n' "$rel_path" >&2
        exit 1
      fi
      extracted_raw="$(extract_k8s_images "$resolved")"
      append_extracted_refs "$extracted_raw"
    elif [[ "$sub" == k8s:url:* ]]; then
      remote_url="$(trim_str "${sub#k8s:url:}")"
      if ! validate_https_url "$remote_url"; then
        printf 'Error: invalid or disallowed remote URL (must be public https://): %s\n' "$remote_url" >&2
        exit 1
      fi
      tmp_dl="$(mktemp)"
      tmp_files+=("$tmp_dl")
      curl_cmd="${CURL_BIN:-curl}"
      if ! "$curl_cmd" -fsSL --proto '=https' --max-time 30 --max-filesize 2097152 -o "$tmp_dl" -- "$remote_url"; then
        printf 'Error: failed to download remote Kubernetes manifest: %s\n' "$remote_url" >&2
        exit 1
      fi
      extracted_raw="$(extract_k8s_images "$tmp_dl")"
      append_extracted_refs "$extracted_raw"
    elif [[ "$sub" == file:* ]]; then
      rel_path="$(trim_str "${sub#file:}")"
      if [[ -z "$rel_path" ]]; then
        printf 'Error: empty path in file: token.\n' >&2
        exit 1
      fi
      if ! resolved="$(resolve_workspace_file "$workspace_root" "$rel_path")"; then
        printf 'Error: file path escapes workspace root or is invalid: %s\n' "$rel_path" >&2
        exit 1
      fi
      if [[ ! -f "$resolved" || ! -r "$resolved" ]]; then
        printf 'Error: referenced image file does not exist or is unreadable: %s\n' "$rel_path" >&2
        exit 1
      fi
      lower_path="$(to_lower "$resolved")"
      if [[ "$lower_path" == *.yml || "$lower_path" == *.yaml ]]; then
        if is_k8s_manifest "$resolved"; then
          extracted_raw="$(extract_k8s_images "$resolved")"
        else
          extracted_raw="$(extract_compose_images "$resolved")"
        fi
      else
        extracted_raw="$(extract_text_images "$resolved")"
      fi
      append_extracted_refs "$extracted_raw"
    elif [[ "$sub" == url:* ]]; then
      remote_url="$(trim_str "${sub#url:}")"
      if ! validate_https_url "$remote_url"; then
        printf 'Error: invalid or disallowed remote URL (must be public https://): %s\n' "$remote_url" >&2
        exit 1
      fi
      tmp_dl="$(mktemp)"
      tmp_files+=("$tmp_dl")
      curl_cmd="${CURL_BIN:-curl}"
      if ! "$curl_cmd" -fsSL --proto '=https' --max-time 30 --max-filesize 2097152 -o "$tmp_dl" -- "$remote_url"; then
        printf 'Error: failed to download remote image list: %s\n' "$remote_url" >&2
        exit 1
      fi
      url_path="${remote_url%%\?*}"
      url_path="${url_path%%\#*}"
      lower_url_path="$(to_lower "$url_path")"
      if is_k8s_manifest "$tmp_dl"; then
        extracted_raw="$(extract_k8s_images "$tmp_dl")"
      elif [[ "$lower_url_path" == *.yml || "$lower_url_path" == *.yaml ]] || grep -qE '^services:[[:space:]]*(#.*)?$' "$tmp_dl"; then
        extracted_raw="$(extract_compose_images "$tmp_dl")"
      else
        extracted_raw="$(extract_text_images "$tmp_dl")"
      fi
      append_extracted_refs "$extracted_raw"
    else
      candidate_refs+=("$sub")
    fi
  done
done

declare -A seen=()
declare -a final_refs=()
for ref in "${candidate_refs[@]}"; do
  if [[ "$ref" == *'${'* ]]; then
    printf 'Error: unresolved variable placeholder in image reference: %s\n' "$ref" >&2
    exit 1
  fi
  if ! validate_image_entry "$ref"; then
    printf 'Error: invalid Docker image reference: %s\n' "$ref" >&2
    exit 1
  fi
  if [[ -z "${seen[$ref]+x}" ]]; then
    seen["$ref"]=1
    final_refs+=("$ref")
  fi
done

if (( ${#final_refs[@]} == 0 )); then
  printf 'Error: no valid Docker images found in input.\n' >&2
  exit 1
fi

printf '%s\n' "${final_refs[@]}"
