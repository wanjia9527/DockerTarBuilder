#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "$MOCK_BIN"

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
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (unexpectedly found '$needle')"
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

printf '=== 1. Governance Tests: run_watchlist.sh (tag_pattern, max_tags, export_release) ===\n'
wl_log="${TMP_ROOT}/wl-skopeo.log"
wl_file="${TMP_ROOT}/watchlist-gov.yml"
cat > "$wl_file" <<'YAML'
defaults:
  platform: all
  preserve_path: false
  export_release: false
images:
  - source: nginx:ignored
    tag_pattern: '^1\.2[0-9]+\.[0-9]+-alpine$'
    max_tags: 2
    target_name: custom-nginx:ignored
    export_release: true
    enabled: true
  - source: busybox:1.36
    enabled: true
  - source: redis:7-alpine
    enabled: false
YAML

cat > "${MOCK_BIN}/skopeo-gov" <<EOF
#!/usr/bin/env bash
set -euo pipefail
args="\$*"
if [[ "\$1" == "login" ]]; then
  cat >/dev/null
  exit 0
elif [[ "\$1" == "list-tags" ]]; then
  printf '{"Repository":"docker.io/library/nginx","Tags":["1.24.0-alpine","1.26.2-alpine","1.27.0-alpine","1.27.1-alpine","latest","1.27.1-bookworm"]}\n'
elif [[ "\$args" == *"copy"* ]]; then
  printf 'COPY %s\n' "\$args" >> "${wl_log}"
  exit 0
elif [[ "\$args" == *"inspect --raw"* ]]; then
  if [[ "\$args" == *"docker://nginx:1.27.0-alpine"* || "\$args" == *"custom-nginx:1.27.0-alpine"* ]]; then
    printf '{"manifest":"same-1270"}'
  elif [[ "\$args" == *"docker://nginx:1.27.1-alpine"* ]]; then
    printf '{"manifest":"new-1271"}'
  elif [[ "\$args" == *"custom-nginx:1.27.1-alpine"* ]]; then
    printf '{"manifest":"old-1271"}'
  elif [[ "\$args" == *"docker://busybox:1.36"* ]]; then
    printf '{"manifest":"busybox-new"}'
  else
    exit 1
  fi
fi
EOF
chmod +x "${MOCK_BIN}/skopeo-gov"

: > "$wl_log"
wl_meta="${TMP_ROOT}/wl-meta"
SKOPEO_BIN="${MOCK_BIN}/skopeo-gov" \
WATCHLIST_FILE="$wl_file" \
TARGET_REGISTRY="ghcr.io" \
TARGET_NAMESPACE="OrgDemo" \
FORCE_SYNC="false" \
DRY_RUN="false" \
META_DIR="$wl_meta" \
  "${SCRIPTS_DIR}/run_watchlist.sh" >/dev/null

wl_calls="$(cat "$wl_log")"
assert_not_contains "$wl_calls" "1.24.0-alpine" "tag_pattern + max_tags=2 skips older 1.24.0-alpine"
assert_not_contains "$wl_calls" "1.26.2-alpine" "tag_pattern + max_tags=2 skips older 1.26.2-alpine"
assert_not_contains "$wl_calls" "1.27.1-bookworm" "tag_pattern filters out non-alpine tag"
assert_not_contains "$wl_calls" "nginx:1.27.0-alpine" "smart-digest skips matching discovered tag 1.27.0-alpine"
assert_contains "$wl_calls" "docker://nginx:1.27.1-alpine docker://ghcr.io/orgdemo/custom-nginx:1.27.1-alpine" "tag_pattern maps target_name prefix preserving discovered tag"
assert_contains "$wl_calls" "docker://busybox:1.36 docker://ghcr.io/orgdemo/busybox:1.36" "regular entry synced alongside discovered tags"

updated_txt="$(cat "${wl_meta}/updated-images.txt")"
assert_contains "$updated_txt" "nginx:1.27.1-alpine=>custom-nginx:1.27.1-alpine" "updated-images.txt includes retag for updated discovered image"
assert_contains "$updated_txt" "busybox:1.36" "updated-images.txt includes updated regular image"
assert_not_contains "$updated_txt" "1.27.0-alpine" "updated-images.txt excludes skipped image"

res_json="$(cat "${wl_meta}/watchlist-result.json")"
assert_eq "3" "$(printf '%s' "$res_json" | jq -r '.total')" "watchlist-result.json total=3"
assert_eq "2" "$(printf '%s' "$res_json" | jq -r '.synced')" "watchlist-result.json synced=2"
assert_eq "1" "$(printf '%s' "$res_json" | jq -r '.skipped')" "watchlist-result.json skipped=1"
assert_eq "0" "$(printf '%s' "$res_json" | jq -r '.failed')" "watchlist-result.json failed=0"
assert_eq "false" "$(printf '%s' "$res_json" | jq -r '.dry_run')" "watchlist-result.json dry_run=false"
assert_eq "1" "$(printf '%s' "$res_json" | jq -r '.release_candidates | length')" "watchlist-result.json release_candidates contains only export_release=true item"
assert_eq "nginx:1.27.1-alpine=>custom-nginx:1.27.1-alpine" "$(printf '%s' "$res_json" | jq -r '.release_candidates[0]')" "watchlist-result.json release_candidates entry matches"
assert_eq "2" "$(printf '%s' "$res_json" | jq -r '.updated_items | length')" "watchlist-result.json updated_items length=2"

# Dry run test
wl_meta_dry="${TMP_ROOT}/wl-meta-dry"
SKOPEO_BIN="${MOCK_BIN}/skopeo-gov" \
WATCHLIST_FILE="$wl_file" \
TARGET_REGISTRY="ghcr.io" \
TARGET_NAMESPACE="OrgDemo" \
FORCE_SYNC="false" \
DRY_RUN="true" \
META_DIR="$wl_meta_dry" \
  "${SCRIPTS_DIR}/run_watchlist.sh" >/dev/null

res_dry="$(cat "${wl_meta_dry}/watchlist-result.json")"
assert_eq "true" "$(printf '%s' "$res_dry" | jq -r '.dry_run')" "watchlist DRY_RUN=true reflected in JSON"
assert_eq "0" "$(printf '%s' "$res_dry" | jq -r '.synced')" "watchlist DRY_RUN=true synced=0"
assert_eq "2" "$(printf '%s' "$res_dry" | jq -r '.would_sync')" "watchlist DRY_RUN=true would_sync=2"
assert_eq "" "$(cat "${wl_meta_dry}/updated-images.txt")" "watchlist DRY_RUN=true writes empty updated-images.txt"

printf '\n=== 2. Governance Tests: notify_webhook.sh (mock curl & SSRF) ===\n'
curl_log="${TMP_ROOT}/curl-payloads.log"
cat > "${MOCK_BIN}/curl-gov" <<EOF
#!/usr/bin/env bash
set -euo pipefail
payload=""
url=""
while (( \$# > 0 )); do
  case "\$1" in
    -d|--data) payload="\$2"; shift 2 ;;
    -H|-X|--proto|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
printf '%s\t%s\n' "\$url" "\$payload" > "${curl_log}"
EOF
chmod +x "${MOCK_BIN}/curl-gov"

summary_sample="${TMP_ROOT}/sample-summary.md"
printf 'Line 1 with "quotes" and \\backslash\nLine 2\n' > "$summary_sample"

# Feishu
CURL_BIN="${MOCK_BIN}/curl-gov" \
NOTIFY_WEBHOOK_URL="https://open.feishu.cn/open-apis/bot/v2/hook/test-token" \
NOTIFY_TITLE="Watchlist Updated" \
NOTIFY_STATUS="updated" \
NOTIFY_SUMMARY_FILE="$summary_sample" \
  "${SCRIPTS_DIR}/notify_webhook.sh" >/dev/null
feishu_payload="$(cut -f2- "$curl_log")"
assert_eq "text" "$(printf '%s' "$feishu_payload" | jq -r '.msg_type')" "notify_webhook detects Feishu provider"
assert_contains "$(printf '%s' "$feishu_payload" | jq -r '.content.text')" "quotes" "notify_webhook Feishu escapes quotes cleanly"

# DingTalk
CURL_BIN="${MOCK_BIN}/curl-gov" \
NOTIFY_WEBHOOK_URL="https://oapi.dingtalk.com/robot/send?access_token=abc" \
NOTIFY_TITLE="Watchlist Failed" \
NOTIFY_STATUS="failed" \
NOTIFY_TEXT="Sync failed on alpine" \
  "${SCRIPTS_DIR}/notify_webhook.sh" >/dev/null
dt_payload="$(cut -f2- "$curl_log")"
assert_eq "markdown" "$(printf '%s' "$dt_payload" | jq -r '.msgtype')" "notify_webhook detects DingTalk provider"
assert_contains "$(printf '%s' "$dt_payload" | jq -r '.markdown.title')" "[FAILED]" "notify_webhook DingTalk includes status badge"

# Slack
CURL_BIN="${MOCK_BIN}/curl-gov" \
NOTIFY_WEBHOOK_URL="https://hooks.slack.com/services/T00/B00/XXX" \
NOTIFY_TITLE="Watchlist OK" \
NOTIFY_STATUS="success" \
NOTIFY_TEXT="All images up-to-date" \
  "${SCRIPTS_DIR}/notify_webhook.sh" >/dev/null
slack_payload="$(cut -f2- "$curl_log")"
assert_contains "$(printf '%s' "$slack_payload" | jq -r '.text')" "All images up-to-date" "notify_webhook detects Slack provider"

# Telegram
CURL_BIN="${MOCK_BIN}/curl-gov" \
NOTIFY_WEBHOOK_URL="https://api.telegram.org/bot123456:ABC/sendMessage" \
TELEGRAM_CHAT_ID="-100123456" \
NOTIFY_TITLE="Watchlist Updated" \
NOTIFY_STATUS="updated" \
NOTIFY_TEXT="Updated nginx" \
  "${SCRIPTS_DIR}/notify_webhook.sh" >/dev/null
tg_payload="$(cut -f2- "$curl_log")"
assert_eq "-100123456" "$(printf '%s' "$tg_payload" | jq -r '.chat_id')" "notify_webhook Telegram includes chat_id"
assert_contains "$(printf '%s' "$tg_payload" | jq -r '.text')" "Updated nginx" "notify_webhook Telegram includes text"

# SSRF rejections
assert_fails "notify_webhook rejects http://" \
  env CURL_BIN="${MOCK_BIN}/curl-gov" NOTIFY_WEBHOOK_URL="http://open.feishu.cn/hook" NOTIFY_TEXT="hi" "${SCRIPTS_DIR}/notify_webhook.sh"
assert_fails "notify_webhook rejects localhost" \
  env CURL_BIN="${MOCK_BIN}/curl-gov" NOTIFY_WEBHOOK_URL="https://localhost/hook" NOTIFY_TEXT="hi" "${SCRIPTS_DIR}/notify_webhook.sh"
assert_fails "notify_webhook rejects 127.0.0.1" \
  env CURL_BIN="${MOCK_BIN}/curl-gov" NOTIFY_WEBHOOK_URL="https://127.0.0.1/hook" NOTIFY_TEXT="hi" "${SCRIPTS_DIR}/notify_webhook.sh"
assert_fails "notify_webhook rejects private 10.0.0.1" \
  env CURL_BIN="${MOCK_BIN}/curl-gov" NOTIFY_WEBHOOK_URL="https://10.0.0.1/hook" NOTIFY_TEXT="hi" "${SCRIPTS_DIR}/notify_webhook.sh"
assert_fails "notify_webhook rejects metadata 169.254.169.254" \
  env CURL_BIN="${MOCK_BIN}/curl-gov" NOTIFY_WEBHOOK_URL="https://169.254.169.254/latest" NOTIFY_TEXT="hi" "${SCRIPTS_DIR}/notify_webhook.sh"

printf '\n=== 3. Governance Tests: cleanup_ghcr.sh (mock gh) ===\n'
ghcr_log="${TMP_ROOT}/ghcr-gh.log"
now_epoch="$(date -u -d '2026-12-30T00:00:00Z' +%s)"
cat > "${MOCK_BIN}/gh-ghcr" <<EOF
#!/usr/bin/env bash
set -euo pipefail
args="\$*"
if [[ "\$args" == *"--method DELETE"* ]]; then
  printf 'DELETE %s\n' "\$args" >> "${ghcr_log}"
  exit 0
elif [[ "\$args" == *"versions"* ]]; then
  cat <<'JSON'
[
  {"id": 1, "name": "sha256:1111111111111111", "updated_at": "2026-12-29T00:00:00Z", "metadata": {"container": {"tags": []}}},
  {"id": 2, "name": "sha256:2222222222222222", "updated_at": "2026-10-01T00:00:00Z", "metadata": {"container": {"tags": ["v1.0"]}}},
  {"id": 3, "name": "sha256:3333333333333333", "updated_at": "2026-12-20T00:00:00Z", "metadata": {"container": {"tags": []}}},
  {"id": 4, "name": "sha256:4444444444444444", "updated_at": "2026-09-01T00:00:00Z", "metadata": {"container": {"tags": []}}},
  {"id": 5, "name": "sha256:5555555555555555", "updated_at": "2026-08-01T00:00:00Z", "metadata": {"container": {"tags": []}}}
]
JSON
else
  cat <<'JSON'
[
  {"name": "demo-app", "package_type": "container"}
]
JSON
fi
EOF
chmod +x "${MOCK_BIN}/gh-ghcr"

: > "$ghcr_log"
ghcr_meta_dry="${TMP_ROOT}/ghcr-meta-dry"
GH_BIN="${MOCK_BIN}/gh-ghcr" \
OWNER="wanjia9527" \
OWNER_TYPE="user" \
PACKAGE_NAMES="all" \
OLDER_THAN_DAYS="30" \
KEEP_LATEST_N="1" \
UNTAGGED_ONLY="true" \
DRY_RUN="true" \
NOW_EPOCH="$now_epoch" \
META_DIR="$ghcr_meta_dry" \
  "${SCRIPTS_DIR}/cleanup_ghcr.sh" >/dev/null
assert_eq "" "$(cat "$ghcr_log")" "cleanup_ghcr DRY_RUN=true issues zero DELETE calls"
assert_contains "$(cat "${ghcr_meta_dry}/ghcr-cleanup-summary.md")" "would-delete" "cleanup_ghcr dry-run summary reports would-delete"

: > "$ghcr_log"
ghcr_meta_real="${TMP_ROOT}/ghcr-meta-real"
GH_BIN="${MOCK_BIN}/gh-ghcr" \
OWNER="wanjia9527" \
OWNER_TYPE="user" \
PACKAGE_NAMES="all" \
OLDER_THAN_DAYS="30" \
KEEP_LATEST_N="1" \
UNTAGGED_ONLY="true" \
DRY_RUN="false" \
NOW_EPOCH="$now_epoch" \
META_DIR="$ghcr_meta_real" \
  "${SCRIPTS_DIR}/cleanup_ghcr.sh" >/dev/null

ghcr_deletes="$(cat "$ghcr_log")"
assert_contains "$ghcr_deletes" "versions/4" "cleanup_ghcr deletes old untagged version 4"
assert_contains "$ghcr_deletes" "versions/5" "cleanup_ghcr deletes old untagged version 5"
assert_not_contains "$ghcr_deletes" "versions/1" "cleanup_ghcr keeps newest version 1"
assert_not_contains "$ghcr_deletes" "versions/2" "cleanup_ghcr keeps tagged version 2 when UNTAGGED_ONLY=true"
assert_not_contains "$ghcr_deletes" "versions/3" "cleanup_ghcr keeps recent untagged version 3"

: > "$ghcr_log"
GH_BIN="${MOCK_BIN}/gh-ghcr" \
OWNER="wanjia9527" \
OWNER_TYPE="user" \
PACKAGE_NAMES="demo-app" \
OLDER_THAN_DAYS="30" \
KEEP_LATEST_N="1" \
UNTAGGED_ONLY="false" \
DRY_RUN="false" \
NOW_EPOCH="$now_epoch" \
META_DIR="${TMP_ROOT}/ghcr-meta-all" \
  "${SCRIPTS_DIR}/cleanup_ghcr.sh" >/dev/null
ghcr_deletes_all="$(cat "$ghcr_log")"
assert_contains "$ghcr_deletes_all" "versions/2" "cleanup_ghcr UNTAGGED_ONLY=false deletes old tagged version 2"

printf '\n=== 4. Governance Tests: generate_catalog.sh ===\n'
rel_json="${TMP_ROOT}/releases.json"
pkg_json="${TMP_ROOT}/packages.json"
cat > "$rel_json" <<'JSON'
[
  {
    "tag_name": "DockerTarBuilder-AMD64",
    "name": "AMD64 Release <script>alert(1)</script>",
    "html_url": "https://github.com/wanjia9527/DockerTarBuilder/releases/tag/DockerTarBuilder-AMD64",
    "published_at": "2026-12-29T00:00:00Z",
    "assets": [
      {
        "name": "alpine_latest-amd64.tar.gz",
        "size": 3145728,
        "updated_at": "2026-12-29T00:00:00Z",
        "browser_download_url": "https://github.com/wanjia9527/DockerTarBuilder/releases/download/DockerTarBuilder-AMD64/alpine_latest-amd64.tar.gz"
      },
      {
        "name": "load-images.sh",
        "size": 2048,
        "updated_at": "2026-12-29T00:00:00Z",
        "browser_download_url": "https://github.com/wanjia9527/DockerTarBuilder/releases/download/DockerTarBuilder-AMD64/load-images.sh"
      }
    ]
  }
]
JSON
cat > "$pkg_json" <<'JSON'
[
  {
    "name": "alpine",
    "visibility": "public",
    "updated_at": "2026-12-29T00:00:00Z",
    "owner": {"login": "wanjia9527"}
  }
]
JSON

cat_out="${TMP_ROOT}/public-catalog"
GH_REPOSITORY="wanjia9527/DockerTarBuilder" \
RELEASES_JSON_FILE="$rel_json" \
PACKAGES_JSON_FILE="$pkg_json" \
WATCHLIST_FILE="$wl_file" \
GH_PROXY_PREFIX="https://mirror.example.com" \
CATALOG_OUT_DIR="$cat_out" \
  "${SCRIPTS_DIR}/generate_catalog.sh" >/dev/null

cat_json="$(cat "${cat_out}/catalog.json")"
cat_html="$(cat "${cat_out}/index.html")"
assert_eq "https://mirror.example.com" "$(printf '%s' "$cat_json" | jq -r '.gh_proxy_prefix')" "catalog.json includes GH_PROXY_PREFIX"
assert_eq "docker pull ghcr.io/wanjia9527/alpine:latest" "$(printf '%s' "$cat_json" | jq -r '.packages[0].pull_command')" "catalog.json includes GHCR pull command"
assert_eq "amd64" "$(printf '%s' "$cat_json" | jq -r '.releases[0].assets[0].arch')" "catalog.json infers asset arch"
assert_eq "bash load-images.sh" "$(printf '%s' "$cat_json" | jq -r '.releases[0].assets[1].load_command')" "catalog.json sets load-images.sh command"
assert_contains "$cat_html" "https://mirror.example.com" "index.html renders GH_PROXY_PREFIX"
assert_not_contains "$cat_html" "<script>alert(1)</script>" "index.html escapes XSS script payload"
assert_contains "$cat_html" "\\u003cscript\\u003ealert(1)\\u003c/script\\u003e" "index.html safely JSON-escapes embedded script tags"

printf '\n=== Governance Test Summary ===\n'
printf 'Passed: %d | Failed: %d\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
