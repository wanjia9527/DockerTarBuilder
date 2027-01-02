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

printf '=== 1. action.yml Structure Tests ===\n'
action_file="${REPO_ROOT}/action.yml"
if action_json="$(yq_to_json "$action_file" 2>/dev/null)"; then
  pass "YAML parse: action.yml"
  assert_eq "composite" "$(printf '%s' "$action_json" | jq -r '.runs.using')" "action.yml uses composite runner"
  for inp in mode docker_images platform compression export_mode merge_images split_size_mb output_dir target_registry target_namespace; do
    has_inp="$(printf '%s' "$action_json" | jq --arg k "$inp" '.inputs | has($k)')"
    assert_eq "true" "$has_inp" "action.yml input exists: ${inp}"
  done
  for outp in file_count single_file_path release_tag output_dir; do
    has_out="$(printf '%s' "$action_json" | jq --arg k "$outp" '.outputs | has($k)')"
    assert_eq "true" "$has_out" "action.yml output exists: ${outp}"
  done
  bad_action_interp="$(printf '%s' "$action_json" | jq -r '
    [.runs.steps[]? | select(.run != null) | select(.run | test("\\$\\{\\{\\s*inputs\\.")) | .name // "unnamed"] | join(", ")
  ')"
  assert_eq "" "$bad_action_interp" "action.yml has no direct inputs interpolation inside run blocks"
else
  fail "YAML parse: action.yml"
fi

printf '\n=== 2. Issue Form Template Tests ===\n'
tpl_file="${REPO_ROOT}/.github/ISSUE_TEMPLATE/build-image.yml"
if tpl_json="$(yq_to_json "$tpl_file" 2>/dev/null)"; then
  pass "YAML parse: .github/ISSUE_TEMPLATE/build-image.yml"
  for field_id in action images platform compression export_mode merge_images target_registry; do
    has_field="$(printf '%s' "$tpl_json" | jq --arg id "$field_id" 'any(.body[]; .id == $id)')"
    assert_eq "true" "$has_field" "build-image.yml has field: ${field_id}"
  done
else
  fail "YAML parse: .github/ISSUE_TEMPLATE/build-image.yml"
fi

printf '\n=== 3. Triggers Workflow Static Checks ===\n'
for wf_name in issue-ops.yml pr-precheck.yml sync-to-registry.yml; do
  wf="${REPO_ROOT}/.github/workflows/${wf_name}"
  if wf_json="$(yq_to_json "$wf" 2>/dev/null)"; then
    pass "YAML parse: ${wf_name}"
  else
    fail "YAML parse: ${wf_name}"
    continue
  fi
  wf_raw="$(cat "$wf")"
  if printf '%s' "$wf_raw" | grep -qE 'ubuntu-22\.04|actions/checkout@v4|actions/upload-artifact@v4|softprops/action-gh-release@v2|softprops/action-gh-release@master'; then
    fail "No deprecated runner/action in ${wf_name}"
  else
    pass "No deprecated runner/action in ${wf_name}"
  fi
  assert_eq "true" "$(printf '%s' "$wf_json" | jq 'has("permissions")')" "Explicit permissions in ${wf_name}"
  input_count="$(printf '%s' "$wf_json" | jq '(.on.workflow_dispatch.inputs // {}) | length')"
  if (( input_count <= 10 )); then
    pass "workflow_dispatch inputs <= 10 in ${wf_name} (count=${input_count})"
  else
    fail "workflow_dispatch inputs > 10 in ${wf_name} (count=${input_count})"
  fi
  bad_interp="$(printf '%s' "$wf_json" | jq -r '
    [.jobs[]?.steps[]? | select(.run != null) | select(.run | test("\\$\\{\\{\\s*(inputs\\.|github\\.event\\.(inputs|issue|comment|client_payload)\\.)")) | .name // "unnamed"] | join(", ")
  ')"
  assert_eq "" "$bad_interp" "No untrusted/input interpolation in run blocks: ${wf_name}"
done

# Verify sync-to-registry.yml has all 3 trigger types
sync_json="$(yq_to_json "${REPO_ROOT}/.github/workflows/sync-to-registry.yml")"
assert_eq "true" "$(printf '%s' "$sync_json" | jq '.on | has("workflow_dispatch")')" "sync-to-registry.yml has workflow_dispatch"
assert_eq "true" "$(printf '%s' "$sync_json" | jq '.on | has("repository_dispatch")')" "sync-to-registry.yml has repository_dispatch"
assert_eq "true" "$(printf '%s' "$sync_json" | jq '.on | has("workflow_call")')" "sync-to-registry.yml has workflow_call"

printf '\n=== 4. Unit Tests: parse_issue_ops.sh ===\n'
PARSE_SCRIPT="${SCRIPTS_DIR}/parse_issue_ops.sh"
meta1="${TMP_ROOT}/meta-form-pack"
ghout1="${TMP_ROOT}/ghout1.txt"
issue_pack_body="$(cat <<'EOF'
### Action

package

### Images

```text
alpine:latest
nginx:alpine=>my-nginx:alpine
```

### Platform

linux/amd64, linux/arm64

### Compression

zstd

### Export Mode

skopeo-oci-archive

### Merge Images

true

### Target Registry

_No response_
EOF
)"
out1="$(ISSUE_BODY="$issue_pack_body" COMMENT_BODY="" META_DIR="$meta1" GITHUB_OUTPUT="$ghout1" "$PARSE_SCRIPT")"
assert_contains "$out1" "SOURCE=issue_form" "issue form pack source"
assert_contains "$out1" "ACTION=package" "issue form pack action"
assert_contains "$out1" "DOCKER_IMAGES=alpine:latest,nginx:alpine=>my-nginx:alpine" "issue form pack images"
assert_contains "$out1" "PLATFORM=linux/amd64,linux/arm64" "issue form pack platforms"
assert_contains "$out1" "COMPRESSION=zstd" "issue form pack compression"
assert_contains "$out1" "EXPORT_MODE=skopeo-oci-archive" "issue form pack export_mode"
assert_contains "$out1" "EXPORT_ENGINE=skopeo" "issue form pack export_engine"
assert_contains "$out1" "ARCHIVE_FORMAT=oci-archive" "issue form pack archive_format"
assert_contains "$out1" "MERGE_IMAGES=true" "issue form pack merge_images"
assert_contains "$out1" "TARGET_REGISTRY=ghcr.io" "issue form pack default registry"
assert_eq "package" "$(jq -r '.action' "${meta1}/issue-ops.json")" "issue-ops.json action matches"
assert_contains "$(cat "$ghout1")" "EXPORT_ENGINE=skopeo" "GITHUB_OUTPUT populated"

# Issue form sync mode
issue_sync_body="$(cat <<'EOF'
### Action

sync

### Images

redis:7-alpine

### Platform

all

### Target Registry

custom
EOF
)"
out2="$(ISSUE_BODY="$issue_sync_body" COMMENT_BODY="" "$PARSE_SCRIPT")"
assert_contains "$out2" "ACTION=sync" "issue form sync action"
assert_contains "$out2" "PLATFORM=all" "issue form sync platform=all"
assert_contains "$out2" "TARGET_REGISTRY=custom" "issue form sync target_registry=custom"

# Slash command: /dtb pack
out3="$(ISSUE_BODY="" COMMENT_BODY="/dtb pack alpine:latest nginx:1.27 --platform linux/arm64 --compression zstd --export-mode skopeo-docker-archive --merge" "$PARSE_SCRIPT")"
assert_contains "$out3" "SOURCE=slash_command" "slash pack source"
assert_contains "$out3" "ACTION=package" "slash pack action"
assert_contains "$out3" "DOCKER_IMAGES=alpine:latest,nginx:1.27" "slash pack images"
assert_contains "$out3" "PLATFORM=linux/arm64" "slash pack platform"
assert_contains "$out3" "COMPRESSION=zstd" "slash pack compression"
assert_contains "$out3" "EXPORT_MODE=skopeo-docker-archive" "slash pack export_mode"
assert_contains "$out3" "MERGE_IMAGES=true" "slash pack merge"

# Slash command: /dtb sync
out4="$(ISSUE_BODY="" COMMENT_BODY="/dtb sync ghcr.io/org/app:v1 --platform all --registry ghcr.io --namespace myorg" "$PARSE_SCRIPT")"
assert_contains "$out4" "ACTION=sync" "slash sync action"
assert_contains "$out4" "PLATFORM=all" "slash sync platform=all"
assert_contains "$out4" "TARGET_REGISTRY=ghcr.io" "slash sync registry"
assert_contains "$out4" "TARGET_NAMESPACE=myorg" "slash sync namespace"

# Injection and invalid input rejection tests
assert_fails "reject semicolon injection in slash cmd" env ISSUE_BODY="" COMMENT_BODY="/dtb pack alpine:latest; id" "$PARSE_SCRIPT"
assert_fails "reject subshell injection in slash cmd" env ISSUE_BODY="" COMMENT_BODY='/dtb pack $(whoami)' "$PARSE_SCRIPT"
assert_fails "reject backtick injection in slash cmd" env ISSUE_BODY="" COMMENT_BODY='/dtb pack `id`' "$PARSE_SCRIPT"
assert_fails "reject pipe injection in issue form" env ISSUE_BODY=$'### Action\npackage\n### Images\nalpine:latest | cat /etc/passwd' COMMENT_BODY="" "$PARSE_SCRIPT"
assert_fails "reject path traversal file: token" env ISSUE_BODY=$'### Action\npackage\n### Images\nfile:../secret.txt' COMMENT_BODY="" "$PARSE_SCRIPT"
assert_fails "reject http:// url token" env ISSUE_BODY=$'### Action\npackage\n### Images\nurl:http://example.com/list.txt' COMMENT_BODY="" "$PARSE_SCRIPT"
assert_fails "reject private IP SSRF url token" env ISSUE_BODY=$'### Action\npackage\n### Images\nurl:https://127.0.0.1/list.txt' COMMENT_BODY="" "$PARSE_SCRIPT"
assert_fails "reject invalid compression" env ISSUE_BODY="" COMMENT_BODY="/dtb pack alpine:latest --compression lz4" "$PARSE_SCRIPT"
assert_fails "reject invalid export-mode" env ISSUE_BODY="" COMMENT_BODY="/dtb pack alpine:latest --export-mode podman" "$PARSE_SCRIPT"
assert_fails "reject platform=all in package mode" env ISSUE_BODY="" COMMENT_BODY="/dtb pack alpine:latest --platform all" "$PARSE_SCRIPT"
assert_fails "reject invalid registry" env ISSUE_BODY="" COMMENT_BODY="/dtb sync alpine:latest --registry evil.example" "$PARSE_SCRIPT"
assert_fails "reject non-/dtb comment" env ISSUE_BODY="" COMMENT_BODY="looks good to me" "$PARSE_SCRIPT"
assert_fails "reject empty bodies" env ISSUE_BODY="" COMMENT_BODY="" "$PARSE_SCRIPT"

printf '\n=== 5. Unit Tests: precheck_manifest.sh ===\n'
PRECHECK_SCRIPT="${SCRIPTS_DIR}/precheck_manifest.sh"

# Default repo scan (watchlist.yml + examples/*)
meta_pc_ok="${TMP_ROOT}/meta-pc-ok"
step_sum="${TMP_ROOT}/step-summary.md"
WORKSPACE_ROOT="$REPO_ROOT" META_DIR="$meta_pc_ok" LIVE_INSPECT=false GITHUB_STEP_SUMMARY="$step_sum" "$PRECHECK_SCRIPT"
assert_contains "$(cat "${meta_pc_ok}/precheck-summary.md")" "Errors Found**: \`0\`" "default repo precheck has 0 errors"
assert_contains "$(cat "$step_sum")" "DockerTarBuilder Manifest Precheck Report" "GITHUB_STEP_SUMMARY appended"

# Custom valid manifest directory
ws_valid="${TMP_ROOT}/ws-valid"
mkdir -p "${ws_valid}/manifests"
cat > "${ws_valid}/watchlist.yml" <<'EOF'
defaults:
  platform: all
images:
  - source: alpine:latest
    enabled: true
  - source: nginx:alpine
    platform: linux/amd64
    target_name: my-nginx:alpine
EOF
cat > "${ws_valid}/manifests/list.txt" <<'EOF'
# comment line
alpine:latest
nginx:alpine=>custom-nginx:alpine
url:https://example.com/images.txt
EOF
cat > "${ws_valid}/manifests/compose.yml" <<'EOF'
services:
  web:
    image: nginx:1.27-alpine
EOF
meta_pc_v="${TMP_ROOT}/meta-pc-v"
WORKSPACE_ROOT="$ws_valid" META_DIR="$meta_pc_v" LIVE_INSPECT=false "$PRECHECK_SCRIPT"
assert_contains "$(cat "${meta_pc_v}/precheck-summary.md")" "Errors Found**: \`0\`" "custom valid manifests pass"

# Invalid YAML syntax
bad_yaml="${TMP_ROOT}/bad.yml"
printf 'services:\n  web: [unclosed\n' > "$bad_yaml"
assert_fails "reject invalid YAML syntax" env PRECHECK_FILES="$bad_yaml" META_DIR="${TMP_ROOT}/meta-bad-yaml" LIVE_INSPECT=false "$PRECHECK_SCRIPT"

# Invalid watchlist image & platform
bad_wl="${TMP_ROOT}/watchlist.yml"
cat > "$bad_wl" <<'EOF'
defaults:
  platform: badplatform
images:
  - source: "alpine;rm -rf /"
EOF
assert_fails "reject invalid watchlist platform/image" env PRECHECK_FILES="$bad_wl" META_DIR="${TMP_ROOT}/meta-bad-wl" LIVE_INSPECT=false "$PRECHECK_SCRIPT"

# Invalid txt URL (http & private IP)
bad_txt="${TMP_ROOT}/bad.txt"
printf 'url:http://example.com/list.txt\nurl:https://10.0.0.1/list.txt\n' > "$bad_txt"
assert_fails "reject disallowed URLs in txt manifest" env PRECHECK_FILES="$bad_txt" META_DIR="${TMP_ROOT}/meta-bad-txt" LIVE_INSPECT=false "$PRECHECK_SCRIPT"

# Unresolved placeholder in compose YAML
bad_compose="${TMP_ROOT}/bad-compose.yml"
printf 'services:\n  app:\n    image: "myorg/app:${TAG}"\n' > "$bad_compose"
assert_fails "reject unresolved variable placeholder in compose" env PRECHECK_FILES="$bad_compose" META_DIR="${TMP_ROOT}/meta-bad-comp" LIVE_INSPECT=false "$PRECHECK_SCRIPT"

# Missing file
assert_fails "reject missing manifest file" env PRECHECK_FILES="${TMP_ROOT}/nonexistent.yml" META_DIR="${TMP_ROOT}/meta-missing" LIVE_INSPECT=false "$PRECHECK_SCRIPT"

printf '\n=== Summary ===\n'
printf 'Passed: %d | Failed: %d\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
