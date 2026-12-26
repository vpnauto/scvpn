#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SETUP BOT's periodic jobs: the server report sent to the
#              Telegram admin chat ("Notification from BOT") and the backup
#              timer ("Backup VPS from BOT"), as set in bot.conf
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: bot-notify install      write bot.conf when missing (from today's
#                                backup timer), the timers, and apply them
#        bot-notify apply        the same: make both timers match bot.conf
#                                (installer, menu-update; safe to run again)
#        bot-notify show         print the settings (KEY=VALUE, one a line)
#        bot-notify set KEY VAL  change one setting, then apply it:
#                                NOTIF|BACKUP on|off, NOTIF_TIME|BACKUP_TIME Nm|Nh
#        bot-notify send         send the server report now, if NOTIF=on and
#                                the bot is set (vpnauto-bot-notif.service)
#
# bot.conf (never sourced, every line checked):
#   NOTIF=on|off  NOTIF_TIME=10m  BACKUP=on|off  BACKUP_TIME=1h
# Times are Nm (minutes) or Nh (hours), 5m to 168h.
# Without bot.conf (a server set up before SETUP BOT had these options) the
# backup keeps what it did: on, every hour, when backup.timer is enabled.
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh

UNIT_DIR="/etc/systemd/system"
BOT_CONF="${AS_ETC}/bot.conf"
NOTIF_UNIT="vpnauto-bot-notif"

usage() {
  echo "Usage: bot-notify install|apply|show|send"
  echo "       bot-notify set NOTIF|BACKUP on|off"
  echo "       bot-notify set NOTIF_TIME|BACKUP_TIME <Nm|Nh>   (5m to 168h)"
}

# bn_time VALUE: VALUE as stored ("10m", "2h") when it is Nm or Nh between
# 5 minutes and 168 hours; false for anything else. Upper case is accepted
# ("h - H (Hours)" on the input screen).
bn_time() {
  local v="${1,,}" n u m
  [[ "$v" =~ ^([0-9]{1,5})([mh])$ ]] || return 1
  n=$(( 10#${BASH_REMATCH[1]} )); u="${BASH_REMATCH[2]}"
  m=$n; [[ "$u" == h ]] && m=$(( n * 60 ))
  (( m >= 5 && m <= 10080 )) || return 1
  echo "${n}${u}"
}

# systemd's time span for a stored time: "10m" -> "10min", "2h" -> "2h".
bn_span() { case "$1" in *m) echo "${1%m}min" ;; *) echo "$1" ;; esac; }

# The interval of an existing backup.timer, as a stored time: ours
# (OnUnitActiveSec=) or the installer's (OnCalendar=hourly) -> "1h".
bn_backup_was() {
  local f="${UNIT_DIR}/backup.timer" s
  s=$(sed -n 's/^OnUnitActiveSec=\([0-9]\{1,5\}\)\(min\|h\)$/\1\2/p' "$f" 2>/dev/null | head -n 1)
  s="${s/%min/m}"
  bn_time "$s" 2>/dev/null || echo 1h
}

# Settings into NOTIF, NOTIF_TIME, BACKUP, BACKUP_TIME.
bn_load() {
  local k v t
  NOTIF=off; NOTIF_TIME=10m; BACKUP=off; BACKUP_TIME=10m
  if [[ -f "$BOT_CONF" ]]; then
    while IFS='=' read -r k v; do
      v="${v//[[:space:]]/}"
      case "$k" in
        NOTIF)       [[ "$v" == on || "$v" == off ]] && NOTIF="$v" ;;
        BACKUP)      [[ "$v" == on || "$v" == off ]] && BACKUP="$v" ;;
        NOTIF_TIME)  t=$(bn_time "$v") && NOTIF_TIME="$t" ;;
        BACKUP_TIME) t=$(bn_time "$v") && BACKUP_TIME="$t" ;;
      esac
    done <"$BOT_CONF"
  elif [[ -f "${UNIT_DIR}/backup.timer" ]]; then
    # Before bot.conf: backup.timer ran "backup" every hour, and backup
    # sent the archive to Telegram whenever the bot was set.
    BACKUP_TIME=$(bn_backup_was)
    systemctl is-enabled --quiet backup.timer 2>/dev/null && BACKUP=on
  fi
  return 0
}

bn_save() {
  local tmp
  mkdir -p "$AS_ETC" || return 1
  tmp=$(mktemp "${BOT_CONF}.XXXXXX") || return 1
  {
    echo "# SETUP BOT (main menu 5, FEATURES 7). Written by set-telegram / bot-notify."
    echo "NOTIF=${NOTIF}"
    echo "NOTIF_TIME=${NOTIF_TIME}"
    echo "BACKUP=${BACKUP}"
    echo "BACKUP_TIME=${BACKUP_TIME}"
  } >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BOT_CONF" && return 0
  rm -f "$tmp"; return 1
}

# Writes FILE from stdin only when it differs; true when it changed.
put() {
  local f="$1" new
  new=$(cat)
  [[ -f "$f" && "$(cat "$f")" == "$new" ]] && return 1
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$new" >"$f"
  return 0
}

# bn_timer UNIT on|off CHANGED: enabled and running (restarted when its file
# changed, so a new interval counts from now), or stopped and disabled.
bn_timer() {
  if [[ "$2" == on ]]; then
    systemctl enable --quiet "$1" 2>/dev/null || return 1
    if (( $3 )) || ! systemctl is-active --quiet "$1" 2>/dev/null; then
      systemctl restart "$1" 2>/dev/null || return 1
    fi
  else
    systemctl disable --now --quiet "$1" 2>/dev/null
    ! systemctl is-active --quiet "$1" 2>/dev/null
  fi
}

bn_apply() {
  local nchg=0 bchg=0 rc=0 span
  bn_load
  [[ -f "$BOT_CONF" ]] || bn_save || { err "Could not write ${BOT_CONF}."; rc=1; }

  # The OnActiveSec line makes a timer (re)started long after boot fire
  # again (see install.sh); the report waits one interval after a boot.
  span=$(bn_span "$NOTIF_TIME")
  put "${UNIT_DIR}/${NOTIF_UNIT}.service" <<EOF && nchg=1
[Unit]
Description=Server report to the Telegram admin chat (SETUP BOT -> Notification from BOT)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/bot-notify send
Nice=10
TimeoutStartSec=120
# Warnings and errors only in the journal (as fixlog does for the minute jobs).
SyslogLevel=warning
LogLevelMax=notice
EOF
  put "${UNIT_DIR}/${NOTIF_UNIT}.timer" <<EOF && nchg=1
[Unit]
Description=Send the server report to Telegram every ${NOTIF_TIME} (SETUP BOT)

[Timer]
OnActiveSec=${span}
OnBootSec=${span}
OnUnitActiveSec=${span}
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

  # backup.service comes from the installer; written here only if missing.
  if [[ ! -f "${UNIT_DIR}/backup.service" ]]; then
    put "${UNIT_DIR}/backup.service" <<'EOF' && bchg=1
[Unit]
Description=Account/database backup

[Service]
Type=oneshot
ExecStart=/usr/sbin/backup
EOF
  fi
  span=$(bn_span "$BACKUP_TIME")
  put "${UNIT_DIR}/backup.timer" <<EOF && bchg=1
[Unit]
Description=Run backup every ${BACKUP_TIME} (SETUP BOT -> Backup VPS from BOT)

[Timer]
OnActiveSec=${span}
OnBootSec=${span}
OnUnitActiveSec=${span}
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

  if (( nchg || bchg )); then systemctl daemon-reload 2>/dev/null || rc=1; fi
  bn_timer "${NOTIF_UNIT}.timer" "$NOTIF" "$nchg" || { err "${NOTIF_UNIT}.timer could not be turned ${NOTIF}."; rc=1; }
  bn_timer backup.timer "$BACKUP" "$bchg" || { err "backup.timer could not be turned ${BACKUP}."; rc=1; }
  return "$rc"
}

bn_show() {
  bn_load
  printf 'NOTIF=%s\nNOTIF_TIME=%s\nBACKUP=%s\nBACKUP_TIME=%s\n' "$NOTIF" "$NOTIF_TIME" "$BACKUP" "$BACKUP_TIME"
}

bn_set() {
  local k="$1" v="$2" was
  bn_load
  case "$k" in
    NOTIF|BACKUP)
      v="${v,,}"
      [[ "$v" == on || "$v" == off ]] || { err "${k} must be on or off."; return 2; } ;;
    NOTIF_TIME|BACKUP_TIME)
      v=$(bn_time "$v") || { err "Time must be Nm or Nh, 5m to 168h (example: 10m, 1h)."; return 2; } ;;
    *) usage >&2; return 2 ;;
  esac
  was="${!k}"
  printf -v "$k" '%s' "$v"
  bn_save || { err "Could not write ${BOT_CONF}."; return 1; }
  bn_apply || return 1
  # Turned on: the first report goes out now, not one interval later.
  if [[ "$k" == NOTIF && "$v" == on && "$was" != on ]] && tg_is_configured; then
    systemctl start --no-block "${NOTIF_UNIT}.service" 2>/dev/null
  fi
  return 0
}

# ---- The report ----
# Network cards only (as the main menu counts them).
NET_SKIP='^(lo|tun|tap|vnt|veth|docker|br-|wg)'

human() {
  awk -v b="${1:-0}" 'BEGIN { if (b >= 1099511627776) printf "%.2f TB", b / 1099511627776
                              else if (b >= 1073741824) printf "%.2f GB", b / 1073741824
                              else if (b >= 1048576) printf "%.2f MB", b / 1048576
                              else if (b >= 1024) printf "%.2f KB", b / 1024
                              else printf "%d B", b }'
}

# "RX TX" in bytes for today, from vnStat 2 (vnStat 1 named the list
# "days"); nothing without vnStat or jq.
today_traffic() {
  local t
  command -v vnstat >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
  t=$(vnstat --json d 2>/dev/null | jq -r --arg skip "$NET_SKIP" \
        --argjson y "$(date +%-Y)" --argjson m "$(date +%-m)" --argjson d "$(date +%-d)" '
    [.interfaces[]? | select(.name | test($skip) | not)
     | (.traffic.day // .traffic.days // [])[]
     | select(.date.year == $y and .date.month == $m and .date.day == $d)]
    | "\(map(.rx // 0) | add // 0) \(map(.tx // 0) | add // 0)"' 2>/dev/null)
  [[ "$t" =~ ^[0-9]+\ [0-9]+$ ]] || return 1
  echo "$t"
}

bn_send() {
  local brand host ip dom up l1 l2 l3 ram rx tx p n now msg
  local ssh=0 vmess=0 vless=0 trojan=0
  bn_load
  [[ "$NOTIF" == on ]] || return 0
  # Not an error: nothing to send to until SETUP BOT has a token and chat.
  tg_is_configured || return 0

  brand=$(get_brand)
  host=$(hostname 2>/dev/null); [[ -n "$host" ]] || host="-"
  ip=$(get_ip 2>/dev/null); [[ -n "$ip" ]] || ip="-"
  dom=$(get_domain)
  up=$(uptime -p 2>/dev/null | sed 's/^up //'); [[ -n "$up" ]] || up="-"
  read -r l1 l2 l3 _ </proc/loadavg 2>/dev/null || { l1="-"; l2=""; l3=""; }
  ram=$(free -m 2>/dev/null | awk '/^Mem:/ {printf "%d MB / %d MB", $2 - $7, $2}')
  [[ -n "$ram" ]] || ram="-"
  if [[ -s "$AS_DB" ]] && . "${AS_LIBDIR}/db.sh" 2>/dev/null; then
    while IFS='|' read -r p n; do
      [[ "$n" =~ ^[0-9]+$ ]] || continue
      case "$p" in
        ssh) ssh=$n ;; vmess) vmess=$n ;; vless) vless=$n ;; trojan) trojan=$n ;;
      esac
    done < <(db_query "SELECT protocol, COUNT(*) FROM accounts WHERE status='active' GROUP BY protocol;" 2>/dev/null)
  fi
  now=$(date '+%d %b %Y %H:%M %Z')

  msg="<b>$(html_escape "$brand")</b> - Server Report"$'\n'"<pre>"
  msg+="Server : $(html_escape "$host")"$'\n'
  msg+="IP     : $(html_escape "$ip")"$'\n'
  msg+="Domain : $(html_escape "$dom")"$'\n'
  msg+="Uptime : $(html_escape "$up")"$'\n'
  msg+="Load   : ${l1} ${l2} ${l3}"$'\n'
  msg+="RAM    : ${ram}"$'\n'
  if read -r rx tx < <(today_traffic); then
    msg+="Today  : RX $(human "$rx") / TX $(human "$tx")"$'\n'
  fi
  msg+="SSH    : $(printf '%-6s' "$ssh")VMESS  : ${vmess}"$'\n'
  msg+="VLESS  : $(printf '%-6s' "$vless")TROJAN : ${trojan}"$'\n'
  msg+="Time   : ${now}</pre>"

  tg_send "$msg" || { err "Telegram send failed (check SETUP BOT and this server's internet access)."; return 1; }
}

require_root
case "${1:-}" in
  install|apply) bn_apply ;;
  show) bn_show ;;
  set)  [[ $# -eq 3 ]] || { usage >&2; exit 2; }; bn_set "$2" "$3" ;;
  send) bn_send ;;
  *) usage; exit 1 ;;
esac
