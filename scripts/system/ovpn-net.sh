#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: OpenVPN customers' internet: NAT and isolation
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: ovpn-net install     write the unit, fix the UDP subnet, load the rules
#                             (installer, menu-update); safe to run again
#        ovpn-net apply       load the rules (the unit; nftables.service after
#                             its "flush ruleset")
#        ovpn-net status
#        ovpn-net uninstall
#
# OpenVPN pushes "redirect-gateway": a customer's whole traffic comes in on
# tun0 (TCP 1194) or tun1 (UDP 25000) and had nowhere to go, as nothing
# translated it to this server's address. The nftables table inet vpnauto_ovpn
# masquerades it, and keeps customers off this server itself, private,
# link-local and CGNAT networks (the provider's network and metadata
# address) and each other. SMTP (port 25) is open, as on Potato.
#
# Each server has its own subnet (TCP 10.9.0.0/24, UDP 10.9.1.0/24): with
# one subnet for both, replies went to the other server's tun device.
#
# Each server gets a management socket (root only) that acc_ssh_kick ends a
# locked, deleted or expired customer's OpenVPN clients through.
#
# A server whose config changed here is restarted only when nobody is
# connected to it; otherwise the change waits for its next restart.
# ========================================================
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v info >/dev/null 2>&1 || { info() { echo "[*] $*"; }; ok() { echo "[+] $*"; }; warn() { echo "[!] $*"; }; err() { echo "[x] $*" >&2; }; }

SELF="/usr/sbin/ovpn-net"
TABLE="vpnauto_ovpn"
UNIT="/etc/systemd/system/vpnauto-ovpn-net.service"
NFT_DROPIN="/etc/systemd/system/nftables.service.d/vpnauto-ovpn-net.conf"
OVPN_DIR="/etc/openvpn/server"
TCP_CONF="${OVPN_DIR}/server-tcp-1194.conf"
UDP_CONF="${OVPN_DIR}/server-udp-25000.conf"
UDP_UNIT="openvpn-server@server-udp-25000"
TCP_UNIT="openvpn-server@server-tcp-1194"
# Servers whose config changed (tcp, udp): restart_changed.
declare -A CHANGED=()
NETS="10.9.0.0/24, 10.9.1.0/24"

installed() { [[ -f "$TCP_CONF" || -f "$UDP_CONF" ]]; }

rules() {
  cat <<EOF
table inet ${TABLE}
delete table inet ${TABLE}
table inet ${TABLE} {
  chain input {
    type filter hook input priority filter - 5; policy accept;
    iifname "tun*" ip saddr { ${NETS} } ct state established,related accept
    iifname "tun*" ip saddr { ${NETS} } drop
  }
  chain forward {
    type filter hook forward priority filter - 5; policy accept;
    iifname "tun*" oifname "tun*" drop
    oifname "tun*" ct state new drop
    iifname "tun*" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } drop
    iifname "tun*" meta l4proto != { tcp, udp, icmp } drop
    iifname "tun*" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
    oifname "tun*" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr { ${NETS} } oifname != "tun*" masquerade
  }
}
EOF
}

apply() {
  installed || return 0
  command -v nft >/dev/null 2>&1 || { err "nft is missing (apt-get install nftables)."; return 1; }
  rules | nft -f - || { err "nftables refused the OpenVPN rules."; return 1; }
  sysctl -q -w net.ipv4.ip_forward=1
}

# The management socket (see the header), in /run/openvpn-server (the
# openvpn package's 0710 root directory), for root alone.
fix_management() {
  local conf name k
  for k in tcp udp; do
    if [[ "$k" == tcp ]]; then conf="$TCP_CONF"; else conf="$UDP_CONF"; fi
    [[ -f "$conf" ]] || continue
    grep -q '^management ' "$conf" && continue
    name=$(basename "$conf" .conf)
    sed -i -e '$a\' "$conf"
    printf '%s\n' "management /run/openvpn-server/${name}.sock unix" "management-client-user root" >>"$conf"
    CHANGED[$k]=1
  done
}

# The servers changed above, each restarted only when nobody is on it.
restart_changed() {
  local k unit n
  for k in "${!CHANGED[@]}"; do
    if [[ "$k" == tcp ]]; then unit="$TCP_UNIT"; else unit="$UDP_UNIT"; fi
    systemctl is-active --quiet "$unit" || continue
    n=$(ovpn_clients "$k")
    if [[ "$n" == "0" ]]; then
      systemctl restart "$unit" && ok "OpenVPN ${k^^}: new settings in use (nobody was connected)."
    else
      warn "OpenVPN ${k^^}: new settings at its next restart (connected now: ${n})."
    fi
  done
}

# Customers connected to a server (tcp, udp), from its status file (rewritten
# every minute). Versions 2/3 list them as CLIENT_LIST rows, version 1 between
# "Common Name," and "ROUTING TABLE". A file missing or older than 3 minutes
# says nothing: "unknown", never 0.
ovpn_clients() {
  local f="${OVPN_DIR}/openvpn-status-${1}.log"
  if [[ ! -f "$f" ]] || [[ -z "$(find "$f" -mmin -3 2>/dev/null)" ]]; then echo "unknown"; return; fi
  awk -F'[,\t]' '
    $1 == "CLIENT_LIST" { n++ }
    $1 == "Common Name" { v1 = 1; next }
    /^ROUTING TABLE/    { v1 = 0 }
    v1 && NF > 1        { n++ }
    END { print n + 0 }' "$f"
}

install_unit() {
  local changed=0 new
  new=$(cat <<EOF
[Unit]
Description=vpnauto: OpenVPN customers' NAT and isolation
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF} apply
ExecStop=-/usr/sbin/nft delete table inet ${TABLE}

[Install]
WantedBy=multi-user.target
EOF
)
  if [[ "$(cat "$UNIT" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$UNIT"; changed=1; fi
  # nftables.service runs "flush ruleset" on start, reload and stop: load the
  # table again after each (as net-guard does).
  new=$(cat <<EOF
# vpnauto: nftables.conf flushes every table; restore OpenVPN's NAT.
[Service]
ExecStartPost=-${SELF} apply
ExecReload=-${SELF} apply
ExecStopPost=-${SELF} apply
EOF
)
  mkdir -p "${NFT_DROPIN%/*}"
  if [[ "$(cat "$NFT_DROPIN" 2>/dev/null)" != "$new" ]]; then printf '%s\n' "$new" >"$NFT_DROPIN"; changed=1; fi
  (( changed )) && systemctl daemon-reload
  systemctl enable --quiet vpnauto-ovpn-net.service 2>/dev/null
  return 0
}

do_install() {
  installed || { info "OpenVPN is not installed; nothing to do."; return 0; }
  if ! command -v nft >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nftables >/dev/null 2>&1 \
      || { err "apt-get could not install nftables."; return 1; }
  fi
  install_unit
  apply || return 1
  # Started (RemainAfterExit) so that "stop" removes the table.
  systemctl start vpnauto-ovpn-net.service 2>/dev/null
  fix_management
  restart_changed
  ok "OpenVPN customers reach the internet through NAT (table inet ${TABLE})."
}

do_status() {
  if nft list table inet "$TABLE" >/dev/null 2>&1; then
    ok "table inet ${TABLE} loaded"
  else
    warn "table inet ${TABLE} missing (ovpn-net install)"
  fi
  grep -H '^server ' "$TCP_CONF" "$UDP_CONF" 2>/dev/null
}

do_uninstall() {
  systemctl disable --now --quiet vpnauto-ovpn-net.service 2>/dev/null
  nft delete table inet "$TABLE" 2>/dev/null
  rm -f "$UNIT" "$NFT_DROPIN"
  systemctl daemon-reload
  return 0
}

case "${1:-}" in
  install)   do_install ;;
  apply)     apply ;;
  status)    do_status ;;
  uninstall) do_uninstall ;;
  *) echo "Usage: ovpn-net install | apply | status | uninstall"; exit 1 ;;
esac
