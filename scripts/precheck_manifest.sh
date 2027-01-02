#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

PRECHECK_FILES="${PRECHECK_FILES-}"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
LIVE_INSPECT="$(to_lower "$(trim_str "${LIVE_INSPECT-false}")")"

if [[ -z "$META_DIR" || "$META_DIR" == "/" ]]; then
  printf 'Error: invalid META_DIR.\n' >&2
  exit 1
fi

mkdir -p "$META_DIR"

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

# Collect target files.
declare -a target_files=()
if [[ -n "$(trim_str "$PRECHECK_FILES")" ]]; then
  norm_files="${PRECHECK_FILES//$'\r'/$'\n'}"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(trim_str "$line")"
    [[ -z "$line" ]] && continue
    IFS=' ' read -r -a parts <<< "$line"
    for p in "${parts[@]}"; do
      p="$(trim_str "$p")"
      [[ -z "$p" ]] && continue
      if [[ "$p" == /* ]]; then
        target_files+=("$p")
      else
        target_files+=("${WORKSPACE_ROOT}/${p}")
      fi
    done
  done <<< "$norm_files"
else
  [[ -f "${WORKSPACE_ROOT}/watchlist.yml" ]] && target_files+=("${WORKSPACE_ROOT}/watchlist.yml")
  for dir in "${WORKSPACE_ROOT}/examples" "${WORKSPACE_ROOT}/manifests"; do
    if [[ -d "$dir" ]]; then
      while IFS= read -r f; do
        [[ -n "$f" ]] && target_files+=("$f")
      done < <(find "$dir" -maxdepth 2 -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.txt' \) | sort)
    fi
  done
fi

declare -a report_rows=()
declare -a discovered_images=()
error_count=0
checked_count=0

record_row() {
  local file_label="$1"
  local status="$2"
  local detail="$3"
  report_rows+=("| \`${file_label}\` | ${status} | ${detail} |")
}

validate_watchlist_file() {
  local fpath="$1"
  local label="$2"
  local json_data
  if ! json_data="$(yq_to_json "$fpath" 2>/dev/null)"; then
    record_row "$label" "FAIL" "Invalid YAML syntax"
    error_count=$(( error_count + 1 ))
    return 0
  fi

  local default_plat
  default_plat="$(printf '%s' "$json_data" | jq -r '.defaults.platform // "all"')"
  if [[ "$default_plat" != "all" ]] && ! validate_platform "$default_plat"; then
    record_row "$label" "FAIL" "Invalid defaults.platform: \`${default_plat}\`"
    error_count=$(( error_count + 1 ))
    return 0
  fi

  local count
  count="$(printf '%s' "$json_data" | jq '(.images // []) | length')"
  if (( count == 0 )); then
    record_row "$label" "PASS" "Valid YAML (0 images defined)"
    return 0
  fi

  local i src plat target_name file_errors=0
  local -a errs=()
  for (( i = 0; i < count; i++ )); do
    src="$(printf '%s' "$json_data" | jq -r --argjson i "$i" '.images[$i].source // ""')"
    plat="$(printf '%s' "$json_data" | jq -r --argjson i "$i" '.images[$i].platform // ""')"
    target_name="$(printf '%s' "$json_data" | jq -r --argjson i "$i" '.images[$i].target_name // ""')"

    if [[ -z "$src" ]] || ! validate_image_ref "$src"; then
      errs+=("entry[${i}] invalid source: ${src}")
      file_errors=$(( file_errors + 1 ))
    else
      discovered_images+=("$src")
    fi

    if [[ -n "$plat" && "$plat" != "all" ]] && ! validate_platform "$plat"; then
      errs+=("entry[${i}] invalid platform: ${plat}")
      file_errors=$(( file_errors + 1 ))
    fi

    if [[ -n "$target_name" ]] && ! validate_image_ref "$target_name"; then
      errs+=("entry[${i}] invalid target_name: ${target_name}")
      file_errors=$(( file_errors + 1 ))
    fi
  done

  if (( file_errors > 0 )); then
    local joined
    joined="$(IFS='; '; printf '%s' "${errs[*]}")"
    record_row "$label" "FAIL" "$joined"
    error_count=$(( error_count + file_errors ))
  else
    record_row "$label" "PASS" "Valid watchlist (${count} image entries)"
  fi
}

validate_compose_file() {
  local fpath="$1"
  local label="$2"
  local json_data
  if ! json_data="$(yq_to_json "$fpath" 2>/dev/null)"; then
    record_row "$label" "FAIL" "Invalid YAML syntax"
    error_count=$(( error_count + 1 ))
    return 0
  fi

  mapfile -t imgs < <(printf '%s' "$json_data" | jq -r '(.services // {})[]?.image // empty')
  local img file_errors=0
  local -a errs=()
  for img in "${imgs[@]}"; do
    img="$(trim_str "$img")"
    [[ -z "$img" ]] && continue
    if [[ "$img" == *'${'* ]]; then
      errs+=("unresolved placeholder: ${img}")
      file_errors=$(( file_errors + 1 ))
    elif ! validate_image_entry "$img"; then
      errs+=("invalid image ref: ${img}")
      file_errors=$(( file_errors + 1 ))
    else
      discovered_images+=("$img")
    fi
  done

  if (( file_errors > 0 )); then
    local joined
    joined="$(IFS='; '; printf '%s' "${errs[*]}")"
    record_row "$label" "FAIL" "$joined"
    error_count=$(( error_count + file_errors ))
  else
    record_row "$label" "PASS" "Valid YAML (${#imgs[@]} service image(s))"
  fi
}

validate_txt_file() {
  local fpath="$1"
  local label="$2"
  local line lineno=0 valid_count=0 file_errors=0
  local -a errs=()

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$(( lineno + 1 ))
    line="${line//$'\r'/}"
    line="${line%%#*}"
    line="$(trim_str "$line")"
    [[ -z "$line" ]] && continue

    local normalized="${line//，/,}"
    local -a parts=()
    local IFS=','
    read -r -a parts <<< "$normalized"
    local p sub
    for p in "${parts[@]}"; do
      p="$(trim_str "$p")"
      [[ -z "$p" ]] && continue
      local -a sp=()
      IFS=' ' read -r -a sp <<< "$p"
      for sub in "${sp[@]}"; do
        sub="$(trim_str "$sub")"
        [[ -z "$sub" ]] && continue
        if [[ "$sub" == url:* ]]; then
          local u="${sub#url:}"
          if ! validate_https_url "$u"; then
            errs+=("line ${lineno}: disallowed URL ${u}")
            file_errors=$(( file_errors + 1 ))
          else
            valid_count=$(( valid_count + 1 ))
          fi
        elif [[ "$sub" == file:* ]]; then
          local fp="${sub#file:}"
          if [[ -z "$fp" || "$fp" == /* || "$fp" == *".."* ]]; then
            errs+=("line ${lineno}: unsafe file path ${fp}")
            file_errors=$(( file_errors + 1 ))
          else
            valid_count=$(( valid_count + 1 ))
          fi
        elif ! validate_image_entry "$sub"; then
          errs+=("line ${lineno}: invalid image ${sub}")
          file_errors=$(( file_errors + 1 ))
        else
          discovered_images+=("$sub")
          valid_count=$(( valid_count + 1 ))
        fi
      done
    done
  done < "$fpath"

  if (( file_errors > 0 )); then
    local joined
    joined="$(IFS='; '; printf '%s' "${errs[*]}")"
    record_row "$label" "FAIL" "$joined"
    error_count=$(( error_count + file_errors ))
  else
    record_row "$label" "PASS" "Valid image list (${valid_count} entry/entries)"
  fi
}

for fpath in "${target_files[@]}"; do
  if [[ ! -f "$fpath" ]]; then
    record_row "$fpath" "FAIL" "File not found"
    error_count=$(( error_count + 1 ))
    checked_count=$(( checked_count + 1 ))
    continue
  fi

  label="$fpath"
  if [[ "$label" == "${WORKSPACE_ROOT}/"* ]]; then
    label="${label#"${WORKSPACE_ROOT}/"}"
  fi
  base_lower="$(to_lower "$(basename "$fpath")")"
  checked_count=$(( checked_count + 1 ))

  if [[ "$base_lower" == "watchlist.yml" || "$base_lower" == "watchlist.yaml" ]]; then
    validate_watchlist_file "$fpath" "$label"
  elif [[ "$base_lower" == *.yml || "$base_lower" == *.yaml ]]; then
    validate_compose_file "$fpath" "$label"
  else
    validate_txt_file "$fpath" "$label"
  fi
done

summary_file="${META_DIR}/precheck-summary.md"
{
  printf '## DockerTarBuilder Manifest Precheck Report\n\n'
  printf -- '- **Files Checked**: `%d`\n' "$checked_count"
  printf -- '- **Errors Found**: `%d`\n' "$error_count"
  printf -- '- **Live Inspect**: `%s`\n\n' "$LIVE_INSPECT"
  printf '| File | Status | Details |\n'
  printf '| --- | --- | --- |\n'
  for row in "${report_rows[@]-}"; do
    [[ -n "$row" ]] && printf '%s\n' "$row"
  done
} > "$summary_file"

if [[ "$LIVE_INSPECT" == "true" && "$error_count" -eq 0 && ${#discovered_images[@]} -gt 0 ]]; then
  inspect_csv="$(IFS=','; printf '%s' "${discovered_images[*]}")"
  printf 'Running live inspection for discovered images...\n'
  DOCKER_IMAGES="$inspect_csv" META_DIR="$META_DIR" WORKSPACE_ROOT="$WORKSPACE_ROOT" "${SCRIPT_DIR}/inspect_images.sh"
  if [[ -f "${META_DIR}/inspect-summary.md" ]]; then
    {
      printf '\n---\n\n'
      cat "${META_DIR}/inspect-summary.md"
    } >> "$summary_file"
  fi
fi

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Precheck report written to %s (errors: %d)\n' "$summary_file" "$error_count"

if (( error_count > 0 )); then
  exit 1
fi
