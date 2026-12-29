#!/usr/bin/env bash
set -euo pipefail

# Pure utility helpers shared across DockerTarBuilder scripts.

trim_str() {
  local s="${1-}"
  s="${s//$'\r'/}"
  # Strip leading whitespace
  s="${s#"${s%%[![:space:]]*}"}"
  # Strip trailing whitespace
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

to_lower() {
  printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]'
}

to_upper() {
  printf '%s' "${1-}" | tr '[:lower:]' '[:upper:]'
}

platform_to_arch_suffix() {
  local platform
  platform="$(to_lower "$(trim_str "${1-}")")"
  case "$platform" in
    linux/amd64)
      printf 'amd64'
      ;;
    linux/arm64|linux/arm64/v8)
      printf 'arm64'
      ;;
    linux/arm/v7)
      printf 'arm32'
      ;;
    linux/arm/v6)
      printf 'armv6'
      ;;
    linux/386)
      printf '386'
      ;;
    linux/*)
      local rest="${platform#linux/}"
      printf '%s' "${rest//\//-}"
      ;;
    */*)
      printf '%s' "${platform//\//-}"
      ;;
    *)
      printf 'Invalid platform: %s\n' "$platform" >&2
      return 1
      ;;
  esac
}

platform_to_release_tag() {
  local raw="${1-}"
  local normalized="${raw//$'\n'/,}"
  normalized="${normalized//$'\t'/,}"
  normalized="${normalized// /}"
  local -a parts=()
  local -a unique=()
  local item suffix
  local IFS=','
  read -r -a parts <<< "$normalized"
  declare -A seen=()
  for item in "${parts[@]}"; do
    item="$(trim_str "$item")"
    [[ -z "$item" ]] && continue
    if [[ -z "${seen[$item]+x}" ]]; then
      seen["$item"]=1
      unique+=("$item")
    fi
  done

  if (( ${#unique[@]} == 0 )); then
    printf 'No valid platform supplied\n' >&2
    return 1
  elif (( ${#unique[@]} > 1 )); then
    printf 'DockerTarBuilder-MULTI'
  else
    suffix="$(platform_to_arch_suffix "${unique[0]}")"
    printf 'DockerTarBuilder-%s' "$(to_upper "$suffix")"
  fi
}

sanitize_image_filename() {
  local image="${1-}"
  local arch_suffix="${2-}"
  local name="$image"
  name="${name//\//_}"
  name="${name//:/_}"
  name="${name//@/_}"
  # Strip any character outside safe filename set
  name="$(printf '%s' "$name" | LC_ALL=C tr -cd 'A-Za-z0-9._-')"
  # Collapse consecutive underscores
  while [[ "$name" == *"__"* ]]; do
    name="${name//__/_}"
  done
  # Trim leading/trailing underscores
  name="${name#_}"
  name="${name%_}"
  if [[ -z "$name" ]]; then
    name="image"
  fi
  if [[ -n "$arch_suffix" ]]; then
    printf '%s-%s' "$name" "$arch_suffix"
  else
    printf '%s' "$name"
  fi
}

compression_ext() {
  local compression
  compression="$(to_lower "$(trim_str "${1-}")")"
  case "$compression" in
    gzip)
      printf '.tar.gz'
      ;;
    zstd)
      printf '.tar.zst'
      ;;
    none)
      printf '.tar'
      ;;
    *)
      printf 'Unsupported compression format: %s (expected gzip, zstd, or none)\n' "$compression" >&2
      return 1
      ;;
  esac
}

compress_stream() {
  local compression
  compression="$(to_lower "$(trim_str "${1-}")")"
  case "$compression" in
    gzip)
      if command -v pigz >/dev/null 2>&1; then
        local cores
        cores="$(nproc 2>/dev/null || printf '2')"
        pigz -p "$cores" -c
      else
        gzip -c
      fi
      ;;
    zstd)
      if ! command -v zstd >/dev/null 2>&1; then
        printf 'zstd is required for zstd compression but was not found on PATH\n' >&2
        return 1
      fi
      zstd -T0 -3 -c
      ;;
    none)
      cat
      ;;
    *)
      printf 'Unsupported compression format: %s (expected gzip, zstd, or none)\n' "$compression" >&2
      return 1
      ;;
  esac
}

human_size() {
  local bytes="${1-0}"
  if [[ ! "$bytes" =~ ^[0-9]+$ ]]; then
    printf '0 B'
    return 0
  fi
  awk -v b="$bytes" 'BEGIN {
    if (b >= 1073741824) {
      printf "%.2f GiB", b / 1073741824
    } else if (b >= 1048576) {
      printf "%.2f MiB", b / 1048576
    } else if (b >= 1024) {
      printf "%.2f KiB", b / 1024
    } else {
      printf "%d B", b
    }
  }'
}

validate_platform() {
  local LC_ALL=C
  local platform
  platform="$(trim_str "${1-}")"
  if [[ -z "$platform" ]]; then
    return 1
  fi
  if [[ "$platform" =~ ^[a-z0-9]+/[a-z0-9._-]+(/[a-z0-9._-]+)?$ ]]; then
    return 0
  fi
  return 1
}

validate_image_ref() {
  local LC_ALL=C
  local ref="${1-}"
  if [[ -z "$ref" ]]; then
    return 1
  fi
  # Strict allowlist blocks whitespace, leading '-', and shell metacharacters.
  if ! [[ "$ref" =~ ^[A-Za-z0-9][A-Za-z0-9._:@/+-]*$ ]]; then
    return 1
  fi
  if [[ "$ref" == *"//"* || "$ref" == *"/" || "$ref" == *":" ]]; then
    return 1
  fi
  return 0
}

compute_target_image() {
  local source_image="${1-}"
  local target_registry="${2-}"
  local target_namespace="${3-}"
  local preserve_path="${4-false}"

  target_registry="$(to_lower "$(trim_str "$target_registry")")"
  target_registry="${target_registry%/}"
  target_namespace="$(to_lower "$(trim_str "$target_namespace")")"
  target_namespace="${target_namespace#/}"
  target_namespace="${target_namespace%/}"
  preserve_path="$(to_lower "$(trim_str "$preserve_path")")"

  if [[ -z "$target_registry" || -z "$target_namespace" ]]; then
    printf 'target_registry and target_namespace must be non-empty\n' >&2
    return 1
  fi

  local name_part="$source_image"
  local suffix=""

  # Split digest (@sha256:...) first so it takes precedence over tag.
  if [[ "$name_part" == *"@"* ]]; then
    suffix="@${name_part#*@}"
    name_part="${name_part%%@*}"
  else
    # Only treat ':' as tag separator if it appears after the last '/'.
    local last_segment="${name_part##*/}"
    if [[ "$last_segment" == *":"* ]]; then
      local tag="${last_segment##*:}"
      suffix=":${tag}"
      name_part="${name_part%:*}"
    else
      suffix=":latest"
    fi
  fi

  local repo_path="$name_part"
  if [[ "$repo_path" == *"/"* ]]; then
    local first_segment="${repo_path%%/*}"
    if [[ "$first_segment" == *"."* || "$first_segment" == *":"* || "$first_segment" == "localhost" ]]; then
      repo_path="${repo_path#*/}"
    fi
  fi

  repo_path="$(to_lower "$repo_path")"
  repo_path="${repo_path#/}"
  repo_path="${repo_path%/}"

  if [[ "$preserve_path" == "true" ]]; then
    printf '%s/%s/%s%s' "$target_registry" "$target_namespace" "$repo_path" "$suffix"
  else
    local flat_repo="${repo_path//\//-}"
    printf '%s/%s/%s%s' "$target_registry" "$target_namespace" "$flat_repo" "$suffix"
  fi
}

retry_cmd() {
  local max_attempts="${1-3}"
  local delay_sec="${2-5}"
  shift 2
  if [[ "${1-}" == "--" ]]; then
    shift
  fi
  local attempt=1
  local exit_code=0
  while (( attempt <= max_attempts )); do
    if "$@"; then
      return 0
    else
      exit_code=$?
    fi
    if (( attempt == max_attempts )); then
      printf 'Command failed after %d attempts: %s\n' "$max_attempts" "$*" >&2
      return "$exit_code"
    fi
    printf 'Attempt %d/%d failed (exit %d). Retrying in %ds...\n' "$attempt" "$max_attempts" "$exit_code" "$delay_sec" >&2
    sleep "$delay_sec"
    delay_sec=$(( delay_sec * 2 ))
    attempt=$(( attempt + 1 ))
  done
  return "$exit_code"
}

validate_image_entry() {
  local entry="${1-}"
  if [[ -z "$entry" ]]; then
    return 1
  fi
  if [[ "$entry" == *"=>"* ]]; then
    local src="${entry%%=>*}"
    local dst="${entry#*=>}"
    # Reject multiple '=>' delimiters.
    if [[ "$dst" == *"=>"* ]]; then
      return 1
    fi
    validate_image_ref "$src" && validate_image_ref "$dst"
    return $?
  fi
  validate_image_ref "$entry"
}

split_image_retag() {
  local entry="${1-}"
  if [[ "$entry" == *"=>"* ]]; then
    printf '%s\t%s\n' "${entry%%=>*}" "${entry#*=>}"
  else
    printf '%s\t%s\n' "$entry" "$entry"
  fi
}

validate_https_url() {
  local url="${1-}"
  if [[ -z "$url" ]]; then
    return 1
  fi
  python3 - "$url" <<'PY'
import ipaddress
import re
import sys
from urllib.parse import urlparse

url = sys.argv[1]
if any(ch.isspace() for ch in url):
    sys.exit(1)
if re.search(r'[`$;|&<>(){}\\\'\"]', url):
    sys.exit(1)
if not url.lower().startswith("https://"):
    sys.exit(1)

parsed = urlparse(url)
if parsed.scheme != "https" or not parsed.hostname:
    sys.exit(1)
# Disallow embedded credentials in authority to avoid SSRF tricks.
if parsed.username is not None or parsed.password is not None:
    sys.exit(1)

host = parsed.hostname.lower().rstrip(".")
if host == "localhost" or host.endswith(".localhost"):
    sys.exit(1)

try:
    ip = ipaddress.ip_address(host)
except ValueError:
    sys.exit(0)

if (
    ip.is_loopback
    or ip.is_private
    or ip.is_link_local
    or ip.is_unspecified
    or ip.is_reserved
    or ip.is_multicast
):
    sys.exit(1)
sys.exit(0)
PY
}

split_platform_parts() {
  local platform
  platform="$(to_lower "$(trim_str "${1-}")")"
  if ! validate_platform "$platform"; then
    printf 'Invalid platform: %s\n' "$platform" >&2
    return 1
  fi
  local p_os="" p_arch="" p_variant=""
  IFS='/' read -r p_os p_arch p_variant <<< "$platform"
  printf '%s\t%s\t%s\n' "$p_os" "$p_arch" "${p_variant-}"
}

