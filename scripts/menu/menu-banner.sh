#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Change Banner & Response (FEATURES 18): the SSH banner
#              (/etc/issue.net) and the WebSocket server response
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# 1 opens the banner in nano and applies it when it was changed: OpenSSH
# reads it at every login, Dropbear only at startup (so it is restarted).
# 2 shows the server response. The SSH-WS engine (a pinned binary) always
# answers "HTTP/1.1 101 Switching Protocols" and has no setting for it, so
# the response is shown, not asked for as on Potato.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
require_root

BAN="/etc/issue.net"
BAK="/etc/issue.net.bak"
# Dropbear 2019.78 reads the banner once, at startup, and exits when it is
# larger than this (MAX_BANNER_SIZE, compared as 0x7d0 in the binary): a
# bigger banner left every Dropbear/WS/TLS/SlowDNS port down.
BANNER_MAX=2000
# What the SSH-WS engine answers a WebSocket upgrade with.
WS_RESPONSE="Switching Protocols"

banner_backup() { [[ -f "$BAN" ]] && cp -f "$BAN" "$BAK" 2>/dev/null; }

banner_size() { wc -c < "${1:-$BAN}" 2>/dev/null || echo 0; }
banner_size_ok() {
  local n; n=$(banner_size "$1")
  (( n <= BANNER_MAX )) && return 0
  err "The banner is ${n} bytes; Dropbear accepts at most ${BANNER_MAX} bytes"
  err "and would not start with it. Nothing was changed."
  return 1
}

# Dropbear only reads the banner at startup, so applying one restarts it,
# and a restart ends every session behind it (KillMode=control-group).
banner_confirm() {
  systemctl is-active --quiet dropbear 2>/dev/null || return 0
  warn "Dropbear is restarted to load the banner: EVERY customer connected"
  warn "through Dropbear / WS / TLS / SlowDNS is disconnected."
  pt_yes " Apply the banner now? (y/N): "
}

# $1: copy of the banner Dropbear was running with, put back if it does not
# come up with the new one. Returns non-zero when Dropbear is left down.
banner_apply() {
  local prev="${1:-}"
  # OpenSSH reads the banner file at every login: it only needs the Banner
  # line once, and a reload (not a restart) to pick that up.
  if [[ -f /etc/ssh/sshd_config ]] && ! grep -qE '^Banner[[:space:]]' /etc/ssh/sshd_config; then
    cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.bak-banner 2>/dev/null
    echo "Banner ${BAN}" >>/etc/ssh/sshd_config
    if sshd -t >/dev/null 2>&1; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
    else
      cp -f /etc/ssh/sshd_config.bak-banner /etc/ssh/sshd_config
      warn "sshd rejected its config; the OpenSSH banner was not changed."
    fi
    rm -f /etc/ssh/sshd_config.bak-banner
  fi
  systemctl is-active --quiet dropbear 2>/dev/null || return 0
  systemctl restart dropbear 2>/dev/null
  sleep 2
  systemctl is-active --quiet dropbear 2>/dev/null && return 0
  err "Dropbear does not start with this banner."
  if [[ -n "$prev" && -f "$prev" ]]; then
    cp -f "$prev" "$BAN"
    systemctl restart dropbear 2>/dev/null
    sleep 2
    if systemctl is-active --quiet dropbear 2>/dev/null; then
      warn "The previous banner was put back; Dropbear is running again."
      return 1
    fi
  fi
  err "Dropbear is still down: journalctl -u dropbear -n 20 --no-pager"
  return 1
}

# Put the banner in $1 in place and apply it, after the size check and the
# operator's confirmation. The banner it replaces is kept in $BAK.
banner_set() {
  local new="$1" prev="" rc=0
  banner_size_ok "$new" || return 1
  banner_confirm || { info "Cancelled; the banner was not changed."; return 1; }
  if [[ -f "$BAN" ]]; then
    prev=$(mktemp); cp -f "$BAN" "$prev"
    banner_backup
  fi
  install -m 0644 "$new" "$BAN"
  banner_apply "$prev" || rc=1
  [[ -n "$prev" ]] && rm -f "$prev"
  return $rc
}

# ---- 1. Change Server Message[Banner] ----
banner_edit() {
  # Edit a copy: the live file only changes once it passed the checks.
  local tmp; tmp=$(mktemp)
  [[ -f "$BAN" ]] && cat "$BAN" >"$tmp"
  nano "$tmp" 2>/dev/null || vi "$tmp"
  pt_screen
  echo ""
  if [[ ! -s "$tmp" ]] || { [[ -f "$BAN" ]] && cmp -s "$tmp" "$BAN"; }; then
    rm -f "$tmp"; info "No changes made."; pt_enter; return
  fi
  if banner_set "$tmp"; then ok "Banner saved and applied."; fi
  rm -f "$tmp"
  pt_enter
}

# ---- 2. Change Server Response ----
banner_response() {
  clear
  echo ""
  echo -e " Server Response : ${PT_HDR}${WS_RESPONSE}${NC}"
  echo " The SSH-WS engine of this server answers with this text; it cannot be changed here."
  pt_enter
}

# ---- The screen (FEATURES 18) ----
banner_screen() {
  pt_menu_start
  while true; do
    pt_screen
    echo ""
    printf '   %s.) %s\n' 1 "Change Server Message[Banner]" 2 "Change Server Response" 3 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_ask " Select from options [1-3 or x] : " REPLY_OPT
    REPLY_OPT="${REPLY_OPT//[[:space:]]/}"
    case "$REPLY_OPT" in
      1) banner_edit ;;
      2) banner_response ;;
      3) pt_back menu-features ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
pt_locale
banner_screen
