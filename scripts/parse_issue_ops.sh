#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

ISSUE_BODY="${ISSUE_BODY-}"
COMMENT_BODY="${COMMENT_BODY-}"
META_DIR="${META_DIR-}"

# Strict shell-metacharacter check applied to raw extracted values before field validation.
reject_unsafe_chars() {
  local val="$1"
  local label="$2"
  # Reject backticks, $, ;, |, &, <, >, (, ), {, }, \, single/double quotes.
  if [[ "$val" =~ [\`\$\;\|\&\(\)\{\}\<\>\\\'\"!] ]]; then
    printf 'Error: unsafe character detected in %s: %s\n' "$label" "$val" >&2
    return 1
  fi
  return 0
}

# Validate image list tokens (supports inline refs, src=>dst, file:..., url:https://...).
validate_images_value() {
  local raw="$1"
  if [[ -z "$(trim_str "$raw")" ]]; then
    printf 'Error: images field is empty.\n' >&2
    return 1
  fi

  local normalized="${raw//，/,}"
  normalized="${normalized//$'\r'/,}"
  normalized="${normalized//$'\n'/,}"
  normalized="${normalized//$'\t'/,}"

  local -a chunks=()
  local -a subs=()
  local IFS=','
  local chunk sub count=0
  read -r -a chunks <<< "$normalized"

  for chunk in "${chunks[@]}"; do
    chunk="$(trim_str "$chunk")"
    [[ -z "$chunk" ]] && continue
    # Split on spaces inside chunk
    IFS=' ' read -r -a subs <<< "$chunk"
    for sub in "${subs[@]}"; do
      sub="$(trim_str "$sub")"
      [[ -z "$sub" ]] && continue
      # Ignore markdown comment lines starting with #
      [[ "$sub" == \#* ]] && break

      if [[ "$sub" == file:* ]]; then
        reject_unsafe_chars "$sub" "image entry"
        local fpath="${sub#file:}"
        if [[ -z "$fpath" || "$fpath" == /* || "$fpath" == *".."* ]]; then
          printf 'Error: invalid or unsafe file: path: %s\n' "$fpath" >&2
          return 1
        fi
        if ! [[ "$fpath" =~ ^[A-Za-z0-9._/-]+$ ]]; then
          printf 'Error: disallowed characters in file: path: %s\n' "$fpath" >&2
          return 1
        fi
      elif [[ "$sub" == url:* ]]; then
        reject_unsafe_chars "$sub" "image entry"
        local u="${sub#url:}"
        if ! validate_https_url "$u"; then
          printf 'Error: invalid or disallowed url: (must be public https://): %s\n' "$u" >&2
          return 1
        fi
      else
        if [[ "$sub" == *"=>"* ]]; then
          local src_part="${sub%%=>*}"
          local dst_part="${sub#*=>}"
          reject_unsafe_chars "$src_part" "image source"
          reject_unsafe_chars "$dst_part" "image destination"
        else
          reject_unsafe_chars "$sub" "image entry"
        fi
        if ! validate_image_entry "$sub"; then
          printf 'Error: invalid image reference: %s\n' "$sub" >&2
          return 1
        fi
      fi
      count=$(( count + 1 ))
    done
  done

  if (( count == 0 )); then
    printf 'Error: no valid image entries found.\n' >&2
    return 1
  fi
  return 0
}

# Normalize image list into comma-separated clean string.
normalize_images_value() {
  local raw="$1"
  local -a out=()
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    line="${line%%#*}"
    line="$(trim_str "$line")"
    [[ -z "$line" ]] && continue
    # Convert Chinese commas and whitespace to single commas
    local normalized="${line//，/,}"
    normalized="${normalized//$'\t'/,}"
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
        [[ -n "$sub" ]] && out+=("$sub")
      done
    done
  done <<< "$raw"

  local IFS=','
  printf '%s' "${out[*]}"
}

# Parse GitHub Issue Form markdown ("### Heading\n\nvalue") into KEY=VALUE lines via python3.
parse_issue_form() {
  local body="$1"
  python3 - "$body" <<'PY'
import re
import sys

text = sys.argv[1].replace("\r\n", "\n").replace("\r", "\n")
sections = {}
current_key = None
buf = []

for line in text.split("\n"):
    m = re.match(r"^###\s+(.+?)\s*$", line)
    if m:
        if current_key is not None:
            sections[current_key] = "\n".join(buf).strip()
        current_key = m.group(1).strip().lower()
        buf = []
    elif current_key is not None:
        buf.append(line)

if current_key is not None:
    sections[current_key] = "\n".join(buf).strip()

if not sections:
    sys.exit(1)

def clean(val):
    if val is None:
        return ""
    val = val.strip()
    if val in ("_No response_", "None", "none" if False else ""):
        return ""
    return val

# Strip optional fenced code blocks around textarea values
def unwrap_code(val):
    m = re.match(r"^```[a-zA-Z0-9_-]*\n(.*?)\n```$", val, re.S)
    if m:
        return m.group(1).strip()
    return val

mapping = {
    "action": ["action", "mode", "operation"],
    "images": ["images", "docker images", "docker_images", "image"],
    "platform": ["platform", "platforms"],
    "compression": ["compression", "compress"],
    "export_mode": ["export mode", "export_mode"],
    "merge_images": ["merge images", "merge_images", "merge"],
    "target_registry": ["target registry", "target_registry", "registry"],
    "target_namespace": ["target namespace", "target_namespace", "namespace"],
}

def pick(keys):
    for k in keys:
        if k in sections:
            v = clean(sections[k])
            if v:
                return v
    return ""

action = pick(mapping["action"])
images = unwrap_code(pick(mapping["images"]))
platform = pick(mapping["platform"])
compression = pick(mapping["compression"])
export_mode = pick(mapping["export_mode"])
merge_images = pick(mapping["merge_images"])
target_registry = pick(mapping["target_registry"])
target_namespace = pick(mapping["target_namespace"])

# Encode newlines inside images as comma so shell reads single-line fields cleanly.
images_flat = "\n".join(l for l in images.splitlines() if l.strip())

import json
print(json.dumps({
    "source": "issue_form",
    "action": action,
    "images": images_flat,
    "platform": platform,
    "compression": compression,
    "export_mode": export_mode,
    "merge_images": merge_images,
    "target_registry": target_registry,
    "target_namespace": target_namespace,
}))
PY
}

# Parse slash-command comment:
#   /dtb pack <images...> [--platform ...] [--compression ...] [--export-mode ...] [--merge]
#   /dtb sync <images...> [--platform ...] [--registry ghcr.io|custom] [--namespace ...]
parse_slash_command() {
  local body="$1"
  python3 - "$body" <<'PY'
import json
import re
import shlex
import sys

text = sys.argv[1].replace("\r\n", "\n").replace("\r", "\n")
cmd_line = None
for raw_line in text.split("\n"):
    line = raw_line.strip()
    if line.startswith("/dtb "):
        cmd_line = line
        break

if not cmd_line:
    sys.exit(1)

# Guard against dangerous shell metacharacters before tokenizing (allow '=>' retag delimiter).
if re.search(r"[`$;|&<>(){}\\!]", cmd_line.replace("=>", "")):
    print(f"Error: unsafe shell metacharacter in command: {cmd_line}", file=sys.stderr)
    sys.exit(2)

try:
    tokens = shlex.split(cmd_line)
except ValueError as exc:
    print(f"Error: failed to parse slash command: {exc}", file=sys.stderr)
    sys.exit(2)

if len(tokens) < 3 or tokens[0] != "/dtb":
    print("Error: usage: /dtb <pack|sync> <images...> [flags]", file=sys.stderr)
    sys.exit(2)

subcmd = tokens[1].lower()
if subcmd in ("pack", "package"):
    action = "package"
elif subcmd == "sync":
    action = "sync"
else:
    print(f"Error: unsupported /dtb subcommand: {subcmd} (expected pack or sync)", file=sys.stderr)
    sys.exit(2)

images = []
platform = ""
compression = ""
export_mode = ""
merge_images = ""
target_registry = ""
target_namespace = ""

i = 2
while i < len(tokens):
    tok = tokens[i]
    if tok in ("--platform", "-p"):
        if i + 1 >= len(tokens):
            print(f"Error: missing value for {tok}", file=sys.stderr)
            sys.exit(2)
        platform = tokens[i + 1]
        i += 2
    elif tok.startswith("--platform="):
        platform = tok.split("=", 1)[1]
        i += 1
    elif tok in ("--compression", "-c"):
        if i + 1 >= len(tokens):
            print(f"Error: missing value for {tok}", file=sys.stderr)
            sys.exit(2)
        compression = tokens[i + 1]
        i += 2
    elif tok.startswith("--compression="):
        compression = tok.split("=", 1)[1]
        i += 1
    elif tok == "--export-mode":
        if i + 1 >= len(tokens):
            print(f"Error: missing value for {tok}", file=sys.stderr)
            sys.exit(2)
        export_mode = tokens[i + 1]
        i += 2
    elif tok.startswith("--export-mode="):
        export_mode = tok.split("=", 1)[1]
        i += 1
    elif tok in ("--merge", "--merge-images"):
        merge_images = "true"
        i += 1
    elif tok.startswith("--merge="):
        merge_images = tok.split("=", 1)[1]
        i += 1
    elif tok in ("--registry", "--target-registry"):
        if i + 1 >= len(tokens):
            print(f"Error: missing value for {tok}", file=sys.stderr)
            sys.exit(2)
        target_registry = tokens[i + 1]
        i += 2
    elif tok.startswith("--registry=") or tok.startswith("--target-registry="):
        target_registry = tok.split("=", 1)[1]
        i += 1
    elif tok in ("--namespace", "--target-namespace"):
        if i + 1 >= len(tokens):
            print(f"Error: missing value for {tok}", file=sys.stderr)
            sys.exit(2)
        target_namespace = tokens[i + 1]
        i += 2
    elif tok.startswith("--namespace=") or tok.startswith("--target-namespace="):
        target_namespace = tok.split("=", 1)[1]
        i += 1
    elif tok.startswith("-"):
        print(f"Error: unknown flag: {tok}", file=sys.stderr)
        sys.exit(2)
    else:
        images.append(tok)
        i += 1

print(json.dumps({
    "source": "slash_command",
    "action": action,
    "images": ",".join(images),
    "platform": platform,
    "compression": compression,
    "export_mode": export_mode,
    "merge_images": merge_images,
    "target_registry": target_registry,
    "target_namespace": target_namespace,
}))
PY
}

parsed_json=""
if [[ -n "$(trim_str "$COMMENT_BODY")" ]]; then
  if ! parsed_json="$(parse_slash_command "$COMMENT_BODY")"; then
    printf 'Error: no valid /dtb slash command found in COMMENT_BODY.\n' >&2
    exit 1
  fi
elif [[ -n "$(trim_str "$ISSUE_BODY")" ]]; then
  if ! parsed_json="$(parse_issue_form "$ISSUE_BODY")"; then
    printf 'Error: no valid Issue Form sections found in ISSUE_BODY.\n' >&2
    exit 1
  fi
else
  printf 'Error: either COMMENT_BODY or ISSUE_BODY must be provided.\n' >&2
  exit 1
fi

source_kind="$(printf '%s' "$parsed_json" | jq -r '.source // ""')"
action="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.action // ""')")")"
raw_images="$(printf '%s' "$parsed_json" | jq -r '.images // ""')"
platform="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.platform // ""')")")"
compression="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.compression // ""')")")"
export_mode="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.export_mode // ""')")")"
merge_images="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.merge_images // ""')")")"
target_registry="$(to_lower "$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.target_registry // ""')")")"
target_namespace="$(trim_str "$(printf '%s' "$parsed_json" | jq -r '.target_namespace // ""')")"

# Defaults
[[ "$action" == "pack" ]] && action="package"
[[ -z "$action" ]] && action="package"
if [[ "$action" != "package" && "$action" != "sync" ]]; then
  printf 'Error: invalid action: %s (expected package or sync).\n' "$action" >&2
  exit 1
fi

if [[ -z "$platform" ]]; then
  if [[ "$action" == "sync" ]]; then
    platform="all"
  else
    platform="linux/amd64"
  fi
fi

[[ -z "$compression" ]] && compression="gzip"
[[ -z "$export_mode" ]] && export_mode="docker"
[[ -z "$merge_images" ]] && merge_images="false"
[[ -z "$target_registry" ]] && target_registry="ghcr.io"

# Validate fields strictly.
reject_unsafe_chars "$action" "action"
reject_unsafe_chars "$platform" "platform"
reject_unsafe_chars "$compression" "compression"
reject_unsafe_chars "$export_mode" "export_mode"
reject_unsafe_chars "$merge_images" "merge_images"
reject_unsafe_chars "$target_registry" "target_registry"
if [[ -n "$target_namespace" ]]; then
  reject_unsafe_chars "$target_namespace" "target_namespace"
  if ! [[ "$target_namespace" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$target_namespace" == *".."* ]]; then
    printf 'Error: invalid target_namespace: %s\n' "$target_namespace" >&2
    exit 1
  fi
fi

# Validate images.
validate_images_value "$raw_images"
docker_images="$(normalize_images_value "$raw_images")"

# Validate platform(s).
if [[ "$platform" == "all" ]]; then
  if [[ "$action" != "sync" ]]; then
    printf 'Error: platform "all" is only supported when action=sync.\n' >&2
    exit 1
  fi
else
  norm_plat="${platform//，/,}"
  norm_plat="${norm_plat// /,}"
  IFS=',' read -r -a plat_arr <<< "$norm_plat"
  clean_plats=()
  for p in "${plat_arr[@]}"; do
    p="$(trim_str "$p")"
    [[ -z "$p" ]] && continue
    if ! validate_platform "$p"; then
      printf 'Error: invalid platform: %s\n' "$p" >&2
      exit 1
    fi
    clean_plats+=("$p")
  done
  if (( ${#clean_plats[@]} == 0 )); then
    printf 'Error: no valid platform supplied.\n' >&2
    exit 1
  fi
  platform="$(IFS=','; printf '%s' "${clean_plats[*]}")"
fi

# Validate compression.
if ! compression_ext "$compression" >/dev/null; then
  exit 1
fi

# Validate export_mode and resolve engine + archive_format.
case "$export_mode" in
  docker)
    export_engine="docker"
    archive_format="docker-archive"
    ;;
  skopeo-docker-archive)
    export_engine="skopeo"
    archive_format="docker-archive"
    ;;
  skopeo-oci-archive)
    export_engine="skopeo"
    archive_format="oci-archive"
    ;;
  *)
    printf 'Error: invalid export_mode: %s (expected docker, skopeo-docker-archive, or skopeo-oci-archive).\n' "$export_mode" >&2
    exit 1
    ;;
esac

# Validate merge_images.
if [[ "$merge_images" != "true" && "$merge_images" != "false" ]]; then
  printf 'Error: invalid merge_images: %s (expected true or false).\n' "$merge_images" >&2
  exit 1
fi

# Validate target_registry.
if [[ "$target_registry" != "ghcr.io" && "$target_registry" != "custom" ]]; then
  printf 'Error: invalid target_registry: %s (expected ghcr.io or custom).\n' "$target_registry" >&2
  exit 1
fi

out_json="$(jq -n \
  --arg source "$source_kind" \
  --arg action "$action" \
  --arg docker_images "$docker_images" \
  --arg platform "$platform" \
  --arg compression "$compression" \
  --arg export_mode "$export_mode" \
  --arg export_engine "$export_engine" \
  --arg archive_format "$archive_format" \
  --arg merge_images "$merge_images" \
  --arg target_registry "$target_registry" \
  --arg target_namespace "$target_namespace" \
  '{
    source: $source,
    action: $action,
    docker_images: $docker_images,
    platform: $platform,
    compression: $compression,
    export_mode: $export_mode,
    export_engine: $export_engine,
    archive_format: $archive_format,
    merge_images: ($merge_images == "true"),
    target_registry: $target_registry,
    target_namespace: $target_namespace
  }')"

if [[ -n "$META_DIR" ]]; then
  mkdir -p "$META_DIR"
  printf '%s\n' "$out_json" > "${META_DIR}/issue-ops.json"
fi

emit_kv() {
  local key="$1"
  local val="$2"
  printf '%s=%s\n' "$key" "$val"
  if [[ -n "${GITHUB_OUTPUT-}" ]]; then
    printf '%s=%s\n' "$key" "$val" >> "$GITHUB_OUTPUT"
  fi
}

emit_kv "SOURCE" "$source_kind"
emit_kv "ACTION" "$action"
emit_kv "DOCKER_IMAGES" "$docker_images"
emit_kv "PLATFORM" "$platform"
emit_kv "COMPRESSION" "$compression"
emit_kv "EXPORT_MODE" "$export_mode"
emit_kv "EXPORT_ENGINE" "$export_engine"
emit_kv "ARCHIVE_FORMAT" "$archive_format"
emit_kv "MERGE_IMAGES" "$merge_images"
emit_kv "TARGET_REGISTRY" "$target_registry"
emit_kv "TARGET_NAMESPACE" "$target_namespace"
