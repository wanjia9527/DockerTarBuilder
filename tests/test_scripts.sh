#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

# shellcheck source=scripts/image_utils.sh
source "${SCRIPTS_DIR}/image_utils.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
TEST_IMAGES=(
  "dtb-test-single:v1"
  "dtb-test-retagged:v2"
  "dtb-test-merge-a:v1"
  "dtb-test-merge-b:v1"
  "dtb-test-split:v1"
  "dtb-test-df:v1"
  "dtb-test-inline:v1"
  "dtb-test-inline-b64:v1"
)

cleanup() {
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    for img in "${TEST_IMAGES[@]}"; do
      docker rmi -f "$img" >/dev/null 2>&1 || true
    done
  fi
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

assert_fails() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    fail "$label (expected failure, got success)"
  else
    pass "$label"
  fi
}

yq_to_json() {
  local file="$1"
  local yq_ver
  yq_ver="$(yq --version 2>&1 || true)"
  if printf '%s' "$yq_ver" | grep -qi 'mikefarah'; then
    yq -o=json '.' "$file"
  else
    yq '.' "$file"
  fi
}

printf '=== 1. Static Workflow Audit Tests ===\n'
for wf in "${REPO_ROOT}"/.github/workflows/*.yml; do
  wf_name="$(basename "$wf")"
  if ! wf_json="$(yq_to_json "$wf" 2>/dev/null)"; then
    fail "YAML parse: ${wf_name}"
    continue
  fi
  pass "YAML parse: ${wf_name}"

  wf_raw="$(cat "$wf")"
  if printf '%s' "$wf_raw" | grep -qE 'ubuntu-22\.04|actions/checkout@v4|actions/upload-artifact@v4|softprops/action-gh-release@v2|softprops/action-gh-release@master'; then
    fail "No deprecated runner/action in ${wf_name}"
  else
    pass "No deprecated runner/action in ${wf_name}"
  fi

  has_perm="$(printf '%s' "$wf_json" | jq 'has("permissions")')"
  assert_eq "true" "$has_perm" "Explicit permissions declared in ${wf_name}"

  input_count="$(printf '%s' "$wf_json" | jq '(.on.workflow_dispatch.inputs // {}) | length')"
  if (( input_count <= 10 )); then
    pass "workflow_dispatch inputs <= 10 in ${wf_name} (count=${input_count})"
  else
    fail "workflow_dispatch inputs > 10 in ${wf_name} (count=${input_count})"
  fi

  # Ensure no direct interpolation of inputs inside any run: block.
  bad_interp="$(printf '%s' "$wf_json" | jq -r '
    [.jobs[]?.steps[]? | select(.run != null) | select(.run | test("\\$\\{\\{\\s*(inputs\\.|github\\.event\\.inputs\\.)")) | .name // "unnamed"] | join(", ")
  ')"
  assert_eq "" "$bad_interp" "No input interpolation inside run blocks in ${wf_name}"

  # Ensure every referenced ./scripts/*.sh exists and is executable.
  mapfile -t script_refs < <(printf '%s' "$wf_raw" | grep -oE '\./scripts/[A-Za-z0-9_.-]+\.sh' | sort -u || true)
  for ref in "${script_refs[@]}"; do
    target="${REPO_ROOT}/${ref#./}"
    if [[ -x "$target" ]]; then
      pass "Referenced script executable: ${wf_name} -> ${ref}"
    else
      fail "Referenced script missing or not executable: ${wf_name} -> ${ref}"
    fi
  done
done

printf '\n=== 2. Unit Tests: image_utils.sh ===\n'
assert_eq "amd64" "$(platform_to_arch_suffix "linux/amd64")" "arch suffix amd64"
assert_eq "arm64" "$(platform_to_arch_suffix "linux/arm64")" "arch suffix arm64"
assert_eq "arm64" "$(platform_to_arch_suffix "linux/arm64/v8")" "arch suffix arm64/v8"
assert_eq "arm32" "$(platform_to_arch_suffix "linux/arm/v7")" "arch suffix arm/v7 -> arm32"
assert_eq "armv6" "$(platform_to_arch_suffix "linux/arm/v6")" "arch suffix arm/v6 -> armv6"
assert_eq "386" "$(platform_to_arch_suffix "linux/386")" "arch suffix 386"
assert_eq "riscv64" "$(platform_to_arch_suffix "linux/riscv64")" "arch suffix riscv64"

assert_eq "DockerTarBuilder-AMD64" "$(platform_to_release_tag "linux/amd64")" "release tag AMD64"
assert_eq "DockerTarBuilder-ARM64" "$(platform_to_release_tag "linux/arm64")" "release tag ARM64"
assert_eq "DockerTarBuilder-ARM32" "$(platform_to_release_tag "linux/arm/v7")" "release tag ARM32"
assert_eq "DockerTarBuilder-MULTI" "$(platform_to_release_tag "linux/amd64,linux/arm64")" "release tag MULTI"

assert_eq "alpine_latest-amd64" "$(sanitize_image_filename "alpine:latest" "amd64")" "sanitize simple image"
assert_eq "ghcr.io_owner_app_sha256_abc123-arm64" "$(sanitize_image_filename "ghcr.io/owner/app@sha256:abc123" "arm64")" "sanitize digest image"
assert_eq "localhost_5000_ns_img_v1.2-amd64" "$(sanitize_image_filename "localhost:5000/ns/img:v1.2" "amd64")" "sanitize registry port image"

assert_eq ".tar.gz" "$(compression_ext "gzip")" "compression_ext gzip"
assert_eq ".tar.zst" "$(compression_ext "zstd")" "compression_ext zstd"
assert_eq ".tar" "$(compression_ext "none")" "compression_ext none"
assert_fails "compression_ext invalid" compression_ext "bz2"

assert_eq "512 B" "$(human_size 512)" "human_size bytes"
assert_eq "2.00 KiB" "$(human_size 2048)" "human_size KiB"
assert_eq "1.50 MiB" "$(human_size 1572864)" "human_size MiB"
assert_eq "1.00 GiB" "$(human_size 1073741824)" "human_size GiB"

validate_platform "linux/amd64" && pass "validate_platform valid 2-part" || fail "validate_platform valid 2-part"
validate_platform "linux/arm/v7" && pass "validate_platform valid 3-part" || fail "validate_platform valid 3-part"
assert_fails "validate_platform rejects invalid" validate_platform "linux;id"

validate_image_ref "alpine:latest" && pass "validate_image_ref simple" || fail "validate_image_ref simple"
validate_image_ref "localhost:5000/org/app:v1.0-rc1+b2" && pass "validate_image_ref port+tag" || fail "validate_image_ref port+tag"
validate_image_ref "ghcr.io/owner/img@sha256:deadbeef" && pass "validate_image_ref digest" || fail "validate_image_ref digest"
assert_fails "validate_image_ref rejects semicolon" validate_image_ref "alpine;id"
assert_fails "validate_image_ref rejects command sub" validate_image_ref "\$(id)"
assert_fails "validate_image_ref rejects leading dash" validate_image_ref "-bad:tag"

assert_eq "ghcr.io/myuser/alpine:latest" \
  "$(compute_target_image "alpine" "GHCR.IO" "MyUser" "false")" \
  "compute_target_image defaults tag & lowercases"
assert_eq "ghcr.io/myuser/library-nginx:1.27" \
  "$(compute_target_image "docker.io/library/nginx:1.27" "ghcr.io" "MyUser" "false")" \
  "compute_target_image flattens repo path"
assert_eq "ghcr.io/myuser/library/nginx:1.27" \
  "$(compute_target_image "docker.io/library/nginx:1.27" "ghcr.io" "MyUser" "true")" \
  "compute_target_image preserves repo path"
assert_eq "ghcr.io/myuser/myorg-myapp:V1.2" \
  "$(compute_target_image "MyOrg/MyApp:V1.2" "ghcr.io" "MyUser" "false")" \
  "compute_target_image preserves tag case"
assert_eq "ghcr.io/myuser/team/app:latest" \
  "$(compute_target_image "localhost:5000/team/app" "ghcr.io" "MyUser" "true")" \
  "compute_target_image handles registry port without tag"
assert_eq "ghcr.io/myuser/owner-repo@sha256:abcdef1234" \
  "$(compute_target_image "ghcr.io/Owner/Repo@sha256:abcdef1234" "ghcr.io" "MyUser" "false")" \
  "compute_target_image preserves digest"

printf '\n=== 3. Unit Tests: parse_images.sh ===\n'
parsed="$( "${SCRIPTS_DIR}/parse_images.sh" "  alpine:latest ， nginx:alpine , alpine:latest"$'\n'"busybox:1.36  " "$REPO_ROOT" )"
expected_parsed=$'alpine:latest\nnginx:alpine\nbusybox:1.36'
assert_eq "$expected_parsed" "$parsed" "parse_images handles CN comma, comma, newline, whitespace, dedup"

parsed_txt="$( "${SCRIPTS_DIR}/parse_images.sh" "file:examples/images.txt" "$REPO_ROOT" )"
expected_txt=$'alpine:latest\nbusybox:stable-glibc\nalpine/curl:latest'
assert_eq "$expected_txt" "$parsed_txt" "parse_images parses examples/images.txt"

parsed_compose="$( "${SCRIPTS_DIR}/parse_images.sh" "file:examples/docker-compose.yml" "$REPO_ROOT" )"
expected_compose=$'nginx:alpine\nredis:7-alpine\nalpine:latest'
assert_eq "$expected_compose" "$parsed_compose" "parse_images parses examples/docker-compose.yml"

assert_fails "parse_images rejects path traversal" "${SCRIPTS_DIR}/parse_images.sh" "file:../../etc/passwd" "$REPO_ROOT"
assert_fails "parse_images rejects absolute escape" "${SCRIPTS_DIR}/parse_images.sh" "file:/etc/passwd" "$REPO_ROOT"
assert_fails "parse_images rejects shell injection ;" "${SCRIPTS_DIR}/parse_images.sh" "alpine;id" "$REPO_ROOT"
assert_fails "parse_images rejects command sub" "${SCRIPTS_DIR}/parse_images.sh" "\$(id)" "$REPO_ROOT"
assert_fails "parse_images rejects empty input" "${SCRIPTS_DIR}/parse_images.sh" "   , ，  " "$REPO_ROOT"

# Compose file with a build-only service (no image key) and services with image keys.
compose_ws="${TMP_ROOT}/compose-ws"
mkdir -p "$compose_ws"
cat > "${compose_ws}/compose.yml" <<'YAML'
services:
  app:
    build: .
  web:
    image: nginx:alpine
  worker:
    image: 'busybox:1.36' # inline comment
YAML
parsed_build_yq="$( "${SCRIPTS_DIR}/parse_images.sh" "file:compose.yml" "$compose_ws" )"
expected_build_compose=$'nginx:alpine\nbusybox:1.36'
assert_eq "$expected_build_compose" "$parsed_build_yq" "parse_images skips build-only service (yq)"
parsed_build_awk="$( FORCE_AWK_YAML=true "${SCRIPTS_DIR}/parse_images.sh" "file:compose.yml" "$compose_ws" )"
assert_eq "$expected_build_compose" "$parsed_build_awk" "parse_images skips build-only service (FORCE_AWK_YAML)"

assert_fails "package_images propagates parse_images failure on invalid ref" \
  env DOCKER_IMAGES="alpine;id" PLATFORMS="linux/amd64" PULL_POLICY="never" \
  OUTPUT_DIR="${TMP_ROOT}/bad-out" META_DIR="${TMP_ROOT}/bad-meta" \
  "${SCRIPTS_DIR}/package_images.sh"
assert_fails "sync_registry propagates parse_images failure on invalid ref" \
  env DOCKER_IMAGES="alpine;id" TARGET_REGISTRY="ghcr.io" TARGET_NAMESPACE="myuser" DRY_RUN="true" \
  META_DIR="${TMP_ROOT}/bad-sync-meta" \
  "${SCRIPTS_DIR}/sync_registry.sh"

# v2.1 image_utils helpers
validate_image_entry "nginx:alpine=>my-nginx:v1" && pass "validate_image_entry accepts retag" || fail "validate_image_entry accepts retag"
assert_fails "validate_image_entry rejects double =>" validate_image_entry "a:1=>b:2=>c:3"
assert_fails "validate_image_entry rejects bad dst" validate_image_entry "nginx:alpine=>bad;id"
assert_eq $'nginx:alpine\tmy-nginx:v1' "$(split_image_retag "nginx:alpine=>my-nginx:v1")" "split_image_retag splits src=>dst"
assert_eq $'alpine:latest\talpine:latest' "$(split_image_retag "alpine:latest")" "split_image_retag handles single ref"
validate_https_url "https://raw.githubusercontent.com/owner/repo/main/docker-compose.yml" && pass "validate_https_url accepts public https" || fail "validate_https_url accepts public https"
assert_fails "validate_https_url rejects http" validate_https_url "http://example.com/list.txt"
assert_fails "validate_https_url rejects file://" validate_https_url "file:///etc/passwd"
assert_fails "validate_https_url rejects 127.0.0.1" validate_https_url "https://127.0.0.1/list.txt"
assert_fails "validate_https_url rejects localhost" validate_https_url "https://localhost/list.txt"
assert_fails "validate_https_url rejects metadata IP" validate_https_url "https://169.254.169.254/latest"
assert_eq $'linux\tarm\tv7' "$(split_platform_parts "linux/arm/v7")" "split_platform_parts 3-part"
assert_eq $'linux\tamd64\t' "$(split_platform_parts "linux/amd64")" "split_platform_parts 2-part"

# v2.1 parse_images url: & retag tests using mock curl
mock_bin="${TMP_ROOT}/mock-bin"
mkdir -p "$mock_bin"
cat > "${mock_bin}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while (( $# > 0 )); do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --proto|--max-time|--max-filesize) shift 2 ;;
    --) shift; url="$1"; shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$url" == *".yml" ]]; then
  cat > "$out" <<'YAML'
services:
  api:
    image: nginx:alpine
  db:
    image: postgres:16-alpine
YAML
else
  cat > "$out" <<'TXT'
# remote list
busybox:1.36
alpine:latest=>my-alpine:v1
TXT
fi
EOF
chmod +x "${mock_bin}/curl"

parsed_url_yml="$( CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "url:https://example.com/docker-compose.yml" "$REPO_ROOT" )"
assert_eq $'nginx:alpine\npostgres:16-alpine' "$parsed_url_yml" "parse_images fetches remote Compose URL"
parsed_url_txt="$( CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "url:https://example.com/images.txt" "$REPO_ROOT" )"
assert_eq $'busybox:1.36\nalpine:latest=>my-alpine:v1' "$parsed_url_txt" "parse_images fetches remote text URL with retag"
assert_fails "parse_images rejects http url:" env CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "url:http://example.com/a.txt" "$REPO_ROOT"
assert_fails "parse_images rejects loopback url:" env CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "url:https://127.0.0.1/a.txt" "$REPO_ROOT"
assert_eq "nginx:alpine=>my-nginx:v1" "$("${SCRIPTS_DIR}/parse_images.sh" "nginx:alpine=>my-nginx:v1" "$REPO_ROOT")" "parse_images accepts direct retag"
assert_fails "parse_images rejects double =>" "${SCRIPTS_DIR}/parse_images.sh" "nginx:alpine=>a=>b" "$REPO_ROOT"
assert_fails "parse_images rejects bad retag dst" "${SCRIPTS_DIR}/parse_images.sh" "nginx:alpine=>bad;id" "$REPO_ROOT"

printf '\n=== 4. Unit Tests: sync_registry.sh (mock skopeo) ===\n'
skopeo_log="${TMP_ROOT}/skopeo.log"
cat > "${mock_bin}/skopeo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1-}" == "login" ]]; then
  pw="\$(cat)"
  printf 'LOGIN %s pw_len=%d\n' "\$*" "\${#pw}" >> "${skopeo_log}"
else
  printf 'CMD %s\n' "\$*" >> "${skopeo_log}"
fi
EOF
chmod +x "${mock_bin}/skopeo"

sync_meta="${TMP_ROOT}/sync-meta"
SKOPEO_BIN="${mock_bin}/skopeo" \
DOCKER_IMAGES="docker.io/library/Alpine:latest, MyOrg/App:v2" \
TARGET_REGISTRY="ghcr.io" \
TARGET_NAMESPACE="MyUser" \
PLATFORM="all" \
PRESERVE_PATH="false" \
TARGET_USERNAME="myuser" \
TARGET_PASSWORD="secret-token-value" \
META_DIR="$sync_meta" \
WORKSPACE_ROOT="$REPO_ROOT" \
  "${SCRIPTS_DIR}/sync_registry.sh"

skopeo_out="$(cat "$skopeo_log")"
assert_contains "$skopeo_out" "LOGIN login ghcr.io -u myuser --password-stdin pw_len=18" "sync_registry uses --password-stdin"
assert_contains "$skopeo_out" "CMD copy --retry-times 3 --all docker://docker.io/library/Alpine:latest docker://ghcr.io/myuser/library-alpine:latest" "sync_registry copies --all and lowercases"
assert_contains "$skopeo_out" "CMD copy --retry-times 3 --all docker://MyOrg/App:v2 docker://ghcr.io/myuser/myorg-app:v2" "sync_registry flattens namespace"
assert_contains "$(cat "${sync_meta}/sync-summary.md")" "docker pull ghcr.io/myuser/library-alpine:latest" "sync_registry summary includes pull command"

: > "$skopeo_log"
SKOPEO_BIN="${mock_bin}/skopeo" \
DOCKER_IMAGES="nginx:1.27, alpine:latest=>custom-alpine:v1" \
TARGET_REGISTRY="registry.example.com" \
TARGET_NAMESPACE="OpsTeam" \
PLATFORM="linux/arm/v7" \
PRESERVE_PATH="true" \
META_DIR="$sync_meta" \
WORKSPACE_ROOT="$REPO_ROOT" \
  "${SCRIPTS_DIR}/sync_registry.sh"

skopeo_out_v7="$(cat "$skopeo_log")"
assert_contains "$skopeo_out_v7" "CMD --override-os linux --override-arch arm --override-variant v7 copy --retry-times 3 docker://nginx:1.27 docker://registry.example.com/opsteam/nginx:1.27" "sync_registry places --override-* before copy"
assert_contains "$skopeo_out_v7" "docker://alpine:latest docker://registry.example.com/opsteam/custom-alpine:v1" "sync_registry supports src=>dst custom destination"

printf '\n=== 5. Unit Tests: cleanup_releases.sh (mock gh) ===\n'
gh_log="${TMP_ROOT}/gh.log"
# Fixed now: 2026-12-29T00:00:00Z -> epoch via date
now_epoch="$(date -u -d '2026-12-29T00:00:00Z' +%s)"
cat > "${mock_bin}/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\$*" == *"-X DELETE"* ]]; then
  printf 'DELETE %s\n' "\$*" >> "${gh_log}"
  exit 0
fi
cat <<'JSON'
[
  {
    "tag_name": "DockerTarBuilder-AMD64",
    "assets": [
      {"id": 101, "name": "newest.tar.gz", "size": 1000, "updated_at": "2026-12-28T00:00:00Z"},
      {"id": 102, "name": "second.tar.gz", "size": 2000, "updated_at": "2026-11-01T00:00:00Z"},
      {"id": 103, "name": "old-kept-within-days.tar.gz", "size": 3000, "updated_at": "2026-12-10T00:00:00Z"},
      {"id": 104, "name": "old-delete-me.tar.gz", "size": 4000, "updated_at": "2026-10-01T00:00:00Z"},
      {"id": 105, "name": "no-timestamp.tar.gz", "size": 1500, "updated_at": "", "created_at": ""}
    ]
  },
  {
    "tag_name": "v1.0.0-unrelated",
    "assets": [
      {"id": 999, "name": "keep-me.tar.gz", "size": 5000, "updated_at": "2020-01-01T00:00:00Z"}
    ]
  }
]
JSON
EOF
chmod +x "${mock_bin}/gh"

: > "$gh_log"
GH_BIN="${mock_bin}/gh" \
GH_REPOSITORY="wanjia9527/DockerTarBuilder" \
TAG_NAME="all" \
OLDER_THAN_DAYS="30" \
KEEP_LATEST_N="1" \
DRY_RUN="true" \
NOW_EPOCH="$now_epoch" \
  "${SCRIPTS_DIR}/cleanup_releases.sh" >/dev/null

assert_eq "" "$(cat "$gh_log")" "cleanup_releases DRY_RUN=true issues zero DELETE calls"

cleanup_summary="$(GH_BIN="${mock_bin}/gh" \
GH_REPOSITORY="wanjia9527/DockerTarBuilder" \
TAG_NAME="all" \
OLDER_THAN_DAYS="30" \
KEEP_LATEST_N="1" \
DRY_RUN="false" \
NOW_EPOCH="$now_epoch" \
  "${SCRIPTS_DIR}/cleanup_releases.sh")"

gh_deletes="$(cat "$gh_log")"
assert_contains "$gh_deletes" "assets/102" "cleanup_releases deletes old asset 102"
assert_contains "$gh_deletes" "assets/104" "cleanup_releases deletes old asset 104"
assert_contains "$cleanup_summary" "kept (no timestamp)" "cleanup_releases reports kept (no timestamp) for empty timestamp"
if [[ "$gh_deletes" == *"assets/101"* || "$gh_deletes" == *"assets/103"* || "$gh_deletes" == *"assets/105"* || "$gh_deletes" == *"assets/999"* ]]; then
  fail "cleanup_releases deleted a protected/unrelated/no-timestamp asset: $gh_deletes"
else
  pass "cleanup_releases keeps newest, within-threshold, no-timestamp, and unrelated release assets"
fi

printf '\n=== 6. Real Docker Offline Integration Tests ===\n'
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  fail "Docker daemon is not available for integration tests"
else
  # Helper to build tiny local FROM scratch images cleanly offline.
  build_scratch_image() {
    local tag="$1"
    local size_bytes="$2"
    local ctx="${TMP_ROOT}/ctx-${tag//[:\/]/_}"
    mkdir -p "$ctx"
    python3 - "$ctx/payload.bin" "$size_bytes" "$tag" <<'PY'
import hashlib, random, sys
path, size, seed_str = sys.argv[1], int(sys.argv[2]), sys.argv[3]
seed = int(hashlib.sha256(seed_str.encode()).hexdigest()[:8], 16)
rng = random.Random(seed)
with open(path, "wb") as f:
    f.write(rng.randbytes(size))
PY
    cat > "$ctx/Dockerfile" <<'DOCKERFILE'
FROM scratch
COPY payload.bin /payload.bin
DOCKERFILE
    docker build -q -t "$tag" "$ctx" >/dev/null
  }

  # 6a. Single image packaging: gzip (pigz), zstd, none
  for comp in gzip zstd none; do
    build_scratch_image "dtb-test-single:v1" 4096
    out_dir="${TMP_ROOT}/out-${comp}"
    meta_dir="${TMP_ROOT}/meta-${comp}"
    gh_out="${TMP_ROOT}/ghout-${comp}"
    : > "$gh_out"
    DOCKER_IMAGES="dtb-test-single:v1" \
    PLATFORMS="linux/amd64" \
    COMPRESSION="$comp" \
    MERGE_IMAGES="false" \
    OUTPUT_MODE="artifact" \
    SPLIT_SIZE_MB="0" \
    PULL_POLICY="never" \
    CLEANUP_DOCKER_IMAGES="true" \
    OUTPUT_DIR="$out_dir" \
    META_DIR="$meta_dir" \
    GITHUB_OUTPUT="$gh_out" \
      "${SCRIPTS_DIR}/package_images.sh"

    META_DIR="$meta_dir" "${SCRIPTS_DIR}/render_report.sh" >/dev/null

    expected_ext="$(compression_ext "$comp")"
    expected_file="${out_dir}/dtb-test-single_v1-amd64${expected_ext}"
    if [[ -f "$expected_file" ]]; then
      pass "Single package created (${comp}): $(basename "$expected_file")"
    else
      fail "Single package missing (${comp}): $expected_file"
    fi

    assert_contains "$(cat "$gh_out")" "file_count=1" "GITHUB_OUTPUT file_count=1 (${comp})"
    assert_contains "$(cat "$gh_out")" "single_file_path=${expected_file}" "GITHUB_OUTPUT single_file_path (${comp})"
    assert_contains "$(cat "${meta_dir}/release-body.md")" "docker load -i dtb-test-single_v1-amd64${expected_ext}" "Report has exact load cmd (${comp})"

    # Ensure image was cleaned up, then restore from archive.
    if docker image inspect "dtb-test-single:v1" >/dev/null 2>&1; then
      fail "Image was not cleaned up after packaging (${comp})"
    else
      pass "Local image cleaned up after packaging (${comp})"
    fi

    if [[ "$comp" == "zstd" ]]; then
      # Prefer native docker load -i; fallback message check via zstd -dc works on all daemons.
      if docker load -i "$expected_file" >/dev/null 2>&1 || zstd -dc "$expected_file" | docker load >/dev/null 2>&1; then
        pass "Reloaded ${comp} archive into Docker"
      else
        fail "Failed to reload ${comp} archive into Docker"
      fi
    else
      docker load -i "$expected_file" >/dev/null
      pass "Reloaded ${comp} archive into Docker"
    fi
    docker image inspect "dtb-test-single:v1" >/dev/null 2>&1 \
      && pass "Restored image inspectable (${comp})" \
      || fail "Restored image missing after load (${comp})"
    docker rmi -f "dtb-test-single:v1" >/dev/null 2>&1 || true
  done

  # 6b. Multi-image merged packaging
  build_scratch_image "dtb-test-merge-a:v1" 4096
  build_scratch_image "dtb-test-merge-b:v1" 4096
  out_merge="${TMP_ROOT}/out-merge"
  meta_merge="${TMP_ROOT}/meta-merge"
  DOCKER_IMAGES="dtb-test-merge-a:v1, dtb-test-merge-b:v1" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="gzip" \
  MERGE_IMAGES="true" \
  OUTPUT_MODE="release" \
  SPLIT_SIZE_MB="1900" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="true" \
  OUTPUT_DIR="$out_merge" \
  META_DIR="$meta_merge" \
    "${SCRIPTS_DIR}/package_images.sh"

  merged_file="${out_merge}/merged-2images-amd64.tar.gz"
  [[ -f "$merged_file" ]] && pass "Merged archive created" || fail "Merged archive missing"
  docker load -i "$merged_file" >/dev/null
  if docker image inspect "dtb-test-merge-a:v1" >/dev/null 2>&1 && docker image inspect "dtb-test-merge-b:v1" >/dev/null 2>&1; then
    pass "Both merged images restored from single archive"
  else
    fail "Failed to restore both merged images"
  fi
  docker rmi -f "dtb-test-merge-a:v1" "dtb-test-merge-b:v1" >/dev/null 2>&1 || true

  # 6c. Auto-split packaging (> 1 MiB threshold on ~2.7 MiB incompressible payload)
  build_scratch_image "dtb-test-split:v1" 2800000
  out_split="${TMP_ROOT}/out-split"
  meta_split="${TMP_ROOT}/meta-split"
  DOCKER_IMAGES="dtb-test-split:v1" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="gzip" \
  MERGE_IMAGES="false" \
  OUTPUT_MODE="release" \
  SPLIT_SIZE_MB="1" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="true" \
  OUTPUT_DIR="$out_split" \
  META_DIR="$meta_split" \
    "${SCRIPTS_DIR}/package_images.sh"

  META_DIR="$meta_split" "${SCRIPTS_DIR}/render_report.sh" >/dev/null

  orig_split_file="${out_split}/dtb-test-split_v1-amd64.tar.gz"
  if [[ -f "$orig_split_file" ]]; then
    fail "Unsplit archive should be removed after splitting"
  else
    pass "Unsplit archive removed after splitting"
  fi
  if [[ -f "${orig_split_file}.part00" && -f "${orig_split_file}.part01" && -f "${orig_split_file}.part02" ]]; then
    pass "Split parts .part00, .part01, .part02 created"
  else
    fail "Expected split parts missing in ${out_split}"
  fi

  meta_sha="$(jq -r '.archives[0].original_sha256' "${meta_split}/metadata.json")"
  cat_sha="$(cat "${orig_split_file}.part"* | sha256sum | awk '{print $1}')"
  assert_eq "$meta_sha" "$cat_sha" "Merged split parts SHA256 matches metadata original_sha256"
  assert_contains "$(cat "${meta_split}/release-body.md")" "cat dtb-test-split_v1-amd64.tar.gz.part* | docker load" "Report includes split streaming load command"
  assert_contains "$(cat "${meta_split}/summary.md")" "$meta_sha" "Summary includes full SHA256"

  cat "${orig_split_file}.part"* | docker load >/dev/null
  docker image inspect "dtb-test-split:v1" >/dev/null 2>&1 \
    && pass "Split archive streamed directly into docker load" \
    || fail "Split archive failed to restore image"
  docker rmi -f "dtb-test-split:v1" >/dev/null 2>&1 || true

  # 6d. Dockerfile build integration test (repo_path mode)
  df_ws="${TMP_ROOT}/df-ws"
  mkdir -p "$df_ws"
  cat > "${df_ws}/Dockerfile" <<'DOCKERFILE'
FROM scratch
ARG BUILD_LABEL=default
LABEL org.example.test="${BUILD_LABEL}"
COPY hello.txt /hello.txt
DOCKERFILE
  printf 'hello dockertarbuilder v2\n' > "${df_ws}/hello.txt"

  out_df="${TMP_ROOT}/out-df"
  meta_df="${TMP_ROOT}/meta-df"
  SOURCE_MODE="repo_path" \
  WORKSPACE_ROOT="$df_ws" \
  CONTEXT_PATH="." \
  DOCKERFILE_PATH="Dockerfile" \
  IMAGE_NAME="dtb-test-df:v1" \
  PLATFORM="linux/amd64" \
  BUILD_ARGS="BUILD_LABEL=ci-ok" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="artifact" \
  SPLIT_SIZE_MB="0" \
  OUTPUT_DIR="$out_df" \
  META_DIR="$meta_df" \
    "${SCRIPTS_DIR}/build_dockerfile.sh"

  df_archive="${out_df}/dtb-test-df_v1-amd64.tar.gz"
  [[ -f "$df_archive" ]] && pass "build_dockerfile created archive" || fail "build_dockerfile archive missing"
  docker load -i "$df_archive" >/dev/null
  got_label="$(docker image inspect "dtb-test-df:v1" --format '{{index .Config.Labels "org.example.test"}}')"
  assert_eq "ci-ok" "$got_label" "build_dockerfile applied BUILD_ARGS and reloaded image"
  docker rmi -f "dtb-test-df:v1" >/dev/null 2>&1 || true

  # 6e. Retag packaging (src=>dst)
  build_scratch_image "dtb-test-single:v1" 4096
  out_retag="${TMP_ROOT}/out-retag"
  meta_retag="${TMP_ROOT}/meta-retag"
  DOCKER_IMAGES="dtb-test-single:v1=>dtb-test-retagged:v2" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="release" \
  SPLIT_SIZE_MB="1900" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="true" \
  OUTPUT_DIR="$out_retag" \
  META_DIR="$meta_retag" \
    "${SCRIPTS_DIR}/package_images.sh"
  GH_PROXY_PREFIX="https://mirror.example.com" META_DIR="$meta_retag" OUTPUT_DIR="$out_retag" "${SCRIPTS_DIR}/render_report.sh" >/dev/null

  retag_archive="${out_retag}/dtb-test-retagged_v2-amd64.tar.gz"
  [[ -f "$retag_archive" ]] && pass "Retag archive named after dst image" || fail "Retag archive missing"
  assert_contains "$(cat "${meta_retag}/release-body.md")" "https://mirror.example.com/https://github.com/" "GH_PROXY_PREFIX applied to download commands"
  assert_contains "$(cat "${meta_retag}/release-body.md")" "dtb-test-retagged:v2" "Report shows Saved As dst tag"
  docker load -i "$retag_archive" >/dev/null
  docker image inspect "dtb-test-retagged:v2" >/dev/null 2>&1 \
    && pass "Retagged image loaded under dst tag" \
    || fail "Retagged image missing under dst tag"
  docker rmi -f "dtb-test-single:v1" "dtb-test-retagged:v2" >/dev/null 2>&1 || true

  # 6f. Generated load-images.sh lint + real execution (standalone + split + SHA256SUMS.txt)
  loader_dir="${TMP_ROOT}/loader-dir"
  mkdir -p "$loader_dir"
  cp "${out_retag}/dtb-test-retagged_v2-amd64.tar.gz" "${loader_dir}/"
  cp "${out_split}/dtb-test-split_v1-amd64.tar.gz.part"* "${loader_dir}/"
  cp "${out_retag}/load-images.sh" "${loader_dir}/"
  cat "${meta_retag}/SHA256SUMS.txt" "${meta_split}/SHA256SUMS.txt" > "${loader_dir}/SHA256SUMS.txt"
  if shellcheck -S warning "${loader_dir}/load-images.sh" >/dev/null 2>&1; then
    pass "Generated load-images.sh passes shellcheck"
  else
    fail "Generated load-images.sh failed shellcheck"
  fi
  bash "${loader_dir}/load-images.sh" >/dev/null
  if docker image inspect "dtb-test-retagged:v2" >/dev/null 2>&1 && docker image inspect "dtb-test-split:v1" >/dev/null 2>&1; then
    pass "load-images.sh verified checksums and loaded standalone + split archives"
  else
    fail "load-images.sh did not restore both standalone and split images"
  fi
  docker rmi -f "dtb-test-retagged:v2" "dtb-test-split:v1" >/dev/null 2>&1 || true

  # 6g. Real skopeo export engine integration tests (docker-archive & oci-archive)
  if command -v skopeo >/dev/null 2>&1; then
    build_scratch_image "dtb-test-single:v1" 4096
    out_sk_da="${TMP_ROOT}/out-sk-da"
    meta_sk_da="${TMP_ROOT}/meta-sk-da"
    DOCKER_IMAGES="dtb-test-single:v1" \
    PLATFORMS="linux/amd64" \
    EXPORT_ENGINE="skopeo" \
    ARCHIVE_FORMAT="docker-archive" \
    COMPRESSION="gzip" \
    OUTPUT_MODE="artifact" \
    SPLIT_SIZE_MB="0" \
    PULL_POLICY="never" \
    CLEANUP_DOCKER_IMAGES="true" \
    OUTPUT_DIR="$out_sk_da" \
    META_DIR="$meta_sk_da" \
      "${SCRIPTS_DIR}/package_images.sh"
    sk_da_file="${out_sk_da}/dtb-test-single_v1-amd64.tar.gz"
    [[ -f "$sk_da_file" ]] && pass "skopeo docker-archive created" || fail "skopeo docker-archive missing"
    docker load -i "$sk_da_file" >/dev/null
    docker image inspect "dtb-test-single:v1" >/dev/null 2>&1 \
      && pass "skopeo docker-archive reloaded into Docker" \
      || fail "skopeo docker-archive failed to reload"

    out_sk_oci="${TMP_ROOT}/out-sk-oci"
    meta_sk_oci="${TMP_ROOT}/meta-sk-oci"
    DOCKER_IMAGES="dtb-test-single:v1" \
    PLATFORMS="linux/amd64" \
    EXPORT_ENGINE="skopeo" \
    ARCHIVE_FORMAT="oci-archive" \
    COMPRESSION="gzip" \
    OUTPUT_MODE="artifact" \
    SPLIT_SIZE_MB="0" \
    PULL_POLICY="never" \
    CLEANUP_DOCKER_IMAGES="true" \
    OUTPUT_DIR="$out_sk_oci" \
    META_DIR="$meta_sk_oci" \
      "${SCRIPTS_DIR}/package_images.sh"
    META_DIR="$meta_sk_oci" OUTPUT_DIR="$out_sk_oci" "${SCRIPTS_DIR}/render_report.sh" >/dev/null
    sk_oci_file="${out_sk_oci}/dtb-test-single_v1-amd64-oci.tar.gz"
    if [[ -f "$sk_oci_file" ]] && tar -tzf "$sk_oci_file" | grep -qx "oci-layout"; then
      pass "skopeo oci-archive contains valid oci-layout"
    else
      fail "skopeo oci-archive missing or invalid oci-layout"
    fi
    assert_contains "$(cat "${meta_sk_oci}/release-body.md")" "podman load -i" "OCI report includes podman load command"
    # Single-file artifact must not copy load-images.sh into OUTPUT_DIR.
    if [[ -f "${out_sk_oci}/load-images.sh" ]]; then
      fail "Single-file artifact OUTPUT_DIR should not contain load-images.sh"
    else
      pass "Single-file artifact OUTPUT_DIR stays strictly single file"
    fi
  else
    fail "skopeo is not installed for offline skopeo integration tests"
  fi

  # 6h. build_dockerfile inline mode (\n escaped AND base64:)
  # Use a local layered base image so docker save works on both containerd and classic overlay2 daemons.
  build_scratch_image "dtb-test-single:v1" 4096
  out_in="${TMP_ROOT}/out-inline"
  meta_in="${TMP_ROOT}/meta-inline"
  SOURCE_MODE="inline" \
  SOURCE_CONTENT='FROM dtb-test-single:v1\nLABEL org.example.inline="newline-ok"' \
  IMAGE_NAME="dtb-test-inline:v1" \
  PLATFORM="linux/amd64" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="artifact" \
  SPLIT_SIZE_MB="0" \
  OUTPUT_DIR="$out_in" \
  META_DIR="$meta_in" \
    "${SCRIPTS_DIR}/build_dockerfile.sh"
  docker load -i "${out_in}/dtb-test-inline_v1-amd64.tar.gz" >/dev/null
  got_in_label="$(docker image inspect "dtb-test-inline:v1" --format '{{index .Config.Labels "org.example.inline"}}')"
  assert_eq "newline-ok" "$got_in_label" "build_dockerfile inline \\n mode builds and reloads"
  docker rmi -f "dtb-test-inline:v1" >/dev/null 2>&1 || true

  b64_df="$(printf 'FROM dtb-test-single:v1\nLABEL org.example.inline="b64-ok"\n' | base64 -w0)"
  out_b64="${TMP_ROOT}/out-inline-b64"
  meta_b64="${TMP_ROOT}/meta-inline-b64"
  SOURCE_MODE="inline" \
  SOURCE_CONTENT="base64:${b64_df}" \
  IMAGE_NAME="dtb-test-inline-b64:v1" \
  PLATFORM="linux/amd64" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="artifact" \
  SPLIT_SIZE_MB="0" \
  OUTPUT_DIR="$out_b64" \
  META_DIR="$meta_b64" \
    "${SCRIPTS_DIR}/build_dockerfile.sh"
  docker load -i "${out_b64}/dtb-test-inline-b64_v1-amd64.tar.gz" >/dev/null
  got_b64_label="$(docker image inspect "dtb-test-inline-b64:v1" --format '{{index .Config.Labels "org.example.inline"}}')"
  assert_eq "b64-ok" "$got_b64_label" "build_dockerfile inline base64: mode builds and reloads"
  docker rmi -f "dtb-test-inline-b64:v1" "dtb-test-single:v1" >/dev/null 2>&1 || true
fi

printf '\n=== 7. Unit Tests: inspect_images.sh (mock skopeo & trivy) ===\n'
cat > "${mock_bin}/skopeo-inspect" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1-}"
shift || true
if [[ "$cmd" == "list-tags" ]]; then
  printf '{"Repository":"docker.io/library/huge","Tags":["1.0","2.0","latest"]}\n'
elif [[ "$cmd" == "inspect" ]]; then
  args="$*"
  if [[ "$args" == *"@sha256:aaa111"* ]]; then
    # 2100 MiB -> triggers >1900 MiB split warning
    printf '{"layers":[{"size":2202009600}]}\n'
  elif [[ "$args" == *"@sha256:bbb222"* ]]; then
    printf '{"layers":[{"size":10485760}]}\n'
  else
    printf '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"},"digest":"sha256:aaa111"},{"platform":{"os":"linux","architecture":"arm64","variant":"v8"},"digest":"sha256:bbb222"}]}\n'
  fi
fi
EOF
chmod +x "${mock_bin}/skopeo-inspect"

cat > "${mock_bin}/trivy-mock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '{"Results":[{"Vulnerabilities":[{"VulnerabilityID":"CVE-2026-0001","PkgName":"openssl","InstalledVersion":"3.0.1","FixedVersion":"3.0.2","Severity":"CRITICAL"},{"VulnerabilityID":"CVE-2026-0002","PkgName":"curl","InstalledVersion":"8.0.0","FixedVersion":"","Severity":"HIGH"}]}]}\n'
EOF
chmod +x "${mock_bin}/trivy-mock"

inspect_meta="${TMP_ROOT}/inspect-meta"
SKOPEO_BIN="${mock_bin}/skopeo-inspect" \
TRIVY_CMD="${mock_bin}/trivy-mock" \
DOCKER_IMAGES="huge:latest" \
LIST_TAGS="true" \
SCAN_VULNERABILITIES="true" \
SCAN_PLATFORM="linux/amd64" \
META_DIR="$inspect_meta" \
  "${SCRIPTS_DIR}/inspect_images.sh" >/dev/null

inspect_md="$(cat "${inspect_meta}/inspect-summary.md")"
assert_contains "$inspect_md" ">1900 MiB" "inspect_images flags oversized platform"
assert_contains "$inspect_md" "linux/arm64/v8" "inspect_images lists multi-arch variant"
assert_contains "$inspect_md" "latest, 2.0, 1.0" "inspect_images lists latest tags"
assert_contains "$inspect_md" "CVE-2026-0001" "inspect_images includes CRITICAL CVE"
assert_contains "$inspect_md" "**CRITICAL**: \`1\` | **HIGH**: \`1\`" "inspect_images summarizes CVE counts"

printf '\n=== 8. Unit Tests: run_watchlist.sh (mock skopeo) ===\n'
wl_log="${TMP_ROOT}/wl.log"
wl_file="${TMP_ROOT}/watchlist.yml"
cat > "$wl_file" <<'YAML'
defaults:
  platform: all
  preserve_path: false
images:
  - source: same/img:1.0
    enabled: true
  - source: changed/img:2.0
    enabled: true
  - source: disabled/img:3.0
    enabled: false
YAML

cat > "${mock_bin}/skopeo-wl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
args="\$*"
if [[ "\$1" == "login" ]]; then
  cat >/dev/null
  exit 0
elif [[ "\$args" == *"copy"* ]]; then
  printf 'COPY %s\n' "\$args" >> "${wl_log}"
  exit 0
elif [[ "\$args" == *"inspect --raw"* ]]; then
  if [[ "\$args" == *"same/img:1.0"* || "\$args" == *"same-img:1.0"* ]]; then
    printf '{"manifest":"identical"}'
  elif [[ "\$args" == *"changed/img:2.0"* ]]; then
    printf '{"manifest":"new-v2"}'
  elif [[ "\$args" == *"changed-img:2.0"* ]]; then
    printf '{"manifest":"old-v1"}'
  else
    exit 1
  fi
fi
EOF
chmod +x "${mock_bin}/skopeo-wl"

: > "$wl_log"
wl_meta="${TMP_ROOT}/wl-meta"
SKOPEO_BIN="${mock_bin}/skopeo-wl" \
WATCHLIST_FILE="$wl_file" \
TARGET_REGISTRY="ghcr.io" \
TARGET_NAMESPACE="MyUser" \
FORCE_SYNC="false" \
DRY_RUN="false" \
META_DIR="$wl_meta" \
  "${SCRIPTS_DIR}/run_watchlist.sh" >/dev/null

wl_calls="$(cat "$wl_log")"
if [[ "$wl_calls" == *"same/img:1.0"* || "$wl_calls" == *"disabled/img:3.0"* ]]; then
  fail "run_watchlist copied skipped/disabled image: $wl_calls"
else
  pass "run_watchlist skips unchanged digest and disabled images"
fi
assert_contains "$wl_calls" "docker://changed/img:2.0 docker://ghcr.io/myuser/changed-img:2.0" "run_watchlist copies changed digest image"
assert_contains "$(cat "${wl_meta}/watchlist-summary.md")" "skipped (up-to-date)" "run_watchlist summary records skipped status"

: > "$wl_log"
SKOPEO_BIN="${mock_bin}/skopeo-wl" \
WATCHLIST_FILE="$wl_file" \
TARGET_REGISTRY="ghcr.io" \
TARGET_NAMESPACE="MyUser" \
FORCE_SYNC="true" \
DRY_RUN="false" \
META_DIR="$wl_meta" \
  "${SCRIPTS_DIR}/run_watchlist.sh" >/dev/null

wl_force_calls="$(cat "$wl_log")"
assert_contains "$wl_force_calls" "docker://same/img:1.0 docker://ghcr.io/myuser/same-img:1.0" "run_watchlist FORCE_SYNC=true copies matching digest"
if [[ "$wl_force_calls" == *"disabled/img:3.0"* ]]; then
  fail "run_watchlist FORCE_SYNC=true copied disabled image: $wl_force_calls"
else
  pass "run_watchlist FORCE_SYNC=true respects enabled=false"
fi

printf '\n=== Test Summary ===\n'
printf 'Passed: %d | Failed: %d\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
