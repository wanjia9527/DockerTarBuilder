#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

META_DIR="$(trim_str "${META_DIR-./build-meta}")"
META_FILE="${META_DIR}/metadata.json"

if [[ ! -f "$META_FILE" ]]; then
  printf 'Error: metadata file not found: %s\n' "$META_FILE" >&2
  exit 1
fi

repository="$(jq -r '.repository // "wanjia9527/DockerTarBuilder"' "$META_FILE")"
build_time_utc="$(jq -r '.build_time_utc // ""' "$META_FILE")"
build_time_cn="$(jq -r '.build_time_cn // ""' "$META_FILE")"
output_mode="$(jq -r '.output_mode // "release"' "$META_FILE")"
compression="$(jq -r '.compression // "gzip"' "$META_FILE")"
merge_images="$(jq -r '.merge_images // false' "$META_FILE")"
release_tag="$(jq -r '.release_tag // ""' "$META_FILE")"
platforms_str="$(jq -r '.platforms | join(", ")' "$META_FILE")"
archive_count="$(jq -r '.archives | length' "$META_FILE")"

repo_url="https://github.com/${repository}"
releases_url="${repo_url}/releases"
if [[ -n "$release_tag" ]]; then
  releases_url="${repo_url}/releases/tag/${release_tag}"
fi

summary_file="${META_DIR}/summary.md"
release_body_file="${META_DIR}/release-body.md"

{
  printf '## DockerTarBuilder Build Summary\n\n'
  printf -- '- **Repository**: [%s](%s)\n' "$repository" "$repo_url"
  printf -- '- **Build Time**: `%s` (Asia/Shanghai: `%s`)\n' "$build_time_utc" "$build_time_cn"
  printf -- '- **Platform(s)**: `%s`\n' "$platforms_str"
  printf -- '- **Compression**: `%s` | **Merge Mode**: `%s` | **Output Mode**: `%s`\n' "$compression" "$merge_images" "$output_mode"
  if [[ "$output_mode" == "release" && -n "$release_tag" ]]; then
    printf -- '- **Release**: [%s](%s)\n' "$release_tag" "$releases_url"
  fi
  printf '\n'

  printf '### Packaged Images\n\n'
  printf '| Source Image(s) | Platform | Raw Size | Output File(s) | Archive Size | SHA256 |\n'
  printf '| --- | --- | --- | --- | --- | --- |\n'

  for (( i = 0; i < archive_count; i++ )); do
    src_imgs="$(jq -r --argjson idx "$i" '.archives[$idx].images | map("`" + .image + "`") | join("<br>")' "$META_FILE")"
    plat="$(jq -r --argjson idx "$i" '.archives[$idx].platform' "$META_FILE")"
    raw_bytes="$(jq -r --argjson idx "$i" '.archives[$idx].raw_size // 0' "$META_FILE")"
    orig_bytes="$(jq -r --argjson idx "$i" '.archives[$idx].original_size // 0' "$META_FILE")"
    orig_sha="$(jq -r --argjson idx "$i" '.archives[$idx].original_sha256' "$META_FILE")"
    is_split="$(jq -r --argjson idx "$i" '.archives[$idx].split' "$META_FILE")"
    file_names="$(jq -r --argjson idx "$i" '.archives[$idx].files | map("`" + .name + "`") | join("<br>")' "$META_FILE")"
    raw_hr="$(human_size "$raw_bytes")"
    orig_hr="$(human_size "$orig_bytes")"
    short_sha="${orig_sha:0:12}"
    if [[ "$is_split" == "true" ]]; then
      part_count="$(jq -r --argjson idx "$i" '.archives[$idx].files | length' "$META_FILE")"
      printf '| %s | `%s` | %s | %s | %s (%s parts) | `%s...` |\n' "$src_imgs" "$plat" "$raw_hr" "$file_names" "$orig_hr" "$part_count" "$short_sha"
    else
      printf '| %s | `%s` | %s | %s | %s | `%s...` |\n' "$src_imgs" "$plat" "$raw_hr" "$file_names" "$orig_hr" "$short_sha"
    fi
  done
  printf '\n'

  printf '### How to Load Offline Images\n\n'
  for (( i = 0; i < archive_count; i++ )); do
    orig_file="$(jq -r --argjson idx "$i" '.archives[$idx].original_filename' "$META_FILE")"
    comp="$(jq -r --argjson idx "$i" '.archives[$idx].compression' "$META_FILE")"
    is_split="$(jq -r --argjson idx "$i" '.archives[$idx].split' "$META_FILE")"
    orig_sha="$(jq -r --argjson idx "$i" '.archives[$idx].original_sha256' "$META_FILE")"
    if [[ "$is_split" == "true" ]]; then
      printf '#### `%s` (split archive)\n\n' "$orig_file"
      printf '```bash\n'
      if [[ "$comp" == "zstd" ]]; then
        printf '# Direct streaming load (recommended)\n'
        printf 'cat %s.part* | zstd -dc | docker load\n\n' "$orig_file"
      else
        printf '# Direct streaming load (recommended)\n'
        printf 'cat %s.part* | docker load\n\n' "$orig_file"
      fi
      printf '# Or merge, verify checksum, then load\n'
      printf 'cat %s.part* > %s\n' "$orig_file" "$orig_file"
      printf 'echo "%s  %s" | sha256sum -c -\n' "$orig_sha" "$orig_file"
      printf 'docker load -i %s\n' "$orig_file"
      printf '```\n\n'
    else
      printf '#### `%s`\n\n' "$orig_file"
      printf '```bash\n'
      printf 'docker load -i %s\n' "$orig_file"
      if [[ "$comp" == "zstd" ]]; then
        printf '# For older Docker versions without native zstd support:\n'
        printf 'zstd -dc %s | docker load\n' "$orig_file"
      fi
      printf '```\n\n'
    fi
  done

  printf '### SHA256 Checksums\n\n'
  printf '```text\n'
  for (( i = 0; i < archive_count; i++ )); do
    is_split="$(jq -r --argjson idx "$i" '.archives[$idx].split' "$META_FILE")"
    orig_file="$(jq -r --argjson idx "$i" '.archives[$idx].original_filename' "$META_FILE")"
    orig_sha="$(jq -r --argjson idx "$i" '.archives[$idx].original_sha256' "$META_FILE")"
    if [[ "$is_split" == "true" ]]; then
      printf '%s  %s (merged)\n' "$orig_sha" "$orig_file"
    fi
    jq -r --argjson idx "$i" '.archives[$idx].files[] | "\(.sha256)  \(.name)"' "$META_FILE"
  done
  printf '```\n'
} > "$summary_file"

cp "$summary_file" "$release_body_file"

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi

printf 'Generated report: %s and %s\n' "$summary_file" "$release_body_file"
