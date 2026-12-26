#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: START/STOP SERVICE (FEATURES 15), Potato's list:
#              choosing a service turns it off (stop + disable) or on
#              (enable + start); 11 restarts every panel service
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh
require_root
pt_locale
pt_menu_start

# The rows 1-10: LABEL|UNITS|CHECK. UNITS are turned off and on together;
# the row is ON when every unit of CHECK (default: UNITS) runs. The API's
# service may be started on demand by its socket, so the socket decides.
ROWS=(
  "OPENVPN|openvpn-server@server-tcp-1194 openvpn-server@server-udp-25000|"
  "DROPBEAR|dropbear|"
  "SQUID|squid|"
  "VMESS|xray@vmess|"
  "VLESS|xray@vless|"
  "TROJAN|xray@trojan|"
  "UDP-Custom|udp-custom|"
  "WEB|nginx|"
  "API|vpnauto-api.socket vpnauto-api.service|vpnauto-api.socket"
  "ZIVPN|zivpn|"
)
ST_ON='\033[32m[ON]\033[0m'
ST_OFF='\033[31m[OFF]\033[0m'

# True when systemd knows every unit (a template's instance counts once the
# template is installed).
units_loaded() {
  local u
  for u in "$@"; do
    [[ "$(systemctl show -p LoadState --value "$u" 2>/dev/null)" == loaded ]] || return 1
  done
}
units_on() { local u; for u in "$@"; do svc_active "$u" || return 1; done; }
# On, or set to start at boot: what Restart All restarts. A service turned
# off here (stopped and disabled) stays off.
unit_wanted() { systemctl is-enabled --quiet "$1" 2>/dev/null || svc_active "$1"; }

# A row: "   1.) OPENVPN         [ON]"
srow() { printf '%4s.) %-16s%b\n' "$1" "$2" "$3"; }
draw() {
  local i=0 r label units check
  clear
  echo ""
  pt_brand
  echo ""
  for r in "${ROWS[@]}"; do
    IFS='|' read -r label units check <<<"$r"
    i=$((i + 1))
    # shellcheck disable=SC2086 # unit lists
    if units_loaded ${check:-$units} && units_on ${check:-$units}; then
      srow "$i" "$label" "$ST_ON"
    else
      srow "$i" "$label" "$ST_OFF"
    fi
  done
  printf '%4s.) %s\n' 11 "Restart All Service" 12 "Back to Menu" x "Exit"
  echo ""
  pt_line
  echo ""
}

# The unit that failed, with its last log lines.
show_failed() {
  local u
  for u in "$@"; do
    svc_active "$u" && continue
    echo -e " ${RED}${u}${NC}:"
    journalctl -u "$u" -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
  done
}

# udp-custom's every-port UDP redirect (net-guard) follows its enabled state.
after_toggle() {
  case " $1 " in
    *" udp-custom "*) [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard >/dev/null 2>&1 ;;
  esac
  return 0
}

toggle() {
  local label units check
  IFS='|' read -r label units check <<<"$1"
  check="${check:-$units}"
  # shellcheck disable=SC2086 # unit lists
  if ! units_loaded $check; then
    warn "${label} is not installed on this server."; sleep 2; return 0
  fi
  echo ""
  # shellcheck disable=SC2086
  if units_on $check; then
    # A wrong key must not cut customers off: stopping asks first.
    if ! pt_yes " Stop ${label}? Its customers are disconnected. (y/N): "; then
      info "Cancelled."; sleep 1; return 0
    fi
    systemctl disable --now $units >/dev/null 2>&1
    after_toggle "$units"
    if units_on $check; then
      err "${label} is still running: journalctl -u ${units%% *}"; pt_enter
    else
      ok "${label} stopped; it stays off after a reboot."; sleep 1
    fi
  else
    systemctl enable $units >/dev/null 2>&1
    systemctl start $units >/dev/null 2>&1
    after_toggle "$units"
    # Type=simple units report success at once: give them a moment to fail.
    sleep 1
    if units_on $check; then
      ok "${label} started; it starts at boot too."; sleep 1
    else
      err "${label} did not start:"; show_failed $units; pt_enter
    fi
  fi
}

# ra LABEL CHECK UNIT...: restart the UNITs that are on or enabled, with one
# line of result. CHECK (or "-") is a config test run first: a service whose
# config is broken is left running as it is instead of going down.
ra_line() { printf ' %-11s : %b\n' "$1" "$2"; }
chk_nginx() { nginx -t -q; }
chk_ssh() { "$(command -v sshd || echo /usr/sbin/sshd)" -t; }
chk_haproxy() { haproxy -c -q -f /etc/haproxy/haproxy.cfg; }
ra() {
  local label="$1" check="$2" u todo=() known=0 bad=0
  shift 2
  for u in "$@"; do
    units_loaded "$u" || continue
    known=1
    unit_wanted "$u" && todo+=("$u")
  done
  (( known )) || return 0
  if (( ${#todo[@]} == 0 )); then ra_line "$label" "${YELLOW}[OFF]${NC} left off"; return 0; fi
  if [[ "$check" != "-" ]] && ! "$check" >/dev/null 2>&1; then
    ra_line "$label" "${RED}[SKIPPED]${NC} its config has errors"; return 0
  fi
  for u in "${todo[@]}"; do systemctl restart "$u" >/dev/null 2>&1 || bad=1; done
  if (( bad )); then ra_line "$label" "${RED}[FAILED]${NC} journalctl -u ${todo[0]}"
  else ra_line "$label" "${GREEN}[OK]${NC}"; fi
}

# BadVPN's instances (the ones loaded or enabled) and the old single unit.
badvpn_units() {
  local u
  {
    systemctl list-units --all --plain --no-legend 'badvpn@*' 2>/dev/null | awk '{print $1}'
    for u in /etc/systemd/system/*.wants/badvpn@*.service; do [[ -e "$u" ]] && basename "$u"; done
    echo badvpn
  } | sort -u
}

restart_all() {
  local sshu=ssh
  echo ""
  if ! pt_yes " Restart every service? Every customer is disconnected. (y/N): "; then
    info "Cancelled."; sleep 1; return 0
  fi
  echo ""
  # The admin's own session may run through Dropbear or HAProxy: those come
  # last, and a hang-up does not stop the rest half way.
  trap '' HUP
  units_loaded ssh || sshu=sshd
  ra "SQUID"      -  squid
  ra "OPENVPN"    -  openvpn-server@server-tcp-1194 openvpn-server@server-udp-25000
  ra "VMESS"      -  xray@vmess
  ra "VLESS"      -  xray@vless
  ra "TROJAN"     -  xray@trojan
  ra "UDP-Custom" -  udp-custom
  ra "ZIVPN"      -  zivpn
  # shellcheck disable=SC2046 # one unit name per line
  ra "BADVPN"     -  $(badvpn_units)
  ra "SlowDNS"    -  slowdns
  ra "OHP"        -  vpnauto-ohp
  ra "WEB"        chk_nginx nginx
  ra "API"        -  vpnauto-api.socket vpnauto-api.service
  # net-guard is a set of firewall rules, not a daemon: applied again.
  if [[ -x /usr/sbin/net-guard ]]; then
    if /usr/sbin/net-guard >/dev/null 2>&1; then ra_line "NET-GUARD" "${GREEN}[OK]${NC} rules applied"
    else ra_line "NET-GUARD" "${RED}[FAILED]${NC} net-guard check"; fi
  fi
  # OpenSSH keeps its open sessions over a restart.
  ra "SSH"        chk_ssh "$sshu"
  ra "SSH-WS"     -  ssh-ws
  ra "HAPROXY"    chk_haproxy haproxy
  ra "DROPBEAR"   -  dropbear
  trap - HUP
  pt_enter
}

while true; do
  draw
  pt_choice 12
  case "$REPLY_OPT" in
    [1-9]|10) toggle "${ROWS[REPLY_OPT - 1]}" ;;
    11) restart_all ;;
    # Back to FEATURES (or the menu that opened this screen).
    12) pt_back menu-features ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
