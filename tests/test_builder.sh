#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT="$(mktemp -d)"

cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf '[PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf '[FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (missing '$needle')"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    fail "$label (unexpectedly found '$needle')"
  else
    pass "$label"
  fi
}

assert_fails() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    fail "$label (expected failure, got success)"
  else
    pass "$label"
  fi
}

# Prepare mock workspace and binaries.
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "$MOCK_BIN"

DF_WS="${TMP_ROOT}/df-ws"
mkdir -p "$DF_WS"
cat > "${DF_WS}/Dockerfile" <<'DOCKERFILE'
FROM scratch
COPY hello.txt /hello.txt
DOCKERFILE
printf 'hello builder tests\n' > "${DF_WS}/hello.txt"

DOCKER_LOG="${TMP_ROOT}/docker.log"
cat > "${MOCK_BIN}/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'DOCKER %s\n' "\$*" >> "${DOCKER_LOG}"
if [[ "\${1-}" == "buildx" && "\${2-}" == "version" ]]; then
  printf 'github.com/docker/buildx v0.18.0\n'
  exit 0
fi
if [[ "\${1-}" == "buildx" && "\${2-}" == "build" ]]; then
  meta_file=""
  prev=""
  for arg in "\$@"; do
    if [[ "\$prev" == "--metadata-file" ]]; then
      meta_file="\$arg"
    fi
    prev="\$arg"
  done
  if [[ -n "\$meta_file" ]]; then
    printf '{"containerimage.digest":"sha256:deadbeef1234567890"}\n' > "\$meta_file"
  fi
  exit 0
fi
if [[ "\${1-}" == "image" && "\${2-}" == "inspect" ]]; then
  if [[ "\$*" == *"RepoDigests"* ]]; then
    printf 'ghcr.io/myuser/app@sha256:cafebabe9876543210\n'
  else
    printf '{"Id":"sha256:abc123","Size":4096,"Architecture":"amd64","Os":"linux","RepoTags":["myapp:v1"]}\n'
  fi
  exit 0
fi
if [[ "\${1-}" == "save" ]]; then
  printf 'FAKE_DOCKER_TAR_PAYLOAD_FOR_TEST\n'
  exit 0
fi
exit 0
EOF
chmod +x "${MOCK_BIN}/docker"

printf '=== 1. Unit Tests: build_dockerfile.sh ===\n'

# 1a. registry mode with explicit TARGET_IMAGE, GHA cache forced, and PUSH_BY_DIGEST
: > "$DOCKER_LOG"
meta_reg="${TMP_ROOT}/meta-reg"
gh_out_reg="${TMP_ROOT}/ghout-reg"
: > "$gh_out_reg"
DOCKER_BIN="${MOCK_BIN}/docker" \
SOURCE_MODE="repo_path" \
WORKSPACE_ROOT="$DF_WS" \
IMAGE_NAME="myapp:v1" \
TARGET_IMAGE="ghcr.io/myuser/myapp:v1" \
PLATFORM="linux/arm64" \
OUTPUT_MODE="registry" \
ENABLE_GHA_CACHE="true" \
FORCE_GHA_CACHE_FLAGS="true" \
PUSH_BY_DIGEST="true" \
BUILD_ARGS="FOO=bar,BAZ=qux" \
META_DIR="$meta_reg" \
GITHUB_OUTPUT="$gh_out_reg" \
  "${SCRIPTS_DIR}/build_dockerfile.sh" >/dev/null

reg_log="$(cat "$DOCKER_LOG")"
assert_contains "$reg_log" "buildx build --platform linux/arm64" "registry mode uses buildx with platform"
assert_contains "$reg_log" "--tag ghcr.io/myuser/myapp:v1" "registry mode tags TARGET_IMAGE"
assert_contains "$reg_log" "--push" "registry mode pushes directly"
assert_contains "$reg_log" "--cache-from type=gha --cache-to type=gha,mode=max" "ENABLE_GHA_CACHE adds GHA cache flags"
assert_contains "$reg_log" "--build-arg FOO=bar --build-arg BAZ=qux" "registry mode passes BUILD_ARGS"
assert_contains "$reg_log" "--metadata-file ${meta_reg}/buildx-metadata.json" "PUSH_BY_DIGEST writes metadata-file"
assert_eq "sha256:deadbeef1234567890" "$(cat "${meta_reg}/digests/arm64.digest")" "PUSH_BY_DIGEST extracts digest file"
assert_contains "$(cat "${meta_reg}/build-summary.md")" "docker pull ghcr.io/myuser/myapp:v1" "registry summary contains docker pull"
assert_contains "$(cat "$gh_out_reg")" "target_image=ghcr.io/myuser/myapp:v1" "GITHUB_OUTPUT contains target_image"
assert_contains "$(cat "$gh_out_reg")" "file_count=0" "GITHUB_OUTPUT contains file_count=0 for registry mode"

# 1b. registry mode computes TARGET_IMAGE from TARGET_REGISTRY + TARGET_NAMESPACE and omits GHA cache without URL
: > "$DOCKER_LOG"
meta_reg2="${TMP_ROOT}/meta-reg2"
env -u ACTIONS_CACHE_URL -u ACTIONS_RESULTS_URL \
DOCKER_BIN="${MOCK_BIN}/docker" \
SOURCE_MODE="repo_path" \
WORKSPACE_ROOT="$DF_WS" \
IMAGE_NAME="docker.io/library/nginx:1.27" \
TARGET_REGISTRY="GHCR.IO" \
TARGET_NAMESPACE="MyOrg" \
PRESERVE_PATH="false" \
PLATFORM="linux/amd64" \
OUTPUT_MODE="registry" \
ENABLE_GHA_CACHE="true" \
FORCE_GHA_CACHE_FLAGS="false" \
META_DIR="$meta_reg2" \
  "${SCRIPTS_DIR}/build_dockerfile.sh" >/dev/null

reg2_log="$(cat "$DOCKER_LOG")"
assert_contains "$reg2_log" "--tag ghcr.io/myorg/library-nginx:1.27" "registry mode computes flattened target image"
assert_not_contains "$reg2_log" "--cache-from type=gha" "GHA cache flags omitted when cache URL absent"

# 1c. release+registry mode loads locally, tags+pushes, exports archive, and renders report
: > "$DOCKER_LOG"
out_rr="${TMP_ROOT}/out-rr"
meta_rr="${TMP_ROOT}/meta-rr"
gh_out_rr="${TMP_ROOT}/ghout-rr"
: > "$gh_out_rr"
PATH="${MOCK_BIN}:${PATH}" \
DOCKER_BIN="${MOCK_BIN}/docker" \
SOURCE_MODE="repo_path" \
WORKSPACE_ROOT="$DF_WS" \
IMAGE_NAME="myapp:v1" \
TARGET_IMAGE="ghcr.io/myuser/myapp:v1" \
PLATFORM="linux/amd64" \
OUTPUT_MODE="release+registry" \
COMPRESSION="none" \
SPLIT_SIZE_MB="0" \
PUSH_BY_DIGEST="true" \
OUTPUT_DIR="$out_rr" \
META_DIR="$meta_rr" \
GITHUB_OUTPUT="$gh_out_rr" \
  "${SCRIPTS_DIR}/build_dockerfile.sh" >/dev/null

rr_log="$(cat "$DOCKER_LOG")"
assert_contains "$rr_log" "--load" "release+registry builds with --load"
assert_contains "$rr_log" "DOCKER tag myapp:v1 ghcr.io/myuser/myapp:v1" "release+registry tags target image"
assert_contains "$rr_log" "DOCKER push ghcr.io/myuser/myapp:v1" "release+registry pushes target image"
assert_eq "sha256:cafebabe9876543210" "$(cat "${meta_rr}/digests/amd64.digest")" "release+registry extracts RepoDigests digest"
if [[ -f "${out_rr}/myapp_v1-amd64.tar" && -f "${meta_rr}/release-body.md" && -f "${out_rr}/SHA256SUMS.txt" ]]; then
  pass "release+registry exported archive and rendered report"
else
  fail "release+registry missing archive or report files"
fi

# 1d. Validation failures for build_dockerfile.sh
assert_fails "build_dockerfile rejects invalid OUTPUT_MODE" \
  env DOCKER_BIN="${MOCK_BIN}/docker" SOURCE_MODE="repo_path" WORKSPACE_ROOT="$DF_WS" \
  IMAGE_NAME="myapp:v1" OUTPUT_MODE="invalid" "${SCRIPTS_DIR}/build_dockerfile.sh"
assert_fails "build_dockerfile rejects registry mode without target" \
  env DOCKER_BIN="${MOCK_BIN}/docker" SOURCE_MODE="repo_path" WORKSPACE_ROOT="$DF_WS" \
  IMAGE_NAME="myapp:v1" OUTPUT_MODE="registry" "${SCRIPTS_DIR}/build_dockerfile.sh"
assert_fails "build_dockerfile rejects invalid TARGET_IMAGE" \
  env DOCKER_BIN="${MOCK_BIN}/docker" SOURCE_MODE="repo_path" WORKSPACE_ROOT="$DF_WS" \
  IMAGE_NAME="myapp:v1" TARGET_IMAGE="bad;ref" OUTPUT_MODE="registry" "${SCRIPTS_DIR}/build_dockerfile.sh"
assert_fails "build_dockerfile rejects CONTEXT_PATH traversal" \
  env DOCKER_BIN="${MOCK_BIN}/docker" SOURCE_MODE="repo_path" WORKSPACE_ROOT="$DF_WS" \
  CONTEXT_PATH="../outside" IMAGE_NAME="myapp:v1" OUTPUT_MODE="artifact" "${SCRIPTS_DIR}/build_dockerfile.sh"
assert_fails "build_dockerfile rejects invalid BUILD_ARGS key" \
  env DOCKER_BIN="${MOCK_BIN}/docker" SOURCE_MODE="repo_path" WORKSPACE_ROOT="$DF_WS" \
  IMAGE_NAME="myapp:v1" BUILD_ARGS="1BAD=val" OUTPUT_MODE="artifact" "${SCRIPTS_DIR}/build_dockerfile.sh"

printf '\n=== 2. Unit Tests: mutate_image.sh (mock crane) ===\n'

CRANE_LOG="${TMP_ROOT}/crane.log"
CAPTURED_TAR="${TMP_ROOT}/captured-append.tar"
cat > "${MOCK_BIN}/crane" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'CRANE %s\n' "\$*" >> "${CRANE_LOG}"
if [[ "\${1-}" == "mutate" ]]; then
  prev=""
  for arg in "\$@"; do
    if [[ "\$prev" == "--append" && -f "\$arg" ]]; then
      cp "\$arg" "${CAPTURED_TAR}"
    fi
    prev="\$arg"
  done
  exit 0
fi
if [[ "\${1-}" == "pull" ]]; then
  out_tar="\${@: -1}"
  if [[ "\${MOCK_CRANE_LARGE-false}" == "true" ]]; then
    python3 - "\$out_tar" <<'PY'
import random, sys
rng = random.Random(42)
with open(sys.argv[1], "wb") as f:
    f.write(rng.randbytes(1300000))
PY
  else
    printf 'FAKE_CRANE_PULLED_TAR\n' > "\$out_tar"
  fi
  exit 0
fi
exit 0
EOF
chmod +x "${MOCK_BIN}/crane"

MUT_WS="${TMP_ROOT}/mut-ws"
mkdir -p "${MUT_WS}/overlay/etc"
printf 'custom-config=1\n' > "${MUT_WS}/overlay/etc/app.conf"

# Create a symlink escaping MUT_WS for traversal test.
ln -s /etc "${MUT_WS}/escape-link"

# 2a. registry mode with all mutation flags and --append layer
: > "$CRANE_LOG"
rm -f "$CAPTURED_TAR"
meta_mut="${TMP_ROOT}/meta-mut"
gh_out_mut="${TMP_ROOT}/ghout-mut"
: > "$gh_out_mut"
CRANE_BIN="${MOCK_BIN}/crane" \
SOURCE_IMAGE="nginx:alpine" \
TARGET_IMAGE="ghcr.io/myuser/nginx:custom" \
PLATFORM="linux/arm64" \
ENV_VARS=$'TZ=Asia/Shanghai\nAPP_ENV=prod' \
LABELS="org.example.role=edge,org.example.ver=1" \
ENTRYPOINT="/entrypoint.sh" \
CMD="--daemon" \
WORKDIR="/app" \
IMAGE_USER="1000:1000" \
APPEND_FILES_DIR="overlay" \
WORKSPACE_ROOT="$MUT_WS" \
OUTPUT_MODE="registry" \
META_DIR="$meta_mut" \
GITHUB_OUTPUT="$gh_out_mut" \
  "${SCRIPTS_DIR}/mutate_image.sh" >/dev/null

crane_out="$(cat "$CRANE_LOG")"
assert_contains "$crane_out" "CRANE mutate nginx:alpine -t ghcr.io/myuser/nginx:custom" "mutate_image invokes crane mutate with source and target"
assert_contains "$crane_out" "--platform linux/arm64" "mutate_image passes --platform"
assert_contains "$crane_out" "--env TZ=Asia/Shanghai --env APP_ENV=prod" "mutate_image passes --env flags"
assert_contains "$crane_out" "--label org.example.role=edge --label org.example.ver=1" "mutate_image passes --label flags"
assert_contains "$crane_out" "--entrypoint /entrypoint.sh" "mutate_image passes --entrypoint"
assert_contains "$crane_out" "--cmd --daemon" "mutate_image passes --cmd"
assert_contains "$crane_out" "--workdir /app" "mutate_image passes --workdir"
assert_contains "$crane_out" "--user 1000:1000" "mutate_image passes --user"
assert_contains "$crane_out" "--append " "mutate_image passes --append tar layer"
if [[ -f "$CAPTURED_TAR" ]] && tar -tf "$CAPTURED_TAR" | grep -q "etc/app.conf"; then
  pass "mutate_image packed APPEND_FILES_DIR into valid tar layer"
else
  fail "mutate_image appended tar layer missing etc/app.conf"
fi
assert_contains "$(cat "${meta_mut}/mutate-summary.md")" "docker pull ghcr.io/myuser/nginx:custom" "mutate_image registry summary includes pull command"
assert_contains "$(cat "$gh_out_mut")" "file_count=0" "mutate_image registry GITHUB_OUTPUT file_count=0"

# 2b. Path traversal and validation rejections
assert_fails "mutate_image rejects APPEND_FILES_DIR .. traversal" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  WORKSPACE_ROOT="$MUT_WS" APPEND_FILES_DIR="../../etc" "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects APPEND_FILES_DIR absolute escape" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  WORKSPACE_ROOT="$MUT_WS" APPEND_FILES_DIR="/etc" "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects APPEND_FILES_DIR symlink escape" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  WORKSPACE_ROOT="$MUT_WS" APPEND_FILES_DIR="escape-link" "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects invalid SOURCE_IMAGE" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx;id" TARGET_IMAGE="ghcr.io/u/n:1" \
  "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects invalid TARGET_IMAGE" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="" \
  "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects invalid PLATFORM" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  PLATFORM="linux;rm" "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects invalid ENV_VARS key" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  ENV_VARS="1BAD=val" "${SCRIPTS_DIR}/mutate_image.sh"
assert_fails "mutate_image rejects invalid OUTPUT_MODE" \
  env CRANE_BIN="${MOCK_BIN}/crane" SOURCE_IMAGE="nginx:alpine" TARGET_IMAGE="ghcr.io/u/n:1" \
  OUTPUT_MODE="release+registry" "${SCRIPTS_DIR}/mutate_image.sh"

# 2c. Offline release export + render_report.sh integration (gzip + non-split)
: > "$CRANE_LOG"
out_mut_rel="${TMP_ROOT}/out-mut-rel"
meta_mut_rel="${TMP_ROOT}/meta-mut-rel"
CRANE_BIN="${MOCK_BIN}/crane" \
SOURCE_IMAGE="nginx:alpine" \
TARGET_IMAGE="ghcr.io/myuser/nginx:custom" \
PLATFORM="linux/amd64" \
ENV_VARS="TZ=UTC" \
OUTPUT_MODE="release" \
COMPRESSION="gzip" \
SPLIT_SIZE_MB="1900" \
OUTPUT_DIR="$out_mut_rel" \
META_DIR="$meta_mut_rel" \
  "${SCRIPTS_DIR}/mutate_image.sh" >/dev/null

META_DIR="$meta_mut_rel" OUTPUT_DIR="$out_mut_rel" "${SCRIPTS_DIR}/render_report.sh" >/dev/null

expected_mut_arc="${out_mut_rel}/ghcr.io_myuser_nginx_custom-amd64.tar.gz"
if [[ -f "$expected_mut_arc" && -f "${out_mut_rel}/SHA256SUMS.txt" && -x "${out_mut_rel}/load-images.sh" ]]; then
  pass "mutate_image release export integrated with render_report.sh"
else
  fail "mutate_image release export missing archive, SHA256SUMS.txt, or load-images.sh"
fi
assert_contains "$(cat "${meta_mut_rel}/metadata.json")" '"engine": "crane"' "mutate_image metadata records engine=crane"
assert_contains "$(cat "${meta_mut_rel}/release-body.md")" "ghcr.io_myuser_nginx_custom-amd64.tar.gz" "render_report includes mutated archive filename"

# 2d. Offline artifact export with auto-split (> 1 MiB)
out_mut_split="${TMP_ROOT}/out-mut-split"
meta_mut_split="${TMP_ROOT}/meta-mut-split"
MOCK_CRANE_LARGE="true" \
CRANE_BIN="${MOCK_BIN}/crane" \
SOURCE_IMAGE="nginx:alpine" \
TARGET_IMAGE="ghcr.io/myuser/nginx:big" \
PLATFORM="linux/amd64" \
OUTPUT_MODE="artifact" \
COMPRESSION="none" \
SPLIT_SIZE_MB="1" \
OUTPUT_DIR="$out_mut_split" \
META_DIR="$meta_mut_split" \
  "${SCRIPTS_DIR}/mutate_image.sh" >/dev/null

META_DIR="$meta_mut_split" OUTPUT_DIR="$out_mut_split" "${SCRIPTS_DIR}/render_report.sh" >/dev/null

split_base="${out_mut_split}/ghcr.io_myuser_nginx_big-amd64.tar"
if [[ ! -f "$split_base" && -f "${split_base}.part00" && -f "${split_base}.part01" ]]; then
  pass "mutate_image split oversized archive into .part00 and .part01"
else
  fail "mutate_image split parts missing or unsplit file kept"
fi
meta_orig_sha="$(jq -r '.archives[0].original_sha256' "${meta_mut_split}/metadata.json")"
cat_sha="$(cat "${split_base}.part"* | sha256sum | awk '{print $1}')"
assert_eq "$meta_orig_sha" "$cat_sha" "mutate_image split SHA256 matches metadata original_sha256"

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
