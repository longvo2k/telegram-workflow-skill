#!/usr/bin/env bash
# Telegram bot -> your own Telegram account, from the terminal.
#
# Setup
#   telegram.sh set-token                  Store the BotFather token in the Keychain (user runs this; it prompts)
#   telegram.sh link [--timeout SECONDS]   Link your Telegram chat: opens t.me/<bot>?start=<code>, waits for you to press Start
#   telegram.sh whoami                     The bot and the linked chat
#   telegram.sh doctor                     Check tools, token, webhook and the linked chat
#
# Write (messages only ever go to the linked chat)
#   telegram.sh send TEXT|--file F|- [--html] [--silent] [--no-preview] [--reply MSG_ID]
#                                          Plain text by default; long text is split into several messages
#   telegram.sh upload FILE [--caption TEXT] [--photo] [--reply MSG_ID]
#                                          Send a file (as a document; --photo for a compressed image)
#   telegram.sh edit MSG_ID TEXT|--file F [--html]   Edit a message the bot sent
#   telegram.sh delete MSG_ID              Delete a message the bot sent (within 48 hours)
#
# Read (what you sent to the bot)
#   telegram.sh inbox [--peek] [--wait SECONDS] [--json]
#                                          New messages since the last inbox; --peek keeps them unread,
#                                          --wait waits up to SECONDS for a reply when there is none yet
#   telegram.sh download FILE_ID [OUT_PATH]  Save a photo/file from a message (default ~/.cache/telegram-workflow/downloads)
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 1; }
cmd="${1:-}"; [[ -n "$cmd" ]] || usage; shift

# Split text into chunks of at most 4000 UTF-16 units (Telegram's limit is 4096),
# on line breaks where possible. Prints a JSON array.
chunk_text() {
  need python3 ""
  python3 -c '
import sys, json
text, limit = sys.stdin.read(), 4000
size = lambda s: len(s.encode("utf-16-le")) // 2
chunks, cur = [], ""
for line in text.splitlines(keepends=True):
    while size(line) > limit:
        cut = limit
        while size(line[:cut]) > limit:
            cut -= 1
        if cur:
            chunks.append(cur); cur = ""
        chunks.append(line[:cut]); line = line[cut:]
    if size(cur) + size(line) > limit:
        chunks.append(cur); cur = ""
    cur += line
if cur:
    chunks.append(cur)
print(json.dumps([c for c in chunks if c.strip()]))'
}

# read_text ARGS...  -> sets TEXT from a positional TEXT, --file F, or - (stdin)
read_text_arg() {
  case "$1" in
    --file) [[ -f "$2" ]] || die "no such file: $2"; TEXT="$(cat "$2")"; SHIFT=2 ;;
    -) TEXT="$(cat)"; SHIFT=1 ;;
    *) TEXT="$1"; SHIFT=1 ;;
  esac
}

case "$cmd" in
  # ---------------- setup ----------------
  set-token)
    [[ -t 0 ]] || die "set-token asks for the token, so the user has to run it in their own terminal"
    echo "Paste the bot token from @BotFather when asked (input is hidden), then paste it again to confirm."
    security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$KEYCHAIN_ACCOUNT" \
      -l "Telegram bot token (telegram-workflow)" -w
    me="$(api getMe)"
    user="$(jq -r .username <<<"$me")"
    if [[ "$(cfg_get .bot_username)" != "$user" ]]; then
      # A different bot can't message a chat that only started the old one.
      cfg_set '.bot_username = $u | del(.chat_id, .chat_name, .offset, .linked_at)' --arg u "$user"
      echo "Token saved for @$user. Next: telegram.sh link"
    else
      echo "Token saved for @$user (chat link kept)."
    fi
    ;;

  link)
    timeout=180
    while [[ $# -gt 0 ]]; do case "$1" in --timeout) timeout="$2"; shift 2 ;; *) die "unknown option $1" ;; esac; done
    me="$(api getMe)"; user="$(jq -r .username <<<"$me")"
    code="$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
    url="https://t.me/$user?start=$code"
    echo "Open this link in Telegram and press Start: $url"
    open "$url" 2>/dev/null || true
    offset="$(cfg_get .offset)"; deadline=$(( $(date +%s) + timeout )); found=""
    while [[ -z "$found" && $(date +%s) -lt $deadline ]]; do
      wait=$(( deadline - $(date +%s) )); (( wait > 50 )) && wait=50; (( wait < 1 )) && wait=1
      body="$(jq -nc --argjson t "$wait" --arg o "$offset" \
        '{timeout: $t, allowed_updates: ["message"]} + (if $o != "" then {offset: ($o | tonumber)} else {} end)')"
      res="$(api getUpdates "$body")"
      if [[ "$(jq length <<<"$res")" -gt 0 ]]; then
        offset=$(( $(jq '[.[].update_id] | max' <<<"$res") + 1 ))
        found="$(jq -c --arg t "/start $code" \
          '[.[].message | select(. != null and .chat.type == "private" and .text == $t)] | first // empty' <<<"$res")"
      fi
    done
    [[ -n "$offset" ]] && cfg_set '.offset = ($o | tonumber)' --arg o "$offset"
    [[ -n "$found" ]] || die "no Start received within ${timeout}s. Run link again and press Start in Telegram."
    cid="$(jq -r .chat.id <<<"$found")"
    cname="$(jq -r '([.chat.first_name, .chat.last_name] | map(select(. != null)) | join(" "))
                    + (if .chat.username then " (@\(.chat.username))" else "" end)' <<<"$found")"
    cfg_set '.bot_username = $u | .chat_id = $c | .chat_name = $n | .linked_at = $d' \
      --arg u "$user" --arg c "$cid" --arg n "$cname" --arg d "$(date -u +%FT%TZ)"
    api sendMessage "$(jq -nc --arg c "$cid" '{chat_id: $c, text: "Linked to Claude Code (telegram-workflow)."}')" >/dev/null
    echo "Linked @$user to $cname (chat $cid). A confirmation message was sent there."
    ;;

  whoami)
    me="$(api getMe)"
    echo "bot:  @$(jq -r .username <<<"$me")  ($(jq -r .first_name <<<"$me"))"
    if [[ -n "${TELEGRAM_CHAT_ID:-}" ]]; then echo "chat: $TELEGRAM_CHAT_ID (from TELEGRAM_CHAT_ID)"
    elif [[ -n "$(cfg_get .chat_id)" ]]; then echo "chat: $(cfg_get .chat_name)  ($(cfg_get .chat_id), linked $(cfg_get .linked_at))"
    else echo "chat: not linked (run telegram.sh link)"; fi
    ;;

  doctor)
    ok=1
    for t in jq curl python3 security; do
      command -v "$t" >/dev/null && echo "ok    $t" || { echo "FAIL  $t is not installed"; ok=0; }
    done
    if [[ -n "${TELEGRAM_BOT_TOKEN:-}" ]]; then echo "ok    token from TELEGRAM_BOT_TOKEN"
    elif security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$KEYCHAIN_ACCOUNT" >/dev/null 2>&1; then echo "ok    token in Keychain"
    else echo "FAIL  no token: the user runs telegram.sh set-token in their own terminal"; exit 1; fi
    if me="$( (api getMe) 2>&1)"; then echo "ok    bot @$(jq -r .username <<<"$me")"
    else echo "FAIL  $me"; exit 1; fi
    hook="$(api getWebhookInfo | jq -r '.url // empty')"
    [[ -z "$hook" ]] && echo "ok    no webhook (inbox works)" || echo "WARN  bot has a webhook ($hook); inbox and link will not work"
    if [[ -n "${TELEGRAM_CHAT_ID:-$(cfg_get .chat_id)}" ]]; then
      cid="$(chat_id)"
      if chat="$( (api getChat "$(jq -nc --arg c "$cid" '{chat_id: $c}')") 2>&1)"; then
        echo "ok    linked chat $cid ($(jq -r '.first_name // .title // "?"' <<<"$chat"))"
      else echo "FAIL  linked chat: $chat (run telegram.sh link again)"; ok=0; fi
    else echo "FAIL  no chat linked: run telegram.sh link"; ok=0; fi
    [[ $ok == 1 ]] && echo "All good." || exit 1
    ;;

  # ---------------- write ----------------
  send)
    [[ $# -gt 0 ]] || die "usage: send TEXT|--file F|- [--html] [--silent] [--no-preview] [--reply MSG_ID]"
    read_text_arg "$@"; shift "$SHIFT"
    mode=""; silent=false; reply=""; nopreview=false
    while [[ $# -gt 0 ]]; do case "$1" in
      --html) mode=HTML; shift ;;
      --silent) silent=true; shift ;;
      --no-preview) nopreview=true; shift ;;
      --reply) reply="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac; done
    [[ -n "${TEXT//[[:space:]]/}" ]] || die "message is empty"
    chunks="$(printf '%s' "$TEXT" | chunk_text)"
    n="$(jq length <<<"$chunks")"
    [[ "$mode" == HTML && "$n" -gt 1 ]] && die "HTML message is too long for one Telegram message; shorten it or send it as plain text"
    cid="$(chat_id)"
    for i in $(seq 0 $((n - 1))); do
      body="$(jq -nc --arg c "$cid" --argjson chunks "$chunks" --argjson i "$i" --arg m "$mode" \
        --argjson s "$silent" --arg r "$reply" --argjson np "$nopreview" '
        {chat_id: $c, text: $chunks[$i], disable_notification: $s}
        + (if $m != "" then {parse_mode: $m} else {} end)
        + (if $np then {link_preview_options: {is_disabled: true}} else {} end)
        + (if $r != "" and $i == 0 then {reply_parameters: {message_id: ($r | tonumber)}} else {} end)')"
      res="$(api sendMessage "$body")"
      echo "sent #$(jq -r .message_id <<<"$res")$( [[ $n -gt 1 ]] && echo " (part $((i + 1))/$n)")"
    done
    ;;

  upload)
    [[ $# -gt 0 ]] || die "usage: upload FILE [--caption TEXT] [--photo] [--reply MSG_ID]"
    file="$1"; shift; [[ -f "$file" ]] || die "no such file: $file"
    caption=""; method=sendDocument; field=document; reply=""
    while [[ $# -gt 0 ]]; do case "$1" in
      --caption) caption="$2"; shift 2 ;;
      --photo) method=sendPhoto; field=photo; shift ;;
      --reply) reply="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac; done
    size="$(stat -f %z "$file")"
    [[ $size -le 52428800 ]] || die "file is over Telegram's 50 MB bot upload limit"
    res="$(upload "$method" "$field" "$file" "$caption" "$reply")"
    echo "sent #$(jq -r .message_id <<<"$res")"
    ;;

  edit)
    [[ $# -ge 2 ]] || die "usage: edit MSG_ID TEXT|--file F [--html]"
    mid="$1"; shift; read_text_arg "$@"; shift "$SHIFT"
    mode=""; [[ "${1:-}" == --html ]] && mode=HTML
    cid="$(chat_id)"
    body="$(jq -nc --arg c "$cid" --argjson m "$mid" --arg t "$TEXT" --arg p "$mode" \
      '{chat_id: $c, message_id: $m, text: $t} + (if $p != "" then {parse_mode: $p} else {} end)')"
    api editMessageText "$body" >/dev/null
    echo "edited #$mid"
    ;;

  delete)
    [[ $# -eq 1 ]] || die "usage: delete MSG_ID"
    cid="$(chat_id)"
    api deleteMessage "$(jq -nc --arg c "$cid" --argjson m "$1" '{chat_id: $c, message_id: $m}')" >/dev/null
    echo "deleted #$1"
    ;;

  # ---------------- read ----------------
  inbox)
    peek=false; wait=0; json=false
    while [[ $# -gt 0 ]]; do case "$1" in
      --peek) peek=true; shift ;;
      --wait) wait="$2"; shift 2 ;;
      --json) json=true; shift ;;
      *) die "unknown option $1" ;;
    esac; done
    [[ $peek == true && $wait -gt 0 ]] && die "--peek and --wait can't be used together"
    cid="$(chat_id)"; offset="$(cfg_get .offset)"; mine='[]'; others='[]'
    deadline=$(( $(date +%s) + wait ))
    while :; do
      t=$(( deadline - $(date +%s) )); (( t > 50 )) && t=50; (( t < 0 )) && t=0
      body="$(jq -nc --argjson t "$t" --arg o "$offset" \
        '{timeout: $t, allowed_updates: ["message", "edited_message"]} + (if $o != "" then {offset: ($o | tonumber)} else {} end)')"
      res="$(api getUpdates "$body")"
      if [[ "$(jq length <<<"$res")" -gt 0 ]]; then
        offset=$(( $(jq '[.[].update_id] | max' <<<"$res") + 1 ))
        mine="$(jq -c --argjson acc "$mine" --arg c "$cid" '$acc + [.[] | (.message // .edited_message) | select(. != null and (.chat.id | tostring) == $c)]' <<<"$res")"
        others="$(jq -c --argjson acc "$others" --arg c "$cid" '$acc + [.[] | (.message // .edited_message) | select(. != null and (.chat.id | tostring) != $c)]' <<<"$res")"
      fi
      [[ "$(jq length <<<"$mine")" -gt 0 || $(date +%s) -ge $deadline || $peek == true ]] && break
    done
    [[ $peek == false && -n "$offset" ]] && cfg_set '.offset = ($o | tonumber)' --arg o "$offset"
    if [[ $json == true ]]; then jq . <<<"$mine"
    elif [[ "$(jq length <<<"$mine")" -eq 0 ]]; then echo "No new messages."
    else jq -c '.[]' <<<"$mine" | render_messages; fi
    n_others="$(jq length <<<"$others")"
    if [[ "$n_others" -gt 0 ]]; then
      warn "$n_others message(s) to the bot came from other chats and were ignored: $(jq -r '[.[] | .chat.username // .chat.first_name // .chat.title // (.chat.id | tostring)] | unique | join(", ")' <<<"$others")"
    fi
    ;;

  download)
    [[ $# -ge 1 ]] || die "usage: download FILE_ID [OUT_PATH]"
    info="$(api getFile "$(jq -nc --arg f "$1" '{file_id: $f}')")"
    fpath="$(jq -r '.file_path // empty' <<<"$info")"
    [[ -n "$fpath" ]] || die "Telegram gave no download path (bots can only download files up to 20 MB)"
    out="${2:-${XDG_CACHE_HOME:-$HOME/.cache}/telegram-workflow/downloads/$(basename "$fpath")}"
    mkdir -p "$(dirname "$out")"
    tok="$(token)"
    curl -sSf -o "$out" --config <(curl_url "$API/file/bot$tok/$fpath") || die "download failed"
    echo "$out"
    ;;

  -h|--help|help) usage ;;
  *) die "unknown command '$cmd'. Run telegram.sh with no arguments for the list." ;;
esac
