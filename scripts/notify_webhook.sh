#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

NOTIFY_WEBHOOK_URL="$(trim_str "${NOTIFY_WEBHOOK_URL-}")"
NOTIFY_PROVIDER="$(to_lower "$(trim_str "${NOTIFY_PROVIDER-auto}")")"
NOTIFY_TITLE="$(trim_str "${NOTIFY_TITLE-DockerTarBuilder Notification}")"
NOTIFY_STATUS="$(to_lower "$(trim_str "${NOTIFY_STATUS-success}")")"
NOTIFY_SUMMARY_FILE="$(trim_str "${NOTIFY_SUMMARY_FILE-}")"
NOTIFY_TEXT="${NOTIFY_TEXT-}"
TELEGRAM_CHAT_ID="$(trim_str "${TELEGRAM_CHAT_ID-}")"
CURL_BIN="${CURL_BIN:-curl}"

if [[ -z "$NOTIFY_WEBHOOK_URL" ]]; then
  printf 'Error: NOTIFY_WEBHOOK_URL is required.\n' >&2
  exit 1
fi

if ! validate_https_url "$NOTIFY_WEBHOOK_URL"; then
  printf 'Error: invalid or unsafe NOTIFY_WEBHOOK_URL (must be public https:// URL).\n' >&2
  exit 1
fi

case "$NOTIFY_STATUS" in
  success|updated|failed) ;;
  *)
    printf 'Error: invalid NOTIFY_STATUS: %s (expected success, updated, or failed).\n' "$NOTIFY_STATUS" >&2
    exit 1
    ;;
esac

detect_provider() {
  local url="$1"
  local host
  host="$(python3 - "$url" <<'PY'
import sys
from urllib.parse import urlparse
parsed = urlparse(sys.argv[1])
print((parsed.hostname or "").lower().rstrip("."))
PY
)"
  case "$host" in
    open.feishu.cn|open.larksuite.com|*.feishu.cn|*.larksuite.com)
      printf 'feishu'
      ;;
    oapi.dingtalk.com)
      printf 'dingtalk'
      ;;
    qyapi.weixin.qq.com)
      printf 'wecom'
      ;;
    api.telegram.org)
      printf 'telegram'
      ;;
    hooks.slack.com)
      printf 'slack'
      ;;
    api.day.app)
      printf 'bark'
      ;;
    *)
      printf 'generic'
      ;;
  esac
}

if [[ "$NOTIFY_PROVIDER" == "auto" ]]; then
  NOTIFY_PROVIDER="$(detect_provider "$NOTIFY_WEBHOOK_URL")"
fi

case "$NOTIFY_PROVIDER" in
  feishu|dingtalk|wecom|telegram|slack|bark|generic) ;;
  *)
    printf 'Error: unsupported NOTIFY_PROVIDER: %s\n' "$NOTIFY_PROVIDER" >&2
    exit 1
    ;;
esac

body_text="$NOTIFY_TEXT"
if [[ -n "$NOTIFY_SUMMARY_FILE" && -f "$NOTIFY_SUMMARY_FILE" ]]; then
  file_content="$(cat "$NOTIFY_SUMMARY_FILE")"
  if [[ -n "$body_text" ]]; then
    body_text="${body_text}"$'\n\n'"${file_content}"
  else
    body_text="$file_content"
  fi
fi

if [[ -z "$body_text" ]]; then
  body_text="Status: ${NOTIFY_STATUS}"
fi

# Safely bound payload text length for webhook providers.
max_chars=3500
if (( ${#body_text} > max_chars )); then
  body_text="${body_text:0:max_chars}"$'\n...(truncated)'
fi

status_badge="[SUCCESS]"
case "$NOTIFY_STATUS" in
  updated) status_badge="[UPDATED]" ;;
  failed) status_badge="[FAILED]" ;;
esac

full_text="${status_badge} ${NOTIFY_TITLE}"$'\n'"${body_text}"

payload=""
case "$NOTIFY_PROVIDER" in
  feishu)
    payload="$(jq -n --arg text "$full_text" '{msg_type: "text", content: {text: $text}}')"
    ;;
  dingtalk)
    payload="$(jq -n --arg title "${status_badge} ${NOTIFY_TITLE}" --arg text "$full_text" '{msgtype: "markdown", markdown: {title: $title, text: $text}}')"
    ;;
  wecom)
    payload="$(jq -n --arg content "$full_text" '{msgtype: "markdown", markdown: {content: $content}}')"
    ;;
  telegram)
    if [[ -z "$TELEGRAM_CHAT_ID" ]]; then
      printf 'Error: TELEGRAM_CHAT_ID is required when provider is telegram.\n' >&2
      exit 1
    fi
    payload="$(jq -n --arg chat_id "$TELEGRAM_CHAT_ID" --arg text "$full_text" '{chat_id: $chat_id, text: $text, disable_web_page_preview: true}')"
    ;;
  slack)
    payload="$(jq -n --arg text "$full_text" '{text: $text}')"
    ;;
  bark)
    payload="$(jq -n --arg title "${status_badge} ${NOTIFY_TITLE}" --arg body "$body_text" '{title: $title, body: $body}')"
    ;;
  generic)
    payload="$(jq -n --arg title "$NOTIFY_TITLE" --arg status "$NOTIFY_STATUS" --arg text "$full_text" '{title: $title, status: $status, text: $text}')"
    ;;
esac

printf 'Sending %s webhook notification (status=%s)...\n' "$NOTIFY_PROVIDER" "$NOTIFY_STATUS"
"$CURL_BIN" -fsSL --proto '=https' --max-time 15 \
  -H 'Content-Type: application/json' \
  -X POST \
  -d "$payload" \
  "$NOTIFY_WEBHOOK_URL" >/dev/null
printf 'Notification sent via %s.\n' "$NOTIFY_PROVIDER"
