#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

META_DIR="$(trim_str "${META_DIR-./build-meta}")"
OUTPUT_DIR="$(trim_str "${OUTPUT_DIR-./dist}")"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
DOCKER_IMAGES="${DOCKER_IMAGES-}"
SCAN_PLATFORM="$(to_lower "$(trim_str "${SCAN_PLATFORM-linux/amd64}")")"
SBOM_TOOL="$(to_lower "$(trim_str "${SBOM_TOOL:-auto}")")"
SYFT_BIN="${SYFT_BIN:-syft}"
TRIVY_CMD="${TRIVY_CMD:-trivy}"

selected_tool=""
case "$SBOM_TOOL" in
  auto)
    if command -v "$SYFT_BIN" >/dev/null 2>&1; then
      selected_tool="syft"
    elif command -v "$TRIVY_CMD" >/dev/null 2>&1; then
      selected_tool="trivy"
    else
      printf 'Error: neither %s nor %s was found on PATH for SBOM generation.\n' "$SYFT_BIN" "$TRIVY_CMD" >&2
      exit 1
    fi
    ;;
  syft)
    if ! command -v "$SYFT_BIN" >/dev/null 2>&1; then
      printf 'Error: SBOM_TOOL=syft requested, but %s was not found on PATH.\n' "$SYFT_BIN" >&2
      exit 1
    fi
    selected_tool="syft"
    ;;
  trivy)
    if ! command -v "$TRIVY_CMD" >/dev/null 2>&1; then
      printf 'Error: SBOM_TOOL=trivy requested, but %s was not found on PATH.\n' "$TRIVY_CMD" >&2
      exit 1
    fi
    selected_tool="trivy"
    ;;
  *)
    printf 'Error: unsupported SBOM_TOOL=%s (expected auto, syft, or trivy).\n' "$SBOM_TOOL" >&2
    exit 1
    ;;
esac

mkdir -p "$OUTPUT_DIR" "$META_DIR"

meta_file="${META_DIR}/metadata.json"
declare -a sbom_records=()
declare -a sbom_files=()

generate_one_sbom() {
  local display_image="$1"
  local syft_target="$2"
  local trivy_target="$3"
  local arch_suffix="$4"

  local base_name out_name out_file
  base_name="$(sanitize_image_filename "$display_image" "$arch_suffix")"
  out_name="${base_name}.spdx.json"
  out_file="${OUTPUT_DIR}/${out_name}"

  printf 'Generating SPDX SBOM for %s using %s -> %s\n' "$display_image" "$selected_tool" "$out_file"
  if [[ "$selected_tool" == "syft" ]]; then
    "$SYFT_BIN" "$syft_target" -o "spdx-json=${out_file}"
  else
    "$TRIVY_CMD" image --format spdx-json --output "$out_file" "$trivy_target"
  fi

  if [[ ! -f "$out_file" ]]; then
    printf 'Error: SBOM output file was not created: %s\n' "$out_file" >&2
    exit 1
  fi

  local out_sha out_size pkg_count
  out_sha="$(sha256sum "$out_file" | awk '{print $1}')"
  out_size="$(stat -c%s "$out_file")"
  pkg_count="$(jq -r '(.packages // []) | length' "$out_file" 2>/dev/null || printf '0')"

  sbom_files+=("$out_file")
  sbom_records+=("$(jq -cn \
    --arg image "$display_image" \
    --arg tool "$selected_tool" \
    --arg file "$out_name" \
    --argjson packages "$pkg_count" \
    --argjson size "$out_size" \
    --arg sha256 "$out_sha" \
    '{image:$image,tool:$tool,file:$file,packages:$packages,size:$size,sha256:$sha256}')")

  local sums_path
  for sums_path in "${META_DIR}/SHA256SUMS.txt" "${OUTPUT_DIR}/SHA256SUMS.txt"; do
    if [[ -f "$sums_path" ]]; then
      if ! grep -Fq "  ${out_name}" "$sums_path"; then
        printf '%s  %s\n' "$out_sha" "$out_name" >> "$sums_path"
      fi
    fi
  done
}

if [[ -f "$meta_file" ]]; then
  archive_count="$(jq -r '(.archives // []) | length' "$meta_file")"
  for (( i = 0; i < archive_count; i++ )); do
    is_split="$(jq -r --argjson idx "$i" '.archives[$idx].split // false' "$meta_file")"
    archive_format="$(jq -r --argjson idx "$i" '.archives[$idx].archive_format // "docker-archive"' "$meta_file")"
    orig_filename="$(jq -r --argjson idx "$i" '.archives[$idx].original_filename // ""' "$meta_file")"
    arch_suffix="$(jq -r --argjson idx "$i" '.archives[$idx].arch_suffix // ""' "$meta_file")"
    img_count="$(jq -r --argjson idx "$i" '(.archives[$idx].images // []) | length' "$meta_file")"
    local_archive="${OUTPUT_DIR}/${orig_filename}"

    for (( j = 0; j < img_count; j++ )); do
      src_img="$(jq -r --argjson idx "$i" --argjson jdx "$j" '.archives[$idx].images[$jdx].image // ""' "$meta_file")"
      saved_as="$(jq -r --argjson idx "$i" --argjson jdx "$j" '.archives[$idx].images[$jdx].saved_as // ""' "$meta_file")"
      display_img="${saved_as:-$src_img}"
      [[ -z "$display_img" ]] && continue

      syft_target="$src_img"
      trivy_target="$src_img"
      if [[ "$is_split" == "false" && "$img_count" -eq 1 && -n "$orig_filename" && -f "$local_archive" ]]; then
        syft_target="${archive_format}:${local_archive}"
      fi

      generate_one_sbom "$display_img" "$syft_target" "$trivy_target" "$arch_suffix"
    done
  done
elif [[ -n "$(trim_str "$DOCKER_IMAGES")" ]]; then
  if ! validate_platform "$SCAN_PLATFORM"; then
    printf 'Error: invalid SCAN_PLATFORM: %s\n' "$SCAN_PLATFORM" >&2
    exit 1
  fi
  arch_suffix="$(platform_to_arch_suffix "$SCAN_PLATFORM")"
  parsed_images="$("${SCRIPT_DIR}/parse_images.sh" "$DOCKER_IMAGES" "$WORKSPACE_ROOT")"
  mapfile -t images <<< "$parsed_images"
  for entry in "${images[@]}"; do
    IFS=$'\t' read -r src_img dst_img < <(split_image_retag "$entry")
    display_img="${dst_img:-$src_img}"
    generate_one_sbom "$display_img" "$src_img" "$src_img" "$arch_suffix"
  done
else
  printf 'Error: either %s or DOCKER_IMAGES is required for SBOM generation.\n' "$meta_file" >&2
  exit 1
fi

if (( ${#sbom_records[@]} == 0 )); then
  printf 'Warning: no SBOM files were generated.\n' >&2
  exit 0
fi

sbom_md_tmp="$(mktemp)"
trap 'rm -f "$sbom_md_tmp"' EXIT

{
  printf '\n### Software Bill of Materials (SPDX SBOM)\n\n'
  printf -- '- **Tool**: `%s` | **Format**: `spdx-json` | **Files Generated**: `%d`\n\n' "$selected_tool" "${#sbom_records[@]}"
  printf '| Image | Tool | SBOM File | Packages | Size | SHA256 |\n'
  printf '| --- | --- | --- | --- | --- | --- |\n'
  for rec in "${sbom_records[@]}"; do
    r_img="$(printf '%s' "$rec" | jq -r '.image')"
    r_tool="$(printf '%s' "$rec" | jq -r '.tool')"
    r_file="$(printf '%s' "$rec" | jq -r '.file')"
    r_pkgs="$(printf '%s' "$rec" | jq -r '.packages')"
    r_size="$(printf '%s' "$rec" | jq -r '.size')"
    r_sha="$(printf '%s' "$rec" | jq -r '.sha256')"
    printf '| `%s` | `%s` | `%s` | `%s` | %s | `%s...` |\n' \
      "$r_img" "$r_tool" "$r_file" "$r_pkgs" "$(human_size "$r_size")" "${r_sha:0:12}"
  done
  printf '\n'
} > "$sbom_md_tmp"

release_body_file="${META_DIR}/release-body.md"
if [[ -f "$release_body_file" ]]; then
  cat "$sbom_md_tmp" >> "$release_body_file"
fi

if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
  cat "$sbom_md_tmp" >> "$GITHUB_STEP_SUMMARY"
fi

if [[ -n "${GITHUB_OUTPUT-}" ]]; then
  {
    printf 'sbom_count=%d\n' "${#sbom_files[@]}"
    printf 'sbom_tool=%s\n' "$selected_tool"
  } >> "$GITHUB_OUTPUT"
fi

printf 'Generated %d SPDX SBOM file(s) in %s using %s\n' "${#sbom_files[@]}" "$OUTPUT_DIR" "$selected_tool"
