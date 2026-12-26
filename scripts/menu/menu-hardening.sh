#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Security SYN ETC (FEATURES 16): "Patch Security" ON/OFF, a
#              protection patch against SYN floods and packet abuse
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: menu-hardening           the screen (FEATURES 16)
#        menu-hardening --on      turn the patch on  (same as option 1)
#        menu-hardening --off     remove the patch completely (option 2)
#        menu-hardening --apply   load the nftables table again when the
#                                 patch is on (vpnauto-security.service, and
#                                 nftables.service after its "flush ruleset")
#        menu-hardening --status  ON or OFF
#
# Off by default. ON installs:
#   - /etc/sysctl.d/90-vpnauto-security.conf: SYN cookies, fewer SYN-ACK
#     retries, ICMP redirects and source routes ignored, loose reverse path
#     filter (loose: OpenVPN's tun devices route asymmetrically),
#     martians not logged (a flood would fill the journal). The values in
#     force before are kept in /usr/sbin/vpnauto/security.sysctl and put
#     back by OFF.
#   - the nftables table "inet vpnauto_security" (input only, loopback
#     exempt): drops packets conntrack calls invalid and TCP flag
#     combinations no real stack sends (NULL, XMAS, SYN+FIN, SYN+RST), and
#     limits new connections (bare SYNs) per source address to 300/s, burst
#     600: far above what a CGNAT address full of customers opens, and
#     Cloudflare's edges (WS over the CDN) are not limited at all.
#     Established traffic is never matched by the limit, and nothing is
#     forwarded through this table (OpenVPN customers' NAT is ovpn-net's).
#   - vpnauto-security.service, which loads the table at boot, and a drop-in for
#     nftables.service (as net-guard has) that loads it again after nftables
#     flushes the ruleset.
# fail2ban, where an operator installed it, is not touched by any of this.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; }

SEC_TABLE="vpnauto_security"
SEC_SYSCTL="/etc/sysctl.d/90-vpnauto-security.conf"
SEC_PREV="${AS_ETC:-/usr/sbin/vpnauto}/security.sysctl"
SEC_UNIT="/etc/systemd/system/vpnauto-security.service"
SEC_DROPIN="/etc/systemd/system/nftables.service.d/vpnauto-security.conf"
SEC_SELF="/usr/sbin/menu-hardening"
# New connections a single source address may open, per second (burst).
SEC_SYN_RATE=300
SEC_SYN_BURST=600
# The values the kernel and systemd start with, for an OFF that finds no
# record of what was in force before ON.
SEC_DEFAULTS="net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_synack_retries = 5
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 1
net.ipv4.conf.default.accept_redirects = 1
net.ipv4.conf.all.secure_redirects = 1
net.ipv4.conf.default.secure_redirects = 1
net.ipv6.conf.all.accept_redirects = 1
net.ipv6.conf.default.accept_redirects = 1
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 0
net.ipv4.conf.default.log_martians = 0"

have_nft() { command -v nft >/dev/null 2>&1; }

# The sysctl drop-in. The SYN backlog is only ever raised (99-vpnauto.conf,
# read after this file, sets 8192 on every install).
sec_sysctl() {
  local backlog
  backlog=$(sysctl -n net.ipv4.tcp_max_syn_backlog 2>/dev/null)
  [[ "$backlog" =~ ^[0-9]+$ ]] && (( backlog > 8192 )) || backlog=8192
  cat <<EOF
# vpnauto: Security SYN ETC (menu -> FEATURES -> 16).
# Written by "Security ON", removed by "Security OFF".
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_max_syn_backlog = ${backlog}
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 0
net.ipv4.conf.default.log_martians = 0
EOF
}

# The address ranges of AS_CDN4 / AS_CDN6 (lib/common.sh), comma-separated,
# for an nftables set. Plain addresses and prefixes only.
sec_cdn() {
  local a out=() re='^[0-9.]+/[0-9]{1,2}$'
  [[ "$1" == 6 ]] && re='^[0-9A-Fa-f:]+/[0-9]{1,3}$'
  for a in $([[ "$1" == 6 ]] && echo "${AS_CDN6:-}" || echo "${AS_CDN4:-}"); do
    [[ "$a" =~ $re ]] && out+=("$a")
  done
  local IFS=,; echo "${out[*]}"
}

# The nftables table. "table; delete table" first makes loading it one
# atomic transaction, whether or not it is loaded already.
sec_rules() {
  local cdn4 cdn6 x4="" x6=""
  cdn4=$(sec_cdn 4); cdn6=$(sec_cdn 6)
  [[ -n "$cdn4" ]] && x4="ip saddr != @cdn4 "
  [[ -n "$cdn6" ]] && x6="ip6 saddr != @cdn6 "
  echo "table inet ${SEC_TABLE}"
  echo "delete table inet ${SEC_TABLE}"
  echo "table inet ${SEC_TABLE} {"
  [[ -n "$cdn4" ]] && echo "  set cdn4 { type ipv4_addr; flags interval; elements = { ${cdn4} } }"
  [[ -n "$cdn6" ]] && echo "  set cdn6 { type ipv6_addr; flags interval; elements = { ${cdn6} } }"
  cat <<EOF
  set syn4 { type ipv4_addr; size 65536; flags dynamic,timeout; timeout 1m; }
  set syn6 { type ipv6_addr; size 65536; flags dynamic,timeout; timeout 1m; }
  chain input {
    type filter hook input priority filter - 20; policy accept;
    iifname "lo" accept
    icmpv6 type { nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
    ct state invalid counter drop
    tcp flags & (fin|syn|rst|psh|ack|urg) == 0x0 counter drop
    tcp flags & (fin|syn|rst|psh|ack|urg) == fin|psh|urg counter drop
    tcp flags & (fin|syn|rst|psh|ack|urg) == fin|syn|rst|psh|ack|urg counter drop
    tcp flags & (fin|syn) == fin|syn counter drop
    tcp flags & (syn|rst) == syn|rst counter drop
    meta nfproto ipv4 tcp flags & (fin|syn|rst|ack) == syn ct state new ${x4}update @syn4 { ip saddr limit rate over ${SEC_SYN_RATE}/second burst ${SEC_SYN_BURST} packets } counter drop
    meta nfproto ipv6 tcp flags & (fin|syn|rst|ack) == syn ct state new ${x6}update @syn6 { ip6 saddr limit rate over ${SEC_SYN_RATE}/second burst ${SEC_SYN_BURST} packets } counter drop
  }
}
EOF
}

sec_table_loaded() { have_nft && nft list table inet "$SEC_TABLE" >/dev/null 2>&1; }

# ON while any part of the patch is in place (OFF then removes all of it).
sec_is_on() {
  [[ -f "$SEC_DROPIN" || -f "$SEC_UNIT" || -f "$SEC_SYSCTL" ]] || sec_table_loaded
}

# Load the table, checked first: a table nftables refuses changes nothing.
sec_load() {
  have_nft || { err "nft not found (apt-get install nftables)."; return 1; }
  local tmp; tmp=$(mktemp) || return 1
  sec_rules >"$tmp"
  if ! nft -c -f "$tmp" >/dev/null 2>&1; then
    err "nftables refused the rules; nothing was changed:"
    nft -c -f "$tmp" 2>&1 | head -5 | sed 's/^/    /'
    rm -f "$tmp"; return 1
  fi
  nft -f "$tmp"; local rc=$?
  rm -f "$tmp"
  return $rc
}

# --apply: what the units run. Nothing at all while the patch is off.
sec_apply() {
  [[ -f "$SEC_UNIT" || -f "$SEC_DROPIN" ]] || return 0
  sec_load
}

sec_write_units() {
  cat >"$SEC_UNIT" <<EOF || return 1
[Unit]
Description=vpnauto: Security SYN ETC (nftables table ${SEC_TABLE})
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SEC_SELF} --apply
ExecStop=-/usr/sbin/nft delete table inet ${SEC_TABLE}

[Install]
WantedBy=multi-user.target
EOF
  # nftables.service runs "flush ruleset" on start, reload and stop, which
  # removes this table too: load it again after each (as net-guard does).
  mkdir -p "${SEC_DROPIN%/*}" || return 1
  cat >"$SEC_DROPIN" <<EOF || return 1
# vpnauto: nftables.conf flushes every table; restore Security SYN ETC.
[Service]
ExecStartPost=-${SEC_SELF} --apply
ExecReload=-${SEC_SELF} --apply
ExecStopPost=-${SEC_SELF} --apply
EOF
  systemctl daemon-reload
}

# The values of the drop-in's keys in force now, as "key = value" lines.
sec_sysctl_now() {
  local k v
  while read -r k _; do
    [[ "$k" == net.* ]] || continue
    v=$(sysctl -n "$k" 2>/dev/null) || continue
    echo "${k} = ${v}"
  done < <(sec_sysctl)
}

sec_on() {
  have_nft || { err "nft not found (apt-get install nftables)."; return 1; }
  # The table first: if nftables refuses it, nothing else is changed.
  sec_load || return 1
  # What was in force before, once (a second ON keeps the first record).
  if [[ ! -s "$SEC_PREV" ]]; then
    ( umask 077; sec_sysctl_now >"${SEC_PREV}.tmp" ) && mv -f "${SEC_PREV}.tmp" "$SEC_PREV"
  fi
  sec_sysctl >"$SEC_SYSCTL" || { err "Could not write ${SEC_SYSCTL}."; return 1; }
  sysctl -q -e -p "$SEC_SYSCTL" >/dev/null 2>&1
  if ! sec_write_units; then
    err "Could not write the units; the rules are loaded until the next reboot."
    return 1
  fi
  systemctl enable --quiet vpnauto-security.service 2>/dev/null
  # Started (RemainAfterExit), so that stopping it removes the table.
  systemctl start vpnauto-security.service 2>/dev/null
  return 0
}

sec_off() {
  local line k v
  systemctl disable --now --quiet vpnauto-security.service 2>/dev/null
  if [[ -f "$SEC_UNIT" || -f "$SEC_DROPIN" ]]; then
    rm -f "${SEC_UNIT:?}" "${SEC_DROPIN:?}"
    # Only when it is empty: net-guard and ovpn-net keep their drop-ins there.
    rmdir "${SEC_DROPIN%/*}" 2>/dev/null
    systemctl daemon-reload 2>/dev/null
  fi
  sec_table_loaded && nft delete table inet "$SEC_TABLE" 2>/dev/null
  if [[ -f "$SEC_SYSCTL" || -f "$SEC_PREV" ]]; then
    rm -f "$SEC_SYSCTL"
    # Back to the values in force before ON.
    while IFS= read -r line; do
      [[ "$line" =~ ^(net\.[A-Za-z0-9_.]+)\ =\ ([0-9]+)$ ]] || continue
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
      sysctl -q -w "${k}=${v}" >/dev/null 2>&1
    done < <(if [[ -s "$SEC_PREV" ]]; then cat "$SEC_PREV"; else echo "$SEC_DEFAULTS"; fi)
    rm -f "$SEC_PREV"
  fi
  ! sec_table_loaded
}

# ---- The screen (FEATURES 16) ----
sec_screen() {
  local state
  pt_menu_start
  while true; do
    if sec_is_on; then state='\033[32mON\033[0m'; else state='\033[31mOFF\033[0m'; fi
    pt_screen
    echo ""
    echo -e "           Patch Security : ${state}"
    echo ""
    pt_line
    echo ""
    printf '    %s.) %s\n' 1 "Security ON" 2 "Security OFF" 3 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_choice 3
    case "$REPLY_OPT" in
      1) echo ""
         if sec_on; then
           ok "Patch Security ON: SYN flood and bad-packet protection active."
         else
           err "Patch Security not turned on."
         fi
         pt_enter ;;
      2) echo ""
         if sec_off; then
           ok "Patch Security OFF: the protection patch is removed."
         else
           err "The nftables table ${SEC_TABLE} could not be removed: nft delete table inet ${SEC_TABLE}"
         fi
         pt_enter ;;
      3) pt_back menu-features ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

case "${1:-}" in
  --apply)  sec_apply; exit $? ;;
  --on)     [[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
            sec_on && ok "Patch Security ON."; exit $? ;;
  --off)    [[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
            sec_off && ok "Patch Security OFF."; exit $? ;;
  --status) if sec_is_on; then echo "ON"; else echo "OFF"; fi; exit 0 ;;
  "")       ;;
  *)        echo "Usage: menu-hardening [--on | --off | --apply | --status]"; exit 2 ;;
esac

require_root
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
pt_locale
sec_screen
