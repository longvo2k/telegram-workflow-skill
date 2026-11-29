#!/usr/bin/env bash
# Shared helpers for the telegram-workflow scripts.
#
# Telegram is per person, not per project, so settings live in one place:
#   ~/.config/telegram-workflow/config.json   bot username, linked chat, update offset (no secrets)
#   macOS Keychain, service "telegram-workflow", account "bot-token"   the bot token
# TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID in the environment override both.

set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/telegram-workflow"
CFG="$CFG_DIR/config.json"
KEYCHAIN_SERVICE="telegram-workflow"
KEYCHAIN_ACCOUNT="bot-token"
API="https://api.telegram.org"

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not installed. $2"; }

need jq "Install it with: brew install jq"
need curl ""

cfg_get() { [[ -f "$CFG" ]] && jq -r "$1 // empty" "$CFG" || true; }

# cfg_set JQ_FILTER [jq args...]  e.g. cfg_set '.chat_id = $v' --arg v 123
cfg_set() {
  local filter="$1"; shift
  mkdir -p "$CFG_DIR"
  local cur='{}' tmp
  [[ -f "$CFG" ]] && cur="$(cat "$CFG")"
  tmp="$(mktemp "$CFG_DIR/.config.XXXXXX")"
  jq "$@" "$filter" <<<"$cur" >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$CFG"
}

token() {
  if [[ -n "${TELEGRAM_BOT_TOKEN:-}" ]]; then echo "$TELEGRAM_BOT_TOKEN"; return; fi
  security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$KEYCHAIN_ACCOUNT" -w 2>/dev/null \
    || die "no bot token. The user must run this in their own terminal: telegram.sh set-token"
}

chat_id() {
  local c="${TELEGRAM_CHAT_ID:-$(cfg_get .chat_id)}"
  [[ -n "$c" ]] || die "no chat linked yet. Run: telegram.sh link"
  echo "$c"
}

# The token is part of every Bot API URL. Pass URLs to curl through --config on
# a file descriptor so the token never shows up in `ps` or in shell history.
curl_url() { printf 'url = "%s"\n' "$1"; }

# api METHOD [JSON_BODY]   Calls the Bot API, prints .result.
# Exits 1 with Telegram's description on an error. Waits and retries on 429
# (a 429 means the request was refused, so retrying can't send twice).
api() {
  local method="$1" body="${2:-}" tok out tries=0
  [[ -n "$body" ]] || body='{}'
  tok="$(token)" || exit 1
  while :; do
    out="$(curl -sS -X POST -H "Content-Type: application/json" --data-binary @- \
      --config <(curl_url "$API/bot$tok/$method") <<<"$body")" \
      || die "could not reach api.telegram.org ($method). If this was a send, it may or may not have gone through: ask the user to check Telegram before sending again."
    if [[ "$(jq -r '.ok' <<<"$out" 2>/dev/null)" == "true" ]]; then
      jq -c '.result' <<<"$out"; return
    fi
    local code; code="$(jq -r '.error_code // empty' <<<"$out" 2>/dev/null || true)"
    if [[ "$code" == 429 && $tries -lt 3 ]]; then
      sleep "$(jq -r '.parameters.retry_after // 3' <<<"$out")"
      tries=$((tries + 1)); continue
    fi
    local msg; msg="$(jq -r '.description // empty' <<<"$out" 2>/dev/null || true)"
    [[ -n "$msg" ]] || msg="unexpected response"
    [[ "$code" == 401 ]] && msg="$msg (bot token is wrong or was revoked: run telegram.sh set-token)"
    [[ "$code" == 409 ]] && msg="$msg (this bot has a webhook or another program is polling it)"
    die "$method -> ${code:-?} $msg"
  done
}

# upload METHOD FIELD FILE [CAPTION] [REPLY_TO]   multipart upload (sendDocument, sendPhoto)
upload() {
  local method="$1" field="$2" file="$3" caption="${4:-}" reply="${5:-}" tok out esc
  local cid; cid="$(chat_id)" || exit 1
  tok="$(token)" || exit 1
  # curl -F treats " and \ in a quoted filename specially; escape them.
  esc="${file//\\/\\\\}"; esc="${esc//\"/\\\"}"
  local args=(-sS -X POST --form-string "chat_id=$cid" -F "$field=@\"$esc\"")
  [[ -n "$caption" ]] && args+=(--form-string "caption=$caption")
  [[ -n "$reply" ]] && args+=(--form-string "reply_parameters={\"message_id\":$reply}")
  out="$(curl "${args[@]}" --config <(curl_url "$API/bot$tok/$method"))" \
    || die "upload failed to reach Telegram. It may or may not have gone through: ask the user to check."
  [[ "$(jq -r .ok <<<"$out" 2>/dev/null)" == "true" ]] \
    || die "$method -> $(jq -r '"\(.error_code // "?") \(.description // "unexpected response")"' <<<"$out" 2>/dev/null)"
  jq -c .result <<<"$out"
}

# Print one message (a Bot API Message object, on stdin) as readable text.
render_messages() {
  jq -r '
    def who: ([.from.first_name, .from.last_name] | map(select(. != null)) | join(" "))
             + (if .from.username then " (@\(.from.username))" else "" end);
    def files: [
      (if .photo then "[photo] file_id=\(.photo | last | .file_id)" else empty end),
      (if .document then "[document: \(.document.file_name // "file")] file_id=\(.document.file_id)" else empty end),
      (if .voice then "[voice \(.voice.duration)s] file_id=\(.voice.file_id)" else empty end),
      (if .video then "[video] file_id=\(.video.file_id)" else empty end),
      (if .audio then "[audio] file_id=\(.audio.file_id)" else empty end),
      (if .sticker then "[sticker \(.sticker.emoji // "")]" else empty end),
      (if .location then "[location \(.location.latitude),\(.location.longitude)]" else empty end)
    ] | join("\n");
    "\(.date | strflocaltime("%Y-%m-%d %H:%M"))  \(who)  #\(.message_id)"
      + (if .reply_to_message then "  reply-to:#\(.reply_to_message.message_id)" else "" end)
      + (if .edit_date then "  (edited)" else "" end)
      + "\n    " + ([(.text // .caption // empty), files] | map(select(. != "")) | join("\n") | gsub("\n"; "\n    "))
  '
}
