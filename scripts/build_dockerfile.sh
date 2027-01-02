#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

DOCKER_BIN="${DOCKER_BIN:-docker}"
SOURCE_MODE="$(to_lower "$(trim_str "${SOURCE_MODE-repo_path}")")"
GIT_URL="$(trim_str "${GIT_URL-}")"
GIT_REF="$(trim_str "${GIT_REF-}")"
CONTEXT_PATH="$(trim_str "${CONTEXT_PATH-.}")"
DOCKERFILE_PATH="$(trim_str "${DOCKERFILE_PATH-Dockerfile}")"
IMAGE_NAME="$(trim_str "${IMAGE_NAME-}")"
TARGET_IMAGE="$(trim_str "${TARGET_IMAGE-}")"
TARGET_REGISTRY="$(trim_str "${TARGET_REGISTRY-}")"
TARGET_NAMESPACE="$(trim_str "${TARGET_NAMESPACE-}")"
PRESERVE_PATH="$(to_lower "$(trim_str "${PRESERVE_PATH-false}")")"
PLATFORM="$(to_lower "$(trim_str "${PLATFORM-linux/amd64}")")"
BUILD_ARGS="${BUILD_ARGS-}"
COMPRESSION="$(to_lower "$(trim_str "${COMPRESSION-gzip}")")"
OUTPUT_MODE="$(to_lower "$(trim_str "${OUTPUT_MODE-release}")")"
SPLIT_SIZE_MB="$(trim_str "${SPLIT_SIZE_MB-1900}")"
OUTPUT_DIR="$(trim_str "${OUTPUT_DIR-./dist}")"
META_DIR="$(trim_str "${META_DIR-./build-meta}")"
RELEASE_TAG="$(trim_str "${RELEASE_TAG-}")"
CLEANUP_DOCKER_IMAGES="$(to_lower "$(trim_str "${CLEANUP_DOCKER_IMAGES-true}")")"
WORKSPACE_ROOT="$(trim_str "${WORKSPACE_ROOT-.}")"
PUSH_BY_DIGEST="$(to_lower "$(trim_str "${PUSH_BY_DIGEST-false}")")"
DIGEST_DIR="$(trim_str "${DIGEST_DIR-${META_DIR}/digests}")"
ENABLE_GHA_CACHE="$(to_lower "$(trim_str "${ENABLE_GHA_CACHE-false}")")"
FORCE_GHA_CACHE_FLAGS="$(to_lower "$(trim_str "${FORCE_GHA_CACHE_FLAGS-false}")")"

if ! validate_image_ref "$IMAGE_NAME"; then
  printf 'Error: invalid or empty IMAGE_NAME: %s\n' "$IMAGE_NAME" >&2
  exit 1
fi
if ! validate_platform "$PLATFORM"; then
  printf 'Error: invalid PLATFORM: %s\n' "$PLATFORM" >&2
  exit 1
fi
if [[ "$SOURCE_MODE" != "git_repo" && "$SOURCE_MODE" != "repo_path" && "$SOURCE_MODE" != "inline" ]]; then
  printf 'Error: SOURCE_MODE must be git_repo, repo_path, or inline (got: %s).\n' "$SOURCE_MODE" >&2
  exit 1
fi
if [[ "$OUTPUT_MODE" != "release" && "$OUTPUT_MODE" != "artifact" && "$OUTPUT_MODE" != "registry" && "$OUTPUT_MODE" != "release+registry" ]]; then
  printf 'Error: OUTPUT_MODE must be release, artifact, registry, or release+registry (got: %s).\n' "$OUTPUT_MODE" >&2
  exit 1
fi

push_to_registry=false
save_archive=false
case "$OUTPUT_MODE" in
  registry)
    push_to_registry=true
    ;;
  release+registry)
    push_to_registry=true
    save_archive=true
    ;;
  release|artifact)
    save_archive=true
    ;;
esac

resolved_target_image=""
if [[ -n "$TARGET_IMAGE" ]]; then
  if ! validate_image_ref "$TARGET_IMAGE"; then
    printf 'Error: invalid TARGET_IMAGE: %s\n' "$TARGET_IMAGE" >&2
    exit 1
  fi
  resolved_target_image="$TARGET_IMAGE"
elif [[ "$push_to_registry" == "true" ]]; then
  if [[ -z "$TARGET_REGISTRY" || -z "$TARGET_NAMESPACE" ]]; then
    printf 'Error: TARGET_IMAGE or both TARGET_REGISTRY and TARGET_NAMESPACE are required when OUTPUT_MODE=%s.\n' "$OUTPUT_MODE" >&2
    exit 1
  fi
  resolved_target_image="$(compute_target_image "$IMAGE_NAME" "$TARGET_REGISTRY" "$TARGET_NAMESPACE" "$PRESERVE_PATH")"
  if ! validate_image_ref "$resolved_target_image"; then
    printf 'Error: computed TARGET_IMAGE is invalid: %s\n' "$resolved_target_image" >&2
    exit 1
  fi
fi

tmp_clone_dir=""
cleanup() {
  if [[ -n "$tmp_clone_dir" && -d "$tmp_clone_dir" ]]; then
    rm -rf "$tmp_clone_dir"
  fi
}
trap cleanup EXIT

resolve_within_root() {
  local root_dir="$1"
  local rel_path="$2"
  python3 - "$root_dir" "$rel_path" <<'PY'
import os
import sys

root_real = os.path.realpath(sys.argv[1])
candidate = sys.argv[2]
target_real = os.path.realpath(os.path.join(root_real, candidate))
try:
    common = os.path.commonpath([root_real, target_real])
except ValueError:
    sys.exit(3)
if common != root_real:
    sys.exit(3)
print(target_real)
PY
}

build_root="$WORKSPACE_ROOT"
if [[ "$SOURCE_MODE" == "git_repo" ]]; then
  if [[ -z "$GIT_URL" ]]; then
    printf 'Error: GIT_URL is required when SOURCE_MODE=git_repo.\n' >&2
    exit 1
  fi
  case "$GIT_URL" in
    https://*|http://*|git://*|ssh://*)
      ;;
    *)
      printf 'Error: GIT_URL must start with https://, http://, git://, or ssh://\n' >&2
      exit 1
      ;;
  esac
  tmp_clone_dir="$(mktemp -d)"
  clone_args=(clone --depth 1)
  if [[ -n "$GIT_REF" ]]; then
    clone_args+=(--branch "$GIT_REF")
  fi
  clone_args+=(-- "$GIT_URL" "$tmp_clone_dir")
  printf 'Cloning %s ...\n' "$GIT_URL"
  git "${clone_args[@]}"
  build_root="$tmp_clone_dir"
elif [[ "$SOURCE_MODE" == "inline" ]]; then
  inline_content="${SOURCE_CONTENT-${GIT_URL-}}"
  if [[ -z "$(trim_str "$inline_content")" ]]; then
    printf 'Error: SOURCE_CONTENT (or GIT_URL) is required when SOURCE_MODE=inline.\n' >&2
    exit 1
  fi
  tmp_clone_dir="$(mktemp -d)"
  if [[ "$inline_content" == base64:* ]]; then
    encoded_payload="${inline_content#base64:}"
    if ! printf '%s' "$encoded_payload" | base64 -d > "${tmp_clone_dir}/Dockerfile"; then
      printf 'Error: failed to decode base64: inline Dockerfile.\n' >&2
      exit 1
    fi
  else
    printf '%b\n' "$inline_content" > "${tmp_clone_dir}/Dockerfile"
  fi
  if [[ ! -s "${tmp_clone_dir}/Dockerfile" ]] || ! grep -qiE '^[[:space:]]*FROM[[:space:]]+' "${tmp_clone_dir}/Dockerfile"; then
    printf 'Error: inline Dockerfile must be non-empty and contain a FROM directive.\n' >&2
    exit 1
  fi
  build_root="$tmp_clone_dir"
  CONTEXT_PATH="."
  DOCKERFILE_PATH="Dockerfile"
fi

if ! context_abs="$(resolve_within_root "$build_root" "$CONTEXT_PATH")"; then
  printf 'Error: CONTEXT_PATH escapes build root: %s\n' "$CONTEXT_PATH" >&2
  exit 1
fi
if [[ ! -d "$context_abs" ]]; then
  printf 'Error: build context directory does not exist: %s\n' "$CONTEXT_PATH" >&2
  exit 1
fi

if ! dockerfile_abs="$(resolve_within_root "$build_root" "$DOCKERFILE_PATH")"; then
  printf 'Error: DOCKERFILE_PATH escapes build root: %s\n' "$DOCKERFILE_PATH" >&2
  exit 1
fi
if [[ ! -f "$dockerfile_abs" ]]; then
  printf 'Error: Dockerfile does not exist: %s\n' "$DOCKERFILE_PATH" >&2
  exit 1
fi

declare -a build_arg_flags=()
if [[ -n "$(trim_str "$BUILD_ARGS")" ]]; then
  normalized_args="${BUILD_ARGS//$'\r'/}"
  normalized_args="${normalized_args//$'\n'/,}"
  normalized_args="${normalized_args//，/,}"
  declare -a raw_args=()
  IFS=',' read -r -a raw_args <<< "$normalized_args"
  for pair in "${raw_args[@]}"; do
    pair="$(trim_str "$pair")"
    [[ -z "$pair" ]] && continue
    if [[ "$pair" != *"="* ]]; then
      printf 'Error: invalid build arg (expected KEY=VALUE): %s\n' "$pair" >&2
      exit 1
    fi
    key="${pair%%=*}"
    if ! ( LC_ALL=C; [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ); then
      printf 'Error: invalid build arg name: %s\n' "$key" >&2
      exit 1
    fi
    build_arg_flags+=(--build-arg "$pair")
  done
fi

declare -a cache_flags=()
if [[ "$ENABLE_GHA_CACHE" == "true" ]]; then
  if [[ -n "${ACTIONS_CACHE_URL-}" || -n "${ACTIONS_RESULTS_URL-}" || "$FORCE_GHA_CACHE_FLAGS" == "true" ]]; then
    cache_flags+=(--cache-from "type=gha" --cache-to "type=gha,mode=max")
  fi
fi

has_buildx=false
if "$DOCKER_BIN" buildx version >/dev/null 2>&1; then
  has_buildx=true
fi

arch_suffix="$(platform_to_arch_suffix "$PLATFORM")"
pushed_digest=""

mkdir -p "$META_DIR"

if [[ "$OUTPUT_MODE" == "registry" ]]; then
  if [[ "$has_buildx" == "true" ]]; then
    printf 'Building and pushing %s for %s using docker buildx...\n' "$resolved_target_image" "$PLATFORM"
    declare -a push_flags=(--push)
    meta_json_file=""
    if [[ "$PUSH_BY_DIGEST" == "true" ]]; then
      mkdir -p "$DIGEST_DIR"
      meta_json_file="${META_DIR}/buildx-metadata.json"
      push_flags+=(--metadata-file "$meta_json_file")
    fi
    "$DOCKER_BIN" buildx build \
      --platform "$PLATFORM" \
      --file "$dockerfile_abs" \
      --tag "$resolved_target_image" \
      "${push_flags[@]}" \
      "${cache_flags[@]}" \
      "${build_arg_flags[@]}" \
      "$context_abs"

    if [[ "$PUSH_BY_DIGEST" == "true" && -n "$meta_json_file" && -f "$meta_json_file" ]]; then
      pushed_digest="$(jq -r '."containerimage.digest" // ""' "$meta_json_file" 2>/dev/null || true)"
      if [[ -n "$pushed_digest" ]]; then
        printf '%s\n' "$pushed_digest" > "${DIGEST_DIR}/${arch_suffix}.digest"
      fi
    fi
  else
    printf 'docker buildx not available; falling back to docker build + push for %s (%s)...\n' "$resolved_target_image" "$PLATFORM"
    "$DOCKER_BIN" build \
      --platform "$PLATFORM" \
      --file "$dockerfile_abs" \
      --tag "$resolved_target_image" \
      "${build_arg_flags[@]}" \
      "$context_abs"
    "$DOCKER_BIN" push "$resolved_target_image"
    if [[ "$PUSH_BY_DIGEST" == "true" ]]; then
      mkdir -p "$DIGEST_DIR"
      repo_digest="$("$DOCKER_BIN" image inspect --format '{{index .RepoDigests 0}}' "$resolved_target_image" 2>/dev/null || true)"
      if [[ "$repo_digest" == *"@"* ]]; then
        pushed_digest="${repo_digest#*@}"
        printf '%s\n' "$pushed_digest" > "${DIGEST_DIR}/${arch_suffix}.digest"
      fi
    fi
    if [[ "$CLEANUP_DOCKER_IMAGES" == "true" ]]; then
      "$DOCKER_BIN" rmi "$resolved_target_image" >/dev/null 2>&1 || true
    fi
  fi

  final_release_tag="$RELEASE_TAG"
  if [[ -z "$final_release_tag" ]]; then
    final_release_tag="$(platform_to_release_tag "$PLATFORM")"
  fi

  summary_file="${META_DIR}/build-summary.md"
  {
    printf '## Dockerfile Registry Push Summary\n\n'
    printf -- '- **Target Image**: `%s`\n' "$resolved_target_image"
    printf -- '- **Platform**: `%s`\n' "$PLATFORM"
    printf -- '- **Output Mode**: `%s`\n' "$OUTPUT_MODE"
    printf -- '- **GHA Cache**: `%s`\n' "$( [[ ${#cache_flags[@]} -gt 0 ]] && printf 'enabled' || printf 'disabled' )"
    if [[ -n "$pushed_digest" ]]; then
      printf -- '- **Digest**: `%s`\n' "$pushed_digest"
    fi
    printf '\n```bash\ndocker pull %s\n```\n' "$resolved_target_image"
  } > "$summary_file"

  if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
    cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [[ -n "${GITHUB_OUTPUT-}" ]]; then
    {
      printf 'target_image=%s\n' "$resolved_target_image"
      printf 'release_tag=%s\n' "$final_release_tag"
      printf 'digest=%s\n' "$pushed_digest"
      printf 'file_count=0\n'
    } >> "$GITHUB_OUTPUT"
  fi
  exit 0
fi

if [[ "$has_buildx" == "true" ]]; then
  printf 'Building %s for %s using docker buildx...\n' "$IMAGE_NAME" "$PLATFORM"
  "$DOCKER_BIN" buildx build \
    --platform "$PLATFORM" \
    --file "$dockerfile_abs" \
    --tag "$IMAGE_NAME" \
    --load \
    "${cache_flags[@]}" \
    "${build_arg_flags[@]}" \
    "$context_abs"
else
  printf 'docker buildx not available; falling back to docker build for %s (%s)...\n' "$IMAGE_NAME" "$PLATFORM"
  "$DOCKER_BIN" build \
    --platform "$PLATFORM" \
    --file "$dockerfile_abs" \
    --tag "$IMAGE_NAME" \
    "${build_arg_flags[@]}" \
    "$context_abs"
fi

pushed_summary_needed=false
if [[ "$push_to_registry" == "true" ]]; then
  printf 'Tagging and pushing %s -> %s...\n' "$IMAGE_NAME" "$resolved_target_image"
  if [[ "$resolved_target_image" != "$IMAGE_NAME" ]]; then
    "$DOCKER_BIN" tag "$IMAGE_NAME" "$resolved_target_image"
  fi
  "$DOCKER_BIN" push "$resolved_target_image"
  if [[ "$PUSH_BY_DIGEST" == "true" ]]; then
    repo_digest="$("$DOCKER_BIN" image inspect --format '{{index .RepoDigests 0}}' "$resolved_target_image" 2>/dev/null || true)"
    if [[ "$repo_digest" == *"@"* ]]; then
      pushed_digest="${repo_digest#*@}"
    fi
  fi
  if [[ "$CLEANUP_DOCKER_IMAGES" == "true" && "$resolved_target_image" != "$IMAGE_NAME" ]]; then
    "$DOCKER_BIN" rmi "$resolved_target_image" >/dev/null 2>&1 || true
  fi
  pushed_summary_needed=true
fi

if [[ "$save_archive" == "true" ]]; then
  pkg_output_mode="$OUTPUT_MODE"
  if [[ "$pkg_output_mode" == "release+registry" ]]; then
    pkg_output_mode="release"
  fi

  DOCKER_IMAGES="$IMAGE_NAME" \
  PLATFORMS="$PLATFORM" \
  COMPRESSION="$COMPRESSION" \
  MERGE_IMAGES="false" \
  OUTPUT_MODE="$pkg_output_mode" \
  SPLIT_SIZE_MB="$SPLIT_SIZE_MB" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="$CLEANUP_DOCKER_IMAGES" \
  OUTPUT_DIR="$OUTPUT_DIR" \
  META_DIR="$META_DIR" \
  RELEASE_TAG="$RELEASE_TAG" \
  WORKSPACE_ROOT="$WORKSPACE_ROOT" \
    "${SCRIPT_DIR}/package_images.sh"

  META_DIR="$META_DIR" OUTPUT_DIR="$OUTPUT_DIR" "${SCRIPT_DIR}/render_report.sh"
fi

if [[ "$pushed_summary_needed" == "true" ]]; then
  if [[ "$PUSH_BY_DIGEST" == "true" && -n "$pushed_digest" ]]; then
    mkdir -p "$DIGEST_DIR"
    printf '%s\n' "$pushed_digest" > "${DIGEST_DIR}/${arch_suffix}.digest"
  fi
  push_summary_file="${META_DIR}/push-summary.md"
  {
    printf '\n### Registry Push\n\n'
    printf -- '- **Pushed Image**: `%s`\n' "$resolved_target_image"
    if [[ -n "$pushed_digest" ]]; then
      printf -- '- **Digest**: `%s`\n' "$pushed_digest"
    fi
    printf '\n```bash\ndocker pull %s\n```\n' "$resolved_target_image"
  } > "$push_summary_file"
  if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
    cat "$push_summary_file" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [[ -n "${GITHUB_OUTPUT-}" ]]; then
    {
      printf 'target_image=%s\n' "$resolved_target_image"
      printf 'digest=%s\n' "$pushed_digest"
    } >> "$GITHUB_OUTPUT"
  fi
fi
