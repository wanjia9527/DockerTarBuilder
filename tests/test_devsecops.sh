#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

# shellcheck source=scripts/image_utils.sh
source "${SCRIPTS_DIR}/image_utils.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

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

assert_exit_code() {
  local expected_rc="$1"
  local label="$2"
  shift 2
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "$expected_rc" "$rc" "$label"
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

mock_bin="${TMP_ROOT}/mock-bin"
mkdir -p "$mock_bin"

# Mock syft
syft_log="${TMP_ROOT}/syft.log"
cat > "${mock_bin}/syft-mock" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "${syft_log}"
target="\${1-}"
shift || true
out=""
while (( \$# > 0 )); do
  case "\$1" in
    -o)
      spec="\$2"
      out="\${spec#spdx-json=}"
      shift 2
      ;;
    *) shift ;;
  esac
done
cat > "\$out" <<JSON
{
  "spdxVersion": "SPDX-2.3",
  "dataLicense": "CC0-1.0",
  "name": "\${target}",
  "packages": [
    {"name": "alpine-baselayout", "SPDXID": "SPDXRef-pkg-1"},
    {"name": "openssl", "SPDXID": "SPDXRef-pkg-2"}
  ]
}
JSON
EOF
chmod +x "${mock_bin}/syft-mock"

# Mock trivy (supports both SBOM spdx-json and CVE JSON scan)
trivy_log="${TMP_ROOT}/trivy.log"
cat > "${mock_bin}/trivy-mock" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "${trivy_log}"
mode="\${MOCK_TRIVY_MODE:-clean}"
format=""
output=""
while (( \$# > 0 )); do
  case "\$1" in
    --format) format="\$2"; shift 2 ;;
    --output) output="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ "\$format" == "spdx-json" ]]; then
  cat > "\$output" <<'JSON'
{
  "spdxVersion": "SPDX-2.3",
  "name": "trivy-sbom",
  "packages": [
    {"name": "busybox", "SPDXID": "SPDXRef-pkg-1"}
  ]
}
JSON
  exit 0
fi
case "\$mode" in
  clean)
    printf '{"Results":[{"Vulnerabilities":[]}]}\n'
    ;;
  critical)
    printf '{"Results":[{"Vulnerabilities":[{"VulnerabilityID":"CVE-2026-1001","PkgName":"openssl","InstalledVersion":"3.0.1","FixedVersion":"3.0.2","Severity":"CRITICAL"},{"VulnerabilityID":"CVE-2026-1002","PkgName":"curl","InstalledVersion":"8.0.0","FixedVersion":"8.1.0","Severity":"HIGH"}]}]}\n'
    ;;
  unfixed_critical)
    printf '{"Results":[{"Vulnerabilities":[{"VulnerabilityID":"CVE-2026-2001","PkgName":"libfoo","InstalledVersion":"1.0.0","FixedVersion":"","Severity":"CRITICAL"}]}]}\n'
    ;;
  high_only)
    printf '{"Results":[{"Vulnerabilities":[{"VulnerabilityID":"CVE-2026-3001","PkgName":"zlib","InstalledVersion":"1.2.11","FixedVersion":"1.2.13","Severity":"HIGH"},{"VulnerabilityID":"CVE-2026-3002","PkgName":"curl","InstalledVersion":"8.0.0","FixedVersion":"8.1.0","Severity":"HIGH"}]}]}\n'
    ;;
esac
EOF
chmod +x "${mock_bin}/trivy-mock"

# Mock dive
cat > "${mock_bin}/dive-mock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
while (( $# > 0 )); do
  case "$1" in
    --json) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cat > "$out" <<'JSON'
{
  "layer": [{"id": "l1"}, {"id": "l2"}, {"id": "l3"}],
  "image": {
    "sizeBytes": 52428800,
    "inefficientBytes": 10485760,
    "efficiencyScore": 0.912,
    "fileReference": [
      {"count": 2, "sizeBytes": 8388608, "file": "/var/cache/apt/archives/big.deb"},
      {"count": 2, "sizeBytes": 2097152, "file": "/tmp/install.log"}
    ]
  }
}
JSON
EOF
chmod +x "${mock_bin}/dive-mock"

# Mock skopeo for inspect_images.sh
cat > "${mock_bin}/skopeo-mock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1-}"
shift || true
if [[ "$cmd" == "inspect" ]]; then
  if [[ "$*" == *"--raw"* ]]; then
    printf '{"layers":[{"size":5242880}]}\n'
  else
    printf '{"Os":"linux","Architecture":"amd64","Digest":"sha256:abcdef1234567890","Created":"2026-12-01T00:00:00Z"}\n'
  fi
fi
EOF
chmod +x "${mock_bin}/skopeo-mock"

printf '=== 1. Unit Tests: generate_sbom.sh ===\n'
sbom_out="${TMP_ROOT}/sbom-out"
sbom_meta="${TMP_ROOT}/sbom-meta"
mkdir -p "$sbom_out" "$sbom_meta"
printf 'fake-archive-content\n' > "${sbom_out}/alpine_latest-amd64.tar.gz"
printf 'deadbeef  alpine_latest-amd64.tar.gz\n' > "${sbom_meta}/SHA256SUMS.txt"
cp "${sbom_meta}/SHA256SUMS.txt" "${sbom_out}/SHA256SUMS.txt"
printf '## Build Summary\n' > "${sbom_meta}/release-body.md"
cat > "${sbom_meta}/metadata.json" <<'JSON'
{
  "archives": [
    {
      "platform": "linux/amd64",
      "arch_suffix": "amd64",
      "archive_format": "docker-archive",
      "original_filename": "alpine_latest-amd64.tar.gz",
      "split": false,
      "images": [
        {"image": "alpine:latest", "saved_as": "alpine:latest"}
      ]
    }
  ]
}
JSON

step_summary="${TMP_ROOT}/step-summary-sbom.md"
: > "$step_summary"
: > "$syft_log"
SYFT_BIN="${mock_bin}/syft-mock" \
SBOM_TOOL="syft" \
META_DIR="$sbom_meta" \
OUTPUT_DIR="$sbom_out" \
GITHUB_STEP_SUMMARY="$step_summary" \
  "${SCRIPTS_DIR}/generate_sbom.sh" >/dev/null

expected_sbom="${sbom_out}/alpine_latest-amd64.spdx.json"
[[ -f "$expected_sbom" ]] && pass "generate_sbom (syft) created SPDX file" || fail "generate_sbom (syft) SPDX file missing"
assert_contains "$(cat "$syft_log")" "docker-archive:${sbom_out}/alpine_latest-amd64.tar.gz" "generate_sbom (syft) scanned local non-split archive"
expected_sha="$(sha256sum "$expected_sbom" | awk '{print $1}')"
assert_contains "$(cat "${sbom_meta}/SHA256SUMS.txt")" "${expected_sha}  alpine_latest-amd64.spdx.json" "generate_sbom appended SHA256 to META_DIR/SHA256SUMS.txt"
assert_contains "$(cat "${sbom_out}/SHA256SUMS.txt")" "${expected_sha}  alpine_latest-amd64.spdx.json" "generate_sbom appended SHA256 to OUTPUT_DIR/SHA256SUMS.txt"
assert_contains "$(cat "${sbom_meta}/release-body.md")" "Software Bill of Materials (SPDX SBOM)" "generate_sbom appended SBOM table to release-body.md"
assert_contains "$(cat "$step_summary")" "alpine_latest-amd64.spdx.json" "generate_sbom appended SBOM table to GITHUB_STEP_SUMMARY"

# Trivy fallback mode (syft nonexistent, SBOM_TOOL=auto)
sbom_out2="${TMP_ROOT}/sbom-out2"
sbom_meta2="${TMP_ROOT}/sbom-meta2"
mkdir -p "$sbom_out2" "$sbom_meta2"
: > "$trivy_log"
SYFT_BIN="nonexistent-syft-binary-xyz" \
TRIVY_CMD="${mock_bin}/trivy-mock" \
SBOM_TOOL="auto" \
DOCKER_IMAGES="busybox:1.36" \
SCAN_PLATFORM="linux/arm64" \
META_DIR="$sbom_meta2" \
OUTPUT_DIR="$sbom_out2" \
  "${SCRIPTS_DIR}/generate_sbom.sh" >/dev/null

[[ -f "${sbom_out2}/busybox_1.36-arm64.spdx.json" ]] \
  && pass "generate_sbom (auto->trivy fallback) created SPDX file from DOCKER_IMAGES" \
  || fail "generate_sbom (auto->trivy fallback) SPDX file missing"
assert_contains "$(cat "$trivy_log")" "image --format spdx-json --output ${sbom_out2}/busybox_1.36-arm64.spdx.json busybox:1.36" \
  "generate_sbom (trivy) invoked trivy image --format spdx-json"

printf '\n=== 2. Unit Tests: cve_gate.sh ===\n'
gate_meta="${TMP_ROOT}/gate-meta"
gate_summary="${TMP_ROOT}/gate-step-summary.md"
: > "$gate_summary"

# Pass when 0 critical
MOCK_TRIVY_MODE="clean" \
TRIVY_CMD="${mock_bin}/trivy-mock" \
DOCKER_IMAGES="alpine:latest" \
SCAN_PLATFORM="linux/amd64" \
MAX_CRITICAL="0" \
META_DIR="$gate_meta" \
GITHUB_STEP_SUMMARY="$gate_summary" \
  "${SCRIPTS_DIR}/cve_gate.sh" >/dev/null
pass "cve_gate passes when 0 critical CVEs"
assert_contains "$(cat "${gate_meta}/cve-gate-summary.md")" "**PASS**" "cve_gate summary reports PASS"

# Fail (exit 2) on critical CVE
assert_exit_code 2 "cve_gate exits 2 on CRITICAL CVE > MAX_CRITICAL" \
  env MOCK_TRIVY_MODE="critical" \
  TRIVY_CMD="${mock_bin}/trivy-mock" \
  DOCKER_IMAGES="alpine:latest=>custom-alpine:v1" \
  SCAN_PLATFORM="linux/amd64" \
  MAX_CRITICAL="0" \
  META_DIR="$gate_meta" \
  "${SCRIPTS_DIR}/cve_gate.sh"
assert_contains "$(cat "${gate_meta}/cve-gate-summary.md")" "**FAIL**" "cve_gate summary reports FAIL on critical"

# IGNORE_UNFIXED=true passes unfixed critical CVE
: > "$trivy_log"
MOCK_TRIVY_MODE="unfixed_critical" \
TRIVY_CMD="${mock_bin}/trivy-mock" \
DOCKER_IMAGES="alpine:latest" \
SCAN_PLATFORM="linux/amd64" \
MAX_CRITICAL="0" \
IGNORE_UNFIXED="true" \
META_DIR="$gate_meta" \
  "${SCRIPTS_DIR}/cve_gate.sh" >/dev/null
pass "cve_gate passes unfixed CRITICAL CVE when IGNORE_UNFIXED=true"
assert_contains "$(cat "$trivy_log")" "--ignore-unfixed" "cve_gate passes --ignore-unfixed flag to trivy"

# MAX_HIGH threshold enforcement
assert_exit_code 2 "cve_gate exits 2 when HIGH > MAX_HIGH" \
  env MOCK_TRIVY_MODE="high_only" \
  TRIVY_CMD="${mock_bin}/trivy-mock" \
  DOCKER_IMAGES="alpine:latest" \
  SCAN_PLATFORM="linux/amd64" \
  MAX_CRITICAL="0" \
  MAX_HIGH="1" \
  META_DIR="$gate_meta" \
  "${SCRIPTS_DIR}/cve_gate.sh"

printf '\n=== 3. Unit Tests: inspect_images.sh (Dive + FAIL_ON_CRITICAL_CVE) ===\n'
inspect_meta="${TMP_ROOT}/inspect-meta"
inspect_rc=0
MOCK_TRIVY_MODE="critical" \
SKOPEO_BIN="${mock_bin}/skopeo-mock" \
TRIVY_CMD="${mock_bin}/trivy-mock" \
DIVE_BIN="${mock_bin}/dive-mock" \
DOCKER_IMAGES="app:v1" \
SCAN_VULNERABILITIES="true" \
ANALYZE_LAYERS="true" \
FAIL_ON_CRITICAL_CVE="true" \
SCAN_PLATFORM="linux/amd64" \
META_DIR="$inspect_meta" \
  "${SCRIPTS_DIR}/inspect_images.sh" >/dev/null 2>&1 || inspect_rc=$?

assert_eq "2" "$inspect_rc" "inspect_images exits 2 when FAIL_ON_CRITICAL_CVE=true and CRITICAL > 0"
inspect_md="$(cat "${inspect_meta}/inspect-summary.md")"
assert_contains "$inspect_md" "Layer Efficiency Analysis (Dive)" "inspect_images writes Dive section"
assert_contains "$inspect_md" "91.2%" "inspect_images reports Dive efficiencyScore"
assert_contains "$inspect_md" "10.00 MiB" "inspect_images reports Dive wasted bytes"
assert_contains "$inspect_md" "/var/cache/apt/archives/big.deb" "inspect_images lists top wasted file"
assert_contains "$inspect_md" "CVE-2026-1001" "inspect_images still writes full CVE report before exiting 2"

printf '\n=== 4. Workflow Validation: build-docker-tar.yml & inspect-image.yml ===\n'
for wf_name in build-docker-tar.yml inspect-image.yml; do
  wf_path="${REPO_ROOT}/.github/workflows/${wf_name}"
  wf_json="$(yq_to_json "$wf_path")"
  input_count="$(printf '%s' "$wf_json" | jq '(.on.workflow_dispatch.inputs // {}) | length')"
  if (( input_count <= 10 )); then
    pass "${wf_name} workflow_dispatch.inputs <= 10 (${input_count})"
  else
    fail "${wf_name} workflow_dispatch.inputs > 10 (${input_count})"
  fi
  bad_interp="$(printf '%s' "$wf_json" | jq -r '
    [.jobs[]?.steps[]? | select(.run != null) | select(.run | test("\\$\\{\\{\\s*(inputs\\.|github\\.event\\.inputs\\.)")) | .name // "unnamed"] | join(", ")
  ')"
  assert_eq "" "$bad_interp" "${wf_name} has no input interpolation in run blocks"
done

build_wf_json="$(yq_to_json "${REPO_ROOT}/.github/workflows/build-docker-tar.yml")"
assert_eq "true" "$(printf '%s' "$build_wf_json" | jq '.on | has("repository_dispatch")')" "build-docker-tar.yml has repository_dispatch trigger"
assert_eq "true" "$(printf '%s' "$build_wf_json" | jq '.on | has("workflow_call")')" "build-docker-tar.yml has workflow_call trigger"
assert_eq "true" "$(printf '%s' "$build_wf_json" | jq '.on.workflow_dispatch.inputs | has("security_mode")')" "build-docker-tar.yml has security_mode input"

inspect_wf_json="$(yq_to_json "${REPO_ROOT}/.github/workflows/inspect-image.yml")"
assert_eq "true" "$(printf '%s' "$inspect_wf_json" | jq '.on.workflow_dispatch.inputs | has("analyze_layers")')" "inspect-image.yml has analyze_layers input"
assert_eq "true" "$(printf '%s' "$inspect_wf_json" | jq '.on.workflow_dispatch.inputs | has("fail_on_critical_cve")')" "inspect-image.yml has fail_on_critical_cve input"

if command -v actionlint >/dev/null 2>&1; then
  if actionlint "${REPO_ROOT}/.github/workflows/build-docker-tar.yml" "${REPO_ROOT}/.github/workflows/inspect-image.yml"; then
    pass "actionlint passes on build-docker-tar.yml and inspect-image.yml"
  else
    fail "actionlint failed on build-docker-tar.yml or inspect-image.yml"
  fi
fi

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
