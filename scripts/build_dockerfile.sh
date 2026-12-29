#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

SOURCE_MODE="$(to_lower "$(trim_str "${SOURCE_MODE-repo_path}")")"
GIT_URL="$(trim_str "${GIT_URL-}")"
GIT_REF="$(trim_str "${GIT_REF-}")"
CONTEXT_PATH="$(trim_str "${CONTEXT_PATH-.}")"
DOCKERFILE_PATH="$(trim_str "${DOCKERFILE_PATH-Dockerfile}")"
IMAGE_NAME="$(trim_str "${IMAGE_NAME-}")"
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

if docker buildx version >/dev/null 2>&1; then
  printf 'Building %s for %s using docker buildx...\n' "$IMAGE_NAME" "$PLATFORM"
  docker buildx build \
    --platform "$PLATFORM" \
    --file "$dockerfile_abs" \
    --tag "$IMAGE_NAME" \
    --load \
    "${build_arg_flags[@]}" \
    "$context_abs"
else
  printf 'docker buildx not available; falling back to docker build for %s (%s)...\n' "$IMAGE_NAME" "$PLATFORM"
  docker build \
    --platform "$PLATFORM" \
    --file "$dockerfile_abs" \
    --tag "$IMAGE_NAME" \
    "${build_arg_flags[@]}" \
    "$context_abs"
fi

DOCKER_IMAGES="$IMAGE_NAME" \
PLATFORMS="$PLATFORM" \
COMPRESSION="$COMPRESSION" \
MERGE_IMAGES="false" \
OUTPUT_MODE="$OUTPUT_MODE" \
SPLIT_SIZE_MB="$SPLIT_SIZE_MB" \
PULL_POLICY="never" \
CLEANUP_DOCKER_IMAGES="$CLEANUP_DOCKER_IMAGES" \
OUTPUT_DIR="$OUTPUT_DIR" \
META_DIR="$META_DIR" \
RELEASE_TAG="$RELEASE_TAG" \
WORKSPACE_ROOT="$WORKSPACE_ROOT" \
  "${SCRIPT_DIR}/package_images.sh"

META_DIR="$META_DIR" OUTPUT_DIR="$OUTPUT_DIR" "${SCRIPT_DIR}/render_report.sh"
