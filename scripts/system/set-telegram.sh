#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SETUP BOT (main menu 5, FEATURES 7), as Potato Tunneling's:
#              the Telegram bot token and admin chat id, the periodic server
#              report and the periodic backup (bot-notify runs both)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh
require_root
pt_locale
pt_menu_start

# The colours these screens print (Potato's codes).
BT_RED=$'\033[31m'
BT_GRN=$'\033[32m'
BT_YEL=$'\033[0;33m'
BT_NC=$'\033[0m'
# Shown under "Example BOT API Telegram" (not a real token).
BT_EXAMPLE="1234567890:AAHu8jzPde0IgxLd6GncfBAepfJBd0Kh8oO"

# The top of every screen here: the brand box and a blank line.
bt_top() { clear; echo ""; pt_brand; echo ""; }
# The prompt of these menus (two spaces after the colon, as on the panel).
bt_choice() {
  pt_ask " Select From Options [1-${1} or x] :  " REPLY_OPT "$1"
  pt_opt_clean "$1"
}
# A value from FILE for the screen: its first line, printable characters
# only; "-" when there is none.
bt_value() {
  local v=""
  [[ -s "$1" ]] && v=$(head -n 1 "$1" 2>/dev/null | head -c 200 | tr -cd '[:graph:]')
  printf '%s' "${v:--}"
}
# A short message in red (errors) or yellow (notes), then a pause.
bt_msg() { echo ""; printf ' %s%s%s\n' "$1" "$2" "$BT_NC"; sleep "${3:-2}"; }

# ---- Settings of the periodic jobs (bot-notify keeps them in bot.conf) ----
bt_load() {
  local k v
  # shellcheck disable=SC2034 # read through ${!key} in bt_job and bt_time
  NOTIF=off NOTIF_TIME=10m BACKUP=off BACKUP_TIME=10m
  command -v bot-notify >/dev/null 2>&1 || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      NOTIF|BACKUP) [[ "$v" == on || "$v" == off ]] && printf -v "$k" '%s' "$v" ;;
      NOTIF_TIME|BACKUP_TIME) [[ "$v" =~ ^[0-9]{1,5}[mh]$ ]] && printf -v "$k" '%s' "$v" ;;
    esac
  done < <(bot-notify show 2>/dev/null)
}
# bt_set KEY VALUE: saved and applied by bot-notify; its error is shown.
bt_set() {
  local out
  if ! command -v bot-notify >/dev/null 2>&1; then
    bt_msg "$BT_RED" "bot-notify is not installed (run menu-update)."; return 1
  fi
  if ! out=$(bot-notify set "$1" "$2" 2>&1); then
    out=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g; s/^\[ERROR\] //' | tail -n 1)
    bt_msg "$BT_RED" "${out:-Could not save the setting.}"; return 1
  fi
  return 0
}

# ---- Main screen ----
bt_draw() {
  bt_top
  echo " Your BOT API :"
  printf '  %s%s%s\n' "$BT_YEL" "$(bt_value "$AS_BOTKEY")" "$BT_NC"
  echo ""
  echo " Your CHATID  :"
  printf '  %s%s%s\n' "$BT_YEL" "$(bt_value "$AS_CHATID")" "$BT_NC"
  echo ""
  pt_line
  echo ""
  pt_bopt 1 "Make BOT API & CHATID"
  pt_bopt 2 "Notification from BOT"
  pt_bopt 3 "Backup VPS from BOT"
  pt_bopt 4 "Change BOT API & CHATID"
  pt_bopt 5 "Back to Menu"
  pt_bopt x "Exit"
  pt_line
  echo ""
}

# ---- 1. Make BOT API & CHATID: only while none is set ----
bt_make() {
  if tg_is_configured; then
    bt_top
    printf ' %sBOT Configuration already exists%s\n' "$BT_RED" "$BT_NC"
    echo ""
    echo " Please use :"
    echo "  Change BOT API & CHATID"
    echo ""
    sleep 3
    return 0
  fi
  bt_change
}

# Writes VALUE to FILE (mode 600) in one step.
bt_write() {
  local tmp
  tmp=$(mktemp "${1}.XXXXXX") || return 1
  if printf '%s' "$2" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1"; then return 0; fi
  rm -f "$tmp"; return 1
}

# ---- 4. Change BOT API & CHATID (and 1 on a server without them) ----
bt_change() {
  local tok chat
  bt_top
  echo " How to get BOT API Telegram?"
  echo " Create BOT from @BotFather"
  echo ""
  echo " How to get CHATID Telegram?"
  echo " Visit BOT @userinfobot"
  echo ""
  echo " Example BOT API Telegram :"
  printf '   %s%s%s\n' "$BT_YEL" "$BT_EXAMPLE" "$BT_NC"
  echo ""
  pt_ask " BOT API : " tok
  tok="${tok//[[:space:]]/}"
  # Enter alone: nothing changes.
  [[ -n "$tok" ]] || return 0
  if [[ ! "$tok" =~ ^[0-9]{1,20}:[A-Za-z0-9_-]{20,100}$ ]]; then
    bt_msg "$BT_RED" "Invalid BOT API: it must look like the example above."; return 1
  fi
  pt_ask " CHATID  : " chat
  chat="${chat//[[:space:]]/}"
  [[ -n "$chat" ]] || return 0
  if [[ ! "$chat" =~ ^-?[0-9]{1,20}$ ]]; then
    bt_msg "$BT_RED" "Invalid CHATID (numbers only, may start with -)."; return 1
  fi
  ( umask 077; bt_write "$AS_BOTKEY" "$tok" && bt_write "$AS_CHATID" "$chat" ) \
    || { bt_msg "$BT_RED" "Could not save the BOT API & CHATID."; return 1; }

  echo ""
  echo " Sending a test message..."
  if tg_send "<b>[$(html_escape "$(get_brand)")]</b> Test message OK from <code>$(html_escape "$(get_domain)")</code>."; then
    bt_msg "$BT_GRN" "BOT API & CHATID saved. Test message sent, check your Telegram."
  else
    echo ""
    printf ' %s%s%s\n' "$BT_RED" "Saved, but the test message failed." "$BT_NC"
    echo " Check the BOT API and CHATID, press Start in your"
    echo " bot, and check this server's internet access."
    pt_enter
  fi
}

# ---- 2. Notification from BOT / 3. Backup VPS from BOT ----
# bt_job NOTIF|BACKUP: Status [ON/OFF], 1 turns it the other way, 2 sets
# how often it runs.
bt_job() {
  local key="$1" tkey="${1}_TIME" label state time
  [[ "$key" == NOTIF ]] && label="Notif" || label="Backup"
  while true; do
    bt_load
    state="${!key}"; time="${!tkey}"
    bt_top
    if [[ "$state" == on ]]; then
      printf '        Status [%sON%s]\n' "$BT_GRN" "$BT_NC"
    else
      printf '        Status [%sOFF%s]\n' "$BT_RED" "$BT_NC"
    fi
    echo ""
    if [[ "$state" == on ]]; then pt_bopt 1 "OFF"; else pt_bopt 1 "ON"; fi
    pt_bopt 2 "Set Time ${label} ${BT_GRN}${time}${BT_NC}"
    pt_bopt 3 "Back to Menu"
    pt_bopt x "Exit"
    pt_line
    echo ""
    bt_choice 3
    case "$REPLY_OPT" in
      1)
        if [[ "$state" == on ]]; then
          bt_set "$key" off
        elif bt_set "$key" on && ! tg_is_configured; then
          if [[ "$key" == NOTIF ]]; then
            bt_msg "$BT_YEL" "ON. Nothing is sent until BOT API & CHATID are set."
          else
            bt_msg "$BT_YEL" "ON. Backups stay on this server until BOT API & CHATID are set."
          fi
        fi ;;
      2) bt_time "$key" "$label" "$time" ;;
      3) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# bt_time KEY LABEL CURRENT: the time screen (Nm or Nh).
bt_time() {
  local v tkey="${1}_TIME"
  bt_top
  printf ' Time %s Active : %s%s%s\n' "$2" "$BT_YEL" "$3" "$BT_NC"
  echo ""
  echo " Time Format :"
  echo ""
  printf '   %s%s%s\n' "$BT_GRN" "h - H (Hours)" "$BT_NC"
  printf '   %s%s%s\n' "$BT_GRN" "m - M (Minutes)" "$BT_NC"
  echo ""
  printf ' Example : %s1h%s for 1 hours\n' "$BT_YEL" "$BT_NC"
  echo ""
  pt_line
  echo ""
  pt_ask "$(printf ' %-16s : ' "Time ${2}")" v
  v="${v//[[:space:]]/}"
  [[ -n "$v" ]] || return 0
  if [[ ! "$v" =~ ^[0-9]{1,5}[mMhH]$ ]]; then
    bt_msg "$BT_RED" "Use the time format above: 5m to 168h (example: 10m, 1h)."; return 1
  fi
  bt_set "$tkey" "$v" || return 1
  bt_load
  bt_msg "$BT_GRN" "Time ${2} set to ${!tkey}."
}

while true; do
  bt_draw
  bt_choice 5
  case "$REPLY_OPT" in
    1) bt_make ;;
    2) bt_job NOTIF ;;
    3) bt_job BACKUP ;;
    4) bt_change ;;
    5) pt_back ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
