#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT="$(mktemp -d)"

TEST_IMAGES=(
  "dtb-deliv-web:v1"
  "dtb-deliv-db:v1"
  "dtb-deliv-custom:v2"
  "harbor.local/offline/dtb-deliv-web:v1"
  "harbor.local/offline/dtb-deliv-db:v1"
  "harbor.local/offline/library/dtb-deliv-web:v1"
  "harbor.local/offline/team/dtb-deliv-db:v1"
  "dtb-deliv-helm:v1"
  "harbor.local/offline/dtb-deliv-helm:v1"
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

build_scratch_image() {
  local tag="$1"
  local ctx="${TMP_ROOT}/ctx-${tag//[:\/]/_}"
  mkdir -p "$ctx"
  printf 'payload-%s\n' "$tag" > "${ctx}/data.txt"
  cat > "${ctx}/Dockerfile" <<'DOCKERFILE'
FROM scratch
COPY data.txt /data.txt
DOCKERFILE
  docker build -q -t "$tag" "$ctx" >/dev/null
}

printf '=== 1. Kubernetes Multi-Document YAML Extraction ===\n'
k8s_ws="${TMP_ROOT}/k8s-ws"
mkdir -p "$k8s_ws"
cat > "${k8s_ws}/multi.yml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  template:
    spec:
      initContainers:
        - name: wait
          image: busybox:1.36 # inline comment
      containers:
        - name: nginx
          image: "nginx:1.27"
      ephemeralContainers:
        - name: debugger
          image: 'nicolaka/netshoot:latest'
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: nightly
spec:
  jobTemplate:
    spec:
      template:
        spec:
          containers:
            - image: alpine:3.20
              name: job
---
apiVersion: v1
kind: Pod
metadata:
  name: standalone
spec:
  containers:
    - name: app
      image: nginx:1.27
    - name: cache
      image: redis:7-alpine
YAML

expected_k8s=$'busybox:1.36\nnginx:1.27\nnicolaka/netshoot:latest\nalpine:3.20\nredis:7-alpine'

got_k8s_explicit="$("${SCRIPTS_DIR}/parse_images.sh" "k8s:file:multi.yml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_explicit" "parse_images k8s:file: multi-doc (yq)"

got_k8s_explicit_awk="$(FORCE_AWK_YAML=true "${SCRIPTS_DIR}/parse_images.sh" "k8s:file:multi.yml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_explicit_awk" "parse_images k8s:file: multi-doc (FORCE_AWK_YAML)"

got_k8s_auto="$("${SCRIPTS_DIR}/parse_images.sh" "file:multi.yml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_auto" "parse_images auto-detects K8s manifest in file:*.yml (yq)"

got_k8s_auto_awk="$(FORCE_AWK_YAML=true "${SCRIPTS_DIR}/parse_images.sh" "file:multi.yml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_auto_awk" "parse_images auto-detects K8s manifest in file:*.yml (FORCE_AWK_YAML)"

assert_fails "parse_images k8s:file: rejects path traversal" \
  "${SCRIPTS_DIR}/parse_images.sh" "k8s:file:../../etc/passwd" "$k8s_ws"

# Mock curl for k8s:url: and auto-detect url:
mock_bin="${TMP_ROOT}/mock-bin"
mkdir -p "$mock_bin"
cat > "${mock_bin}/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
out=""
while (( \$# > 0 )); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --proto|--max-time|--max-filesize) shift 2 ;;
    --) shift; shift ;;
    -*) shift ;;
    *) shift ;;
  esac
done
cp "${k8s_ws}/multi.yml" "\$out"
EOF
chmod +x "${mock_bin}/curl"

got_k8s_url="$(CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "k8s:url:https://example.com/manifests.yaml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_url" "parse_images k8s:url: fetches and extracts K8s images"

got_k8s_url_auto="$(CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "url:https://example.com/manifests.yaml" "$k8s_ws")"
assert_eq "$expected_k8s" "$got_k8s_url_auto" "parse_images url: auto-detects K8s manifest"

assert_fails "parse_images k8s:url: rejects http://" \
  env CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "k8s:url:http://example.com/m.yaml" "$k8s_ws"
assert_fails "parse_images k8s:url: rejects localhost" \
  env CURL_BIN="${mock_bin}/curl" "${SCRIPTS_DIR}/parse_images.sh" "k8s:url:https://localhost/m.yaml" "$k8s_ws"

printf '\n=== 2. Helm Chart Token Extraction (mock HELM_BIN) ===\n'
helm_log="${TMP_ROOT}/helm.log"
helm_ws="${TMP_ROOT}/helm-ws"
mkdir -p "${helm_ws}/mychart"
printf 'apiVersion: v2\nname: mychart\nversion: 1.0.0\n' > "${helm_ws}/mychart/Chart.yaml"
printf 'fake-tgz\n' > "${helm_ws}/mychart-1.0.0.tgz"

cat > "${mock_bin}/helm" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'HELM %s\n' "\$*" >> "${helm_log}"
cmd="\${1-}"
shift || true
if [[ "\$cmd" == "template" ]]; then
  cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: helm-app
spec:
  template:
    spec:
      initContainers:
        - name: init
          image: dtb-deliv-web:v1
      containers:
        - name: app
          image: dtb-deliv-helm:v1
YAML
elif [[ "\$cmd" == "pull" ]]; then
  dest=""
  while (( \$# > 0 )); do
    case "\$1" in
      --destination|-d) dest="\$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [[ -n "\$dest" ]]; then
    mkdir -p "\$dest"
    printf 'mocked-helm-chart-tgz\n' > "\${dest}/demo-1.2.3.tgz"
  fi
elif [[ "\$cmd" == "package" ]]; then
  dest=""
  while (( \$# > 0 )); do
    case "\$1" in
      -d|--destination) dest="\$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [[ -n "\$dest" ]]; then
    mkdir -p "\$dest"
    printf 'packaged-local-chart-tgz\n' > "\${dest}/mychart-1.0.0.tgz"
  fi
fi
EOF
chmod +x "${mock_bin}/helm"

expected_helm=$'dtb-deliv-web:v1\ndtb-deliv-helm:v1'

: > "$helm_log"
got_helm_file="$(HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:file:mychart" "$helm_ws")"
assert_eq "$expected_helm" "$got_helm_file" "parse_images helm:file: directory"
assert_contains "$(cat "$helm_log")" "HELM template release ${helm_ws}/mychart" "helm:file: invoked helm template"

: > "$helm_log"
got_helm_tgz="$(HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:file:mychart-1.0.0.tgz" "$helm_ws")"
assert_eq "$expected_helm" "$got_helm_tgz" "parse_images helm:file: .tgz"

: > "$helm_log"
got_helm_oci="$(HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:oci://registry-1.docker.io/bitnamicharts/nginx@18.0.0" "$helm_ws")"
assert_eq "$expected_helm" "$got_helm_oci" "parse_images helm:oci:// with version"
assert_contains "$(cat "$helm_log")" "HELM template release oci://registry-1.docker.io/bitnamicharts/nginx --version 18.0.0" "helm:oci:// passes --version"

: > "$helm_log"
got_helm_https="$(HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:https://charts.example.com/repo#demo@1.2.3" "$helm_ws")"
assert_eq "$expected_helm" "$got_helm_https" "parse_images helm:https:// repo#chart@version"
assert_contains "$(cat "$helm_log")" "HELM template release demo --repo https://charts.example.com/repo --version 1.2.3" "helm:https:// passes --repo and --version"

assert_fails "parse_images helm:file: rejects traversal" \
  env HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:file:../../etc" "$helm_ws"
assert_fails "parse_images helm:https:// rejects http://" \
  env HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:https://127.0.0.1/repo#demo" "$helm_ws"
assert_fails "parse_images helm:https:// rejects missing #chart" \
  env HELM_BIN="${mock_bin}/helm" "${SCRIPTS_DIR}/parse_images.sh" "helm:https://charts.example.com/repo" "$helm_ws"

printf '\n=== 3. Multi-Runtime load-images.sh Tests ===\n'
loader_meta="${TMP_ROOT}/loader-meta"
loader_out="${TMP_ROOT}/loader-out"
mkdir -p "$loader_meta" "$loader_out"
cat > "${loader_meta}/metadata.json" <<'JSON'
{
  "repository": "wanjia9527/DockerTarBuilder",
  "build_time_utc": "2027-01-01 00:00:00 UTC",
  "build_time_cn": "2027-01-01 08:00",
  "output_mode": "release",
  "compression": "gzip",
  "engine": "docker",
  "archive_format": "docker-archive",
  "merge_images": false,
  "release_tag": "DockerTarBuilder-AMD64",
  "file_count": 2,
  "platforms": ["linux/amd64"],
  "archives": [
    {
      "platform": "linux/amd64",
      "arch_suffix": "amd64",
      "compression": "gzip",
      "engine": "docker",
      "archive_format": "docker-archive",
      "original_filename": "app.tar.gz",
      "original_size": 100,
      "original_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "raw_size": 200,
      "split": false,
      "images": [{"image": "app:v1", "saved_as": "app:v1"}],
      "files": [{"name": "app.tar.gz", "size": 100, "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]
    }
  ]
}
JSON

META_DIR="$loader_meta" OUTPUT_DIR="$loader_out" GENERATE_LOAD_SCRIPT="true" "${SCRIPTS_DIR}/render_report.sh" >/dev/null
loader_sh="${loader_out}/load-images.sh"

if shellcheck -S warning "$loader_sh" >/dev/null 2>&1; then
  pass "Generated multi-runtime load-images.sh passes shellcheck"
else
  fail "Generated multi-runtime load-images.sh failed shellcheck"
fi

# Create dummy single and split archives for dry-run tests.
printf 'gz' > "${loader_out}/app.tar.gz"
printf 'zst' > "${loader_out}/app-z.tar.zst"
printf 'tar' > "${loader_out}/app-raw.tar"
printf 'p0' > "${loader_out}/big.tar.gz.part00"
printf 'p1' > "${loader_out}/big.tar.gz.part01"
printf 'z0' > "${loader_out}/bigz.tar.zst.part00"
printf 'z1' > "${loader_out}/bigz.tar.zst.part01"

out_default="$(bash "$loader_sh" --dry-run --skip-verify "${loader_out}/app.tar.gz")"
assert_contains "$out_default" "docker load -i ${loader_out}/app.tar.gz" "load-images.sh default --dry-run uses docker load -i"

out_podman="$(bash "$loader_sh" --runtime podman --dry-run --skip-verify "${loader_out}/app.tar.gz" "${loader_out}/big.tar.gz.part00" "${loader_out}/big.tar.gz.part01")"
assert_contains "$out_podman" "gzip -dc ${loader_out}/app.tar.gz | podman load" "load-images.sh podman single gzip"
assert_contains "$out_podman" "gzip -dc | podman load" "load-images.sh podman split gzip"

out_nerdctl="$(bash "$loader_sh" --runtime nerdctl --namespace custom-ns --dry-run --skip-verify "${loader_out}/app-z.tar.zst" "${loader_out}/bigz.tar.zst.part00" "${loader_out}/bigz.tar.zst.part01")"
assert_contains "$out_nerdctl" "zstd -dc ${loader_out}/app-z.tar.zst | nerdctl -n custom-ns load" "load-images.sh nerdctl single zstd with --namespace"
assert_contains "$out_nerdctl" "zstd -dc | nerdctl -n custom-ns load" "load-images.sh nerdctl split zstd with --namespace"

out_ctr="$(bash "$loader_sh" --runtime ctr --namespace myns --dry-run --skip-verify "${loader_out}/app.tar.gz" "${loader_out}/app-raw.tar" "${loader_out}/big.tar.gz.part00" "${loader_out}/big.tar.gz.part01")"
assert_contains "$out_ctr" "gzip -dc ${loader_out}/app.tar.gz | ctr -n myns images import -" "load-images.sh ctr single gzip"
assert_contains "$out_ctr" "cat ${loader_out}/app-raw.tar | ctr -n myns images import -" "load-images.sh ctr single raw tar"
assert_contains "$out_ctr" "gzip -dc | ctr -n myns images import -" "load-images.sh ctr split gzip"

out_k3s="$(bash "$loader_sh" --runtime k3s --dry-run --skip-verify "${loader_out}/app.tar.gz" "${loader_out}/bigz.tar.zst.part00" "${loader_out}/bigz.tar.zst.part01")"
assert_contains "$out_k3s" "gzip -dc ${loader_out}/app.tar.gz | k3s ctr -n k8s.io images import -" "load-images.sh k3s single gzip"
assert_contains "$out_k3s" "zstd -dc | k3s ctr -n k8s.io images import -" "load-images.sh k3s split zstd"

assert_fails "load-images.sh rejects invalid --runtime" bash "$loader_sh" --runtime invalid --dry-run

printf '\n=== 4. bundle_compose.sh Tests (Compose & Helm) ===\n'
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  fail "Docker daemon is not available for bundle_compose.sh integration tests"
else
  # 4a. Compose file: with IMAGE_REWRITE_PREFIX + EXTRA_RETAGS
  build_scratch_image "dtb-deliv-web:v1"
  build_scratch_image "dtb-deliv-db:v1"
  comp_ws="${TMP_ROOT}/comp-ws"
  mkdir -p "$comp_ws"
  cat > "${comp_ws}/docker-compose.yml" <<'YAML'
services:
  web:
    image: dtb-deliv-web:v1 # keep comment
    ports:
      - "8080:80"
  db:
    image: "dtb-deliv-db:v1"
  local:
    build: .
YAML

  comp_out="${TMP_ROOT}/comp-out"
  comp_meta="${TMP_ROOT}/comp-meta"
  STACK_SOURCE="file:docker-compose.yml" \
  WORKSPACE_ROOT="$comp_ws" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="release" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="false" \
  IMAGE_REWRITE_PREFIX="harbor.local/offline" \
  EXTRA_RETAGS="dtb-deliv-db:v1=>dtb-deliv-custom:v2" \
  OUTPUT_DIR="$comp_out" \
  META_DIR="$comp_meta" \
    "${SCRIPTS_DIR}/bundle_compose.sh" >/dev/null

  offline_yml="${comp_out}/docker-compose.offline.yml"
  [[ -f "$offline_yml" ]] && pass "bundle_compose created docker-compose.offline.yml" || fail "docker-compose.offline.yml missing"
  offline_content="$(cat "$offline_yml")"
  assert_contains "$offline_content" "image: harbor.local/offline/dtb-deliv-web:v1 # keep comment" "Compose rewrite applied IMAGE_REWRITE_PREFIX and preserved comment"
  assert_contains "$offline_content" 'image: "dtb-deliv-custom:v2"' "Compose rewrite applied EXTRA_RETAGS override and preserved quotes"
  assert_contains "$(cat "${comp_out}/images-list.txt")" "harbor.local/offline/dtb-deliv-web:v1" "images-list.txt lists rewritten web image"
  assert_contains "$(cat "${comp_out}/images-list.txt")" "dtb-deliv-custom:v2" "images-list.txt lists extra-retagged db image"
  [[ -f "${comp_out}/SHA256SUMS.txt" ]] && pass "Compose bundle includes SHA256SUMS.txt" || fail "Compose bundle missing SHA256SUMS.txt"
  [[ -x "${comp_out}/load-images.sh" ]] && pass "Compose bundle includes executable load-images.sh" || fail "Compose bundle missing executable load-images.sh"
  [[ -x "${comp_out}/deploy-stack.sh" ]] && pass "Compose bundle includes executable deploy-stack.sh" || fail "Compose bundle missing executable deploy-stack.sh"

  if shellcheck -S warning "${comp_out}/deploy-stack.sh" >/dev/null 2>&1; then
    pass "Generated Compose deploy-stack.sh passes shellcheck"
  else
    fail "Generated Compose deploy-stack.sh failed shellcheck"
  fi

  deploy_dry="$(bash "${comp_out}/deploy-stack.sh" --dry-run --runtime podman)"
  assert_contains "$deploy_dry" "podman load" "deploy-stack.sh forwards --runtime podman to load-images.sh"
  assert_contains "$deploy_dry" "docker compose -f ${offline_yml} up -d" "deploy-stack.sh --dry-run prints compose up"

  deploy_down_dry="$(bash "${comp_out}/deploy-stack.sh" --down --dry-run)"
  assert_contains "$deploy_down_dry" "docker compose -f ${offline_yml} down" "deploy-stack.sh --down --dry-run prints compose down"

  # 4b. Compose inline: base64: mode
  b64_compose="$(printf 'services:\n  web:\n    image: dtb-deliv-web:v1\n' | base64 -w0)"
  inl_out="${TMP_ROOT}/inl-out"
  inl_meta="${TMP_ROOT}/inl-meta"
  STACK_SOURCE="inline:base64:${b64_compose}" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="none" \
  OUTPUT_MODE="artifact" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="false" \
  OUTPUT_DIR="$inl_out" \
  META_DIR="$inl_meta" \
    "${SCRIPTS_DIR}/bundle_compose.sh" >/dev/null
  [[ -f "${inl_out}/docker-compose.offline.yml" ]] && pass "bundle_compose inline base64: succeeded" || fail "bundle_compose inline base64: missing output"

  # 4c. Mocked Helm bundle (helm:https://...#demo@1.2.3)
  build_scratch_image "dtb-deliv-helm:v1"
  helm_out="${TMP_ROOT}/helm-out"
  helm_meta="${TMP_ROOT}/helm-meta"
  HELM_BIN="${mock_bin}/helm" \
  STACK_SOURCE="helm:https://charts.example.com/repo#demo@1.2.3" \
  PLATFORMS="linux/amd64" \
  COMPRESSION="gzip" \
  OUTPUT_MODE="release" \
  PULL_POLICY="never" \
  CLEANUP_DOCKER_IMAGES="false" \
  EXTRA_RETAGS="dtb-deliv-web:v1=>harbor.local/offline/dtb-deliv-web:v1" \
  OUTPUT_DIR="$helm_out" \
  META_DIR="$helm_meta" \
    "${SCRIPTS_DIR}/bundle_compose.sh" >/dev/null

  [[ -f "${helm_out}/demo-1.2.3.tgz" ]] && pass "Helm bundle pulled demo-1.2.3.tgz into OUTPUT_DIR" || fail "Helm bundle missing demo-1.2.3.tgz"
  [[ -f "${helm_out}/images-list.txt" ]] && pass "Helm bundle created images-list.txt" || fail "Helm bundle missing images-list.txt"
  [[ -x "${helm_out}/deploy-stack.sh" ]] && pass "Helm bundle created executable deploy-stack.sh" || fail "Helm bundle missing executable deploy-stack.sh"

  if shellcheck -S warning "${helm_out}/deploy-stack.sh" >/dev/null 2>&1; then
    pass "Generated Helm deploy-stack.sh passes shellcheck"
  else
    fail "Generated Helm deploy-stack.sh failed shellcheck"
  fi

  helm_deploy_dry="$(bash "${helm_out}/deploy-stack.sh" --dry-run --release myrel --helm-namespace prod --runtime ctr --namespace k8s.io)"
  assert_contains "$helm_deploy_dry" "ctr -n k8s.io images import -" "Helm deploy-stack.sh forwards --runtime ctr"
  assert_contains "$helm_deploy_dry" "helm upgrade --install myrel ${helm_out}/demo-1.2.3.tgz -n prod --create-namespace" "Helm deploy-stack.sh --dry-run prints helm upgrade"

  helm_down_dry="$(bash "${helm_out}/deploy-stack.sh" --down --dry-run --release myrel --helm-namespace prod)"
  assert_contains "$helm_down_dry" "helm uninstall myrel -n prod" "Helm deploy-stack.sh --down --dry-run prints helm uninstall"
fi

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
