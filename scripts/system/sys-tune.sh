#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Connection tracking sized for a VPN server
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: sys-tune          write and apply (installer, menu-update); safe to
#                          run again, nobody is disconnected
#        sys-tune status   show the values in force
#
# Every connection through this server (HAProxy, Xray's outbound, OpenVPN
# NAT) has a conntrack entry. The kernel's defaults are made for
# desktops: 8192 entries on a 1 GB VPS, and an established TCP entry kept 5
# days after its last packet. Dead entries pile up until the table is full,
# and then new connections are dropped ("nf_conntrack: table full").
#   - nf_conntrack_max 131072 (memory is used per entry, about 300 bytes,
#     only when in use; the hash table, 32768 buckets or the kernel's own if
#     bigger, 256 KB). 65536 was full on 2026-12-07 with SlowDNS at 1,500
#     queries a second (each one a flow; net-guard now keeps them 5 s) and
#     sat at 40,000-50,000 once they kept 5 s at 3,500 a second;
#   - established TCP 7440 s: the shortest idle time RFC 5382 allows NAT,
#     so idle tunnels through NAT keep working.
# nf_conntrack is loaded at boot (modules-load.d), before sysctl applies
# these, or its keys would not exist yet.
#
# kernel.panic 10: Debian's 0 leaves a crashed kernel hanging forever (the
# server stops answering even ARP until someone reboots it by hand); with
# 10 it reboots itself after 10 s. A value the operator set stays.
# ========================================================
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }

# 131072 filled on 2026-12-11 - 63,268 of it UDP, from SlowDNS alone, on a
# server that was otherwise idle. A full table drops every new connection:
# the host still answers a ping and takes no sessions, which is exactly what
# a "dead" VPS looked like. 262144 costs about 78 MB when every entry is in
# use, against the 1.9 GB this VPS has; the buckets stay at max/4 so lookups
# do not slow down.
CT_MAX=262144
CT_BUCKETS=65536
CT_ESTABLISHED=7440
# UDP flows are short (one DNS query each): 30 s of them is 6 times the
# entries TCP would leave behind for the same traffic. The kernel keeps an
# unassured UDP flow 30 s and an assured one 180 s, and SlowDNS at a few
# thousand queries a second filled 63,000 of the 131,072 entries on
# 2026-12-11 while the server was otherwise idle. net-guard pins the SlowDNS
# port to 5 s through nftables; these cover every other UDP service here.
CT_UDP_TIMEOUT=15
CT_UDP_STREAM_TIMEOUT=30
SYSCTL_FILE="/etc/sysctl.d/90-vpnauto-conntrack.conf"
MODLOAD_FILE="/etc/modules-load.d/vpnauto-conntrack.conf"
MODPROBE_FILE="/etc/modprobe.d/vpnauto-conntrack.conf"
PANIC_FILE="/etc/sysctl.d/90-vpnauto-panic.conf"
PANIC_SECS=10

apply() {
  local cur buckets
  echo "nf_conntrack" >"$MODLOAD_FILE"
  modprobe nf_conntrack 2>/dev/null
  # Never fewer buckets than the kernel chose (it gives a bigger server
  # more), at boot as well as now.
  cur=$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || echo 0)
  [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
  buckets=$(( cur > CT_BUCKETS ? cur : CT_BUCKETS ))
  echo "options nf_conntrack hashsize=${buckets}" >"$MODPROBE_FILE"
  if (( cur < buckets )); then
    echo "$buckets" >/sys/module/nf_conntrack/parameters/hashsize 2>/dev/null
  fi
  cat >"$SYSCTL_FILE" <<EOF
# vpnauto (sys-tune): conntrack sized for a VPN server.
net.netfilter.nf_conntrack_max = ${CT_MAX}
net.netfilter.nf_conntrack_tcp_timeout_established = ${CT_ESTABLISHED}
net.netfilter.nf_conntrack_udp_timeout = ${CT_UDP_TIMEOUT}
net.netfilter.nf_conntrack_udp_timeout_stream = ${CT_UDP_STREAM_TIMEOUT}
EOF
  sysctl -q -w net.netfilter.nf_conntrack_udp_timeout="$CT_UDP_TIMEOUT"
  sysctl -q -w net.netfilter.nf_conntrack_udp_timeout_stream="$CT_UDP_STREAM_TIMEOUT"
  # Raise only: a bigger value set by hand stays.
  cur=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)
  if (( cur < CT_MAX )); then
    sysctl -q -w net.netfilter.nf_conntrack_max="$CT_MAX"
  else
    sed -i "s/^net.netfilter.nf_conntrack_max = .*/net.netfilter.nf_conntrack_max = ${cur}/" "$SYSCTL_FILE"
  fi
  # Only when nothing set it: no file of ours yet and the kernel still at 0.
  if [[ ! -f "$PANIC_FILE" ]] && [[ "$(sysctl -n kernel.panic 2>/dev/null)" == 0 ]]; then
    printf '# vpnauto (sys-tune): reboot %s s after a kernel panic.\nkernel.panic = %s\n' \
      "$PANIC_SECS" "$PANIC_SECS" >"$PANIC_FILE"
    sysctl -q -w kernel.panic="$PANIC_SECS"
  fi
  sysctl -q -w net.netfilter.nf_conntrack_tcp_timeout_established="$CT_ESTABLISHED"
}

status() {
  local cur max
  cur=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
  max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)
  echo "conntrack entries : ${cur} / ${max}"
  echo "hash buckets      : $(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null)"
  echo "tcp established   : $(sysctl -n net.netfilter.nf_conntrack_tcp_timeout_established 2>/dev/null) s"
  echo "udp timeout       : $(sysctl -n net.netfilter.nf_conntrack_udp_timeout 2>/dev/null) s ($(sysctl -n net.netfilter.nf_conntrack_udp_timeout_stream 2>/dev/null) s assured)"
  echo "reboot on panic   : $(sysctl -n kernel.panic 2>/dev/null) s (0 = never)"
  echo "congestion control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) ($(sysctl -n net.core.default_qdisc 2>/dev/null))"
  # A full table drops every new connection: the server still answers a ping
  # and stops taking sessions, which is what a "dead" VPS looked like on
  # 2026-12-11. Say so while there is still time to act.
  if [[ "$max" -gt 0 ]] && (( cur * 100 / max >= 75 )); then
    echo "WARNING           : the conntrack table is ${cur} of ${max} (over 75%)."
    echo "                    New connections are dropped when it is full."
    echo "                    Look at: conntrack -L -p udp | grep -o 'dport=[0-9]*' | sort | uniq -c | sort -rn | head"
  fi
  # The kernel's own counter, and it only grows: a UDP server whose socket
  # buffer is too small throws packets away here (see np_udp_sysctl).
  local rcvbuf
  rcvbuf=$(awk '/^Udp:/{print $7}' /proc/net/snmp 2>/dev/null || echo 0)
  if [[ "$rcvbuf" =~ ^[0-9]+$ ]] && (( rcvbuf > 0 )); then
    echo "UDP rcvbuf errors : ${rcvbuf} packets dropped (socket buffer too small)"
  fi
}

case "${1:-}" in
  "")     apply ;;
  status) status ;;
  *) echo "Usage: sys-tune [status]"; exit 1 ;;
esac
