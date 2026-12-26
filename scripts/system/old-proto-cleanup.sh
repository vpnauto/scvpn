#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Removes NoobzVPN, Hysteria2, L2TP/IPsec and WireGuard from a
#              server that got them (2026-12-08; taken out 2026-12-09, at
#              the owner's request), and SlowDNS's second nameserver
#              "NameServer vpnauto" (2026-12-10, taken out the same day)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Run by post-update (menu-update) and the uninstaller; nothing to do on a
# server that never had them, so it can run every time. Self-contained:
# their setup commands and libraries are among the files it deletes.
# What goes, for each: the service and its unit, firewall table, drop-ins,
# binary, config, system user, settings and counters; their account rows
# (deleted for good) and WireGuard's peer table; the old commands and
# libraries. ZiVPN, which shares the account layer (proto.sh) and the
# login check (vpnauto-udpauth), is not touched.
# HAProxy loses its /noobz route by a reload (customers stay connected).
# The packages (strongswan, xl2tpd, wireguard-tools) stay installed,
# stopped and disabled.
# The second nameserver: unit slowdns2 (plain dnstt on udp/PORT3), its
# binary, NSDOMAIN2/PORT3 in slowdns.conf and net-guard's iptables redirect
# (nat chain VPNAUTO-SLOWDNS2). The first nameserver (slowdns, ePro) is not
# restarted; its customers stay connected.
# ========================================================
ETC="/usr/sbin/vpnauto"
DB="${ETC}/vpnauto.db"
UA="/var/lib/vpnauto-udpauth"
SD_CONF="${ETC}/slowdns/slowdns.conf"
SD2_CHAIN="VPNAUTO-SLOWDNS2"

sd2_present() {
  local t
  [[ -e /etc/systemd/system/slowdns2.service || -e /usr/sbin/dnstt-server-plain ]] && return 0
  grep -qE '^(NSDOMAIN2|PORT3)=' "$SD_CONF" 2>/dev/null && return 0
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    "$t" -w -t nat -S "$SD2_CHAIN" >/dev/null 2>&1 && return 0
  done
  return 1
}

present() {
  local f
  sd2_present && return 0
  for f in /etc/systemd/system/noobzvpns.service /usr/sbin/noobzvpns /etc/noobzvpns \
           /etc/systemd/system/hysteria-server.service /usr/sbin/hysteria /etc/hysteria \
           /etc/swanctl/conf.d/vpnauto-l2tp.conf /etc/systemd/system/xl2tpd.service.d/vpnauto-l2tp.conf \
           /etc/systemd/system/vpnauto-wg.service "${ETC}/wg" \
           /usr/sbin/noobz-setup /usr/sbin/hysteria-setup /usr/sbin/l2tp-setup /usr/sbin/wg-setup \
           "${ETC}/lib/noobz.sh" "${ETC}/lib/hysteria.sh" "${ETC}/lib/l2tp.sh" "${ETC}/lib/wg.sh" \
           "${ETC}/noobz.conf" "${ETC}/hysteria.conf" "${ETC}/wg.conf" "${ETC}/l2tp.psk"; do
    [[ -e "$f" ]] && return 0
  done
  [[ -f "$DB" ]] && command -v sqlite3 >/dev/null 2>&1 \
    && [[ "$(sqlite3 -cmd '.timeout 8000' "$DB" \
             "SELECT (SELECT COUNT(*) FROM accounts WHERE protocol IN ('noobzvpn','hysteria','l2tp','wireguard'))
                   + (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='wg_peers');" 2>/dev/null)" =~ ^[1-9] ]] \
    && return 0
  return 1
}

# Stopped first, then disabled: "disable --now" of a SysV service (xl2tpd)
# only disabled it and left it running.
svc_off() {
  systemctl stop "$@" >/dev/null 2>&1
  systemctl disable --quiet "$@" >/dev/null 2>&1
  return 0
}

sys_user_del() {
  # Only the panel's own system user (uid below 1000). Before bf631de the
  # names were not reserved, so an SSH customer may be called "hysteria"
  # or "noobzvpns": that account (uid 1000+) and its group stay.
  local uid
  uid=$(getent passwd "$1" | cut -d: -f3)
  if [[ -n "$uid" ]]; then
    [[ "$uid" =~ ^[0-9]+$ ]] && (( uid > 0 && uid < 1000 )) || return 0
    userdel "$1" >/dev/null 2>&1
  fi
  getent group "$1" >/dev/null && groupdel "$1" >/dev/null 2>&1
  return 0
}

[[ $EUID -eq 0 ]] || { echo "old-proto-cleanup: run as root" >&2; exit 1; }
[[ "${1:-}" == --check ]] && { present; exit $?; }
present || exit 0

# SlowDNS second nameserver ("NameServer vpnauto")
if sd2_present; then
  sd2_port=$(sed -n 's/^PORT3=\([0-9]\{1,5\}\)$/\1/p' "$SD_CONF" 2>/dev/null | tail -1)
  # Its default when PORT3 is gone (slowdns.conf restored from an older
  # backup while slowdns2 still existed): its firewall opening stays else.
  sd2_port=${sd2_port:-5301}
  svc_off slowdns2.service
  rm -f /etc/systemd/system/slowdns2.service /usr/sbin/dnstt-server-plain
  rm -rf /etc/systemd/system/slowdns2.service.d
  if [[ -f "$SD_CONF" ]] && grep -qE '^(NSDOMAIN2|PORT3)=' "$SD_CONF"; then
    if tmp=$(mktemp "${SD_CONF}.XXXXXX") && grep -vE '^(NSDOMAIN2|PORT3)=' "$SD_CONF" >"$tmp"; then
      chmod 644 "$tmp"; mv -f "$tmp" "$SD_CONF"
    else
      rm -f "$tmp"; echo "old-proto-cleanup: NSDOMAIN2/PORT3 not removed from ${SD_CONF}" >&2
    fi
  fi
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    while "$t" -w -t nat -D PREROUTING -p udp -j "$SD2_CHAIN" 2>/dev/null; do :; done
    while "$t" -w -t nat -D PREROUTING -j "$SD2_CHAIN" 2>/dev/null; do :; done
    "$t" -w -t nat -F "$SD2_CHAIN" 2>/dev/null
    "$t" -w -t nat -X "$SD2_CHAIN" 2>/dev/null
    # The accept rule net-guard's dns_open added for its port (firewalls
    # that drop udp), unless SlowDNS still uses that port.
    if [[ "$sd2_port" =~ ^[0-9]+$ ]] && ! grep -qE "^PORT2?=${sd2_port}\$" "$SD_CONF" 2>/dev/null \
       && (( sd2_port != 53 && sd2_port != 5300 )); then
      while "$t" -w -D INPUT -p udp --dport "$sd2_port" -m comment --comment vpnauto-dns -j ACCEPT 2>/dev/null; do :; done
    fi
  done
  if [[ "$sd2_port" =~ ^[0-9]+$ ]] && (( sd2_port != 53 && sd2_port != 5300 )) \
     && ! grep -qE "^PORT2?=${sd2_port}\$" "$SD_CONF" 2>/dev/null && [[ -f "${ETC}/net-guard.dns-open" ]]; then
    if grep -qxF "ufw ${sd2_port}/udp" "${ETC}/net-guard.dns-open"; then
      command -v ufw >/dev/null 2>&1 && ufw delete allow "${sd2_port}/udp" >/dev/null 2>&1
    fi
    if grep -qxF "firewalld ${sd2_port}/udp" "${ETC}/net-guard.dns-open"; then
      command -v firewall-cmd >/dev/null 2>&1 && {
        firewall-cmd --remove-port="${sd2_port}/udp" >/dev/null 2>&1
        firewall-cmd --permanent --remove-port="${sd2_port}/udp" >/dev/null 2>&1; }
    fi
    if tmp=$(mktemp "${ETC}/net-guard.dns-open.XXXXXX"); then
      grep -vxE "(ufw|firewalld) ${sd2_port}/udp" "${ETC}/net-guard.dns-open" >"$tmp"
      chmod 600 "$tmp"; mv -f "$tmp" "${ETC}/net-guard.dns-open"
    fi
  fi
  systemctl daemon-reload 2>/dev/null
  # net-guard's SlowDNS conntrack timeout no longer lists that port.
  [[ -x /usr/sbin/net-guard && -f /etc/systemd/system/net-guard.service ]] && /usr/sbin/net-guard >/dev/null 2>&1
fi

# NoobzVPN
svc_off noobzvpns.service
rm -f /etc/systemd/system/noobzvpns.service
nft delete table inet vpnauto_noobz 2>/dev/null
rm -f /usr/sbin/noobzvpns; rm -rf /etc/noobzvpns
rm -f "${ETC}/noobz.conf" "${ETC}/noobz-blocked" "${ETC}/noobz-counters"
sys_user_del noobzvpns

# Hysteria2
svc_off hysteria-server.service
rm -f /etc/systemd/system/hysteria-server.service
rm -f /usr/sbin/hysteria; rm -rf /etc/hysteria
rm -f "${ETC}/hysteria.conf" "${UA}/hysteria.users" "${UA}/hysteria.seen"
sys_user_del hysteria

# L2TP/IPsec
if [[ -e /etc/swanctl/conf.d/vpnauto-l2tp.conf || -e /etc/systemd/system/xl2tpd.service.d/vpnauto-l2tp.conf ]]; then
  svc_off xl2tpd
  rm -f /etc/swanctl/conf.d/vpnauto-l2tp.conf
  command -v swanctl >/dev/null 2>&1 && swanctl --load-all >/dev/null 2>&1
  svc_off strongswan
  # The ppp secrets file held only the L2TP accounts.
  [[ -f /etc/ppp/chap-secrets ]] && printf '# client\tserver\tsecret\tIP addresses\n' >/etc/ppp/chap-secrets
fi
nft delete table inet vpnauto_l2tp 2>/dev/null
rm -f /etc/systemd/system/nftables.service.d/vpnauto-l2tp.conf /etc/systemd/system/xl2tpd.service.d/vpnauto-l2tp.conf \
      /etc/strongswan.d/vpnauto-l2tp.conf /etc/strongswan.d/charon/vpnauto-l2tp.conf \
      /etc/ppp/ip-up.d/vpnauto-l2tp /etc/ppp/ip-down.d/vpnauto-l2tp /etc/ppp/options.vpnauto-l2tp \
      /etc/sysctl.d/90-vpnauto-l2tp.conf "${ETC}/l2tp.psk"
rm -rf /run/vpnauto/l2tp /run/vpnauto/l2tp-counters /run/vpnauto/l2tp-done

# WireGuard
svc_off vpnauto-wg.service
nft delete table inet vpnauto_wg 2>/dev/null
ip link del wg-vpnauto 2>/dev/null
rm -f /etc/systemd/system/vpnauto-wg.service /etc/systemd/system/nftables.service.d/vpnauto-wg.conf \
      /etc/sysctl.d/90-vpnauto-wg.conf "${ETC}/wg.conf" /run/vpnauto/wg-counters
rm -rf "${ETC}/wg"

systemctl daemon-reload 2>/dev/null

# Their accounts, for good, and WireGuard's peers.
if [[ -f "$DB" ]] && command -v sqlite3 >/dev/null 2>&1; then
  sqlite3 -bail -cmd '.timeout 8000' "$DB" "
BEGIN IMMEDIATE;
INSERT INTO audit_log (actor, action, protocol, username, detail)
  SELECT 'system', 'uninstall', protocol, '*', 'removed from the panel (' || COUNT(*) || ' rows)'
  FROM accounts WHERE protocol IN ('noobzvpn','hysteria','l2tp','wireguard') GROUP BY protocol;
DELETE FROM accounts WHERE protocol IN ('noobzvpn','hysteria','l2tp','wireguard');
DROP TABLE IF EXISTS wg_peers;
COMMIT;" >/dev/null 2>&1 || echo "old-proto-cleanup: their account rows not deleted" >&2
fi

# Their commands and libraries (the update installs files, never deletes).
rm -f /usr/sbin/noobz-setup /usr/sbin/hysteria-setup /usr/sbin/l2tp-setup /usr/sbin/wg-setup \
      "${ETC}/lib/noobz.sh" "${ETC}/lib/hysteria.sh" "${ETC}/lib/l2tp.sh" "${ETC}/lib/wg.sh"

# HAProxy's /noobz route (haproxy-cfg no longer writes it); a reload.
if [[ -x /usr/sbin/haproxy-cfg ]] && grep -q '^backend noobz_plain' /etc/haproxy/haproxy.cfg 2>/dev/null; then
  /usr/sbin/haproxy-cfg >/dev/null 2>&1 || echo "old-proto-cleanup: HAProxy not rebuilt; run: haproxy-cfg" >&2
fi
exit 0
