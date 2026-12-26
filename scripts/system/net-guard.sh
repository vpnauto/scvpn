#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Keep internal ports off the internet and route SlowDNS's
#              second port, with one nftables table of our own
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# The ssh-ws engine opens its REST API (8081) and UDPGW (7300) on every
# interface. UDPGW is only meant for clients inside an SSH tunnel (they reach
# it as 127.0.0.1:7300), so it is dropped from anything but loopback. The
# BadVPN instances on 7100-7600 (udpgw-setup) listen on loopback only;
# they are listed too, in case one is ever bound wider.
#
# The API can list customers with their passwords, create or delete accounts
# and disconnect sessions. It asks for a key from other addresses but answers
# 127.0.0.1 without one, and every customer can reach 127.0.0.1 through an
# SSH tunnel (Dropbear and udp-custom run as root, so the user id cannot tell
# them apart). Nothing in this project uses the API, so connections to 8081
# over loopback are refused as well. Customer-facing ports are not touched.
#
# Everything lives in the table "inet vpnauto_guard": nothing else in the
# system firewall (fail2ban, the provider's rules) is changed, with one
# exception: SlowDNS's ports (udp 53 and 5300) are opened in a firewall
# that would block them (dns_open: ufw, firewalld, an iptables INPUT chain
# that drops or rejects, an nftables input chain with policy drop). Only
# accept rules are added there, tagged "vpnauto-dns"; nothing is closed.
# A cloud provider's own firewall (security group) is outside the server:
# open udp 53 and 5300 there by hand.
#
#   net-guard            apply the rules (what the service runs at boot)
#   net-guard status     show the rules in force
#   net-guard check      print and validate the rules without applying them
#   net-guard flush      remove the rules until the next apply
#   net-guard install    write and enable net-guard.service, then apply
#   net-guard uninstall  disable the service and remove the rules (and the
#                        "vpnauto-dns" accept rules dns_open added)
#
# SlowDNS's DNS queries get short connection-tracking timeouts (see
# slowdns_ct_timeout).
#
# Optional /usr/sbin/vpnauto/net-guard.conf:
#   API_ALLOW="203.0.113.7 198.51.100.0/24"   # may still reach 8081 from
#                                              # outside (the API wants a key)
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; info() { echo "[INFO] $1"; }; warn() { echo "[WARN] $1"; }; }

TABLE="vpnauto_guard"
CONF="/usr/sbin/vpnauto/net-guard.conf"
UNIT="/etc/systemd/system/net-guard.service"
# The same rules once more after boot (see install_unit).
BOOT_UNIT="/etc/systemd/system/net-guard-boot.service"
BOOT_TIMER="/etc/systemd/system/net-guard-boot.timer"
SELF="/usr/sbin/net-guard"
# 81: nginx behind HAProxy (it expects the PROXY protocol, so a direct
# client only gets errors; HAProxy reaches it over loopback, and only HAProxy
# may: see PROXY_PORTS).
LOCAL_TCP_PORTS="81, 8081, 7100-7600"
API_PORT=8081
# Loopback ports that take the client's address from the connection itself
# (PROXY protocol, X-Forwarded-For): HAProxy's internal frontends and Xray's
# inbounds (lib/xray.sh), and nginx on 81 (the website API's allow list
# reads the PROXY header). Only HAProxy and Xray may connect to them. A
# customer's port forward could otherwise claim any address there (the API's
# allowed IPs, Xray's Limit IP). Root is not let through either: Dropbear's
# tunnel-only sessions and udp-custom run as root.
PROXY_PORTS="81, 10001-10007, 10011-10013, 10031-10033, 10080, 10082"
NFT_DROPIN="/etc/systemd/system/nftables.service.d/vpnauto-net-guard.conf"
# Private, CGNAT and link-local networks (a cloud's metadata address among
# them): customers' tunnels never reach these.
PRIV4="10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16"
PRIV6="fc00::/7, fe80::/10"

[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

have_nft() { command -v nft >/dev/null 2>&1; }

# Print the API allow-list from the config, split by address family.
# Anything that is not a plain address or CIDR is rejected, so nothing from
# the config can be read as nft syntax. A typo (300.1.1.1, 1.2.3.4/33) is
# skipped too: nft would refuse the whole table over it, and after a reboot
# nothing at all would guard 8081 and the loopback ports.
api_allow() {
  local fam="$1" a API_ALLOW=""
  [[ -f "$CONF" ]] && API_ALLOW=$(grep -E '^API_ALLOW=' "$CONF" | tail -1 | cut -d= -f2- | tr -d "\"'")
  for a in $API_ALLOW; do
    if [[ "$fam" == 4 && "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then :
    elif [[ "$fam" == 6 && "$a" =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ && "$a" == *:* ]]; then :
    else continue
    fi
    if python3 -I -c 'import ipaddress, sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$a" 2>/dev/null; then
      echo "$a"
    else
      echo "net-guard: API_ALLOW entry '${a}' is not a valid address; skipped" >&2
    fi
  done
}

# SlowDNS: dnstt-server binds a single -udp address, so it listens on PORT
# (53, the NS delegation target) and PORT2 (5300) is redirected to it.
slowdns_redirect() {
  local f=/usr/sbin/vpnauto/slowdns/slowdns.conf p1 p2
  [[ -f "$f" ]] || return 0
  p1=$(sed -n 's/^PORT=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  p2=$(sed -n 's/^PORT2=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1)
  [[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] || return 0
  echo "    udp dport ${p2} redirect to :${p1}"
}

# The port SlowDNS listens on (PORT, 53), for slowdns_ct_timeout.
slowdns_port() {
  local f=/usr/sbin/vpnauto/slowdns/slowdns.conf
  [[ -f "$f" ]] || return 0
  sed -n 's/^PORT=\([0-9]\{1,5\}\)$/\1/p' "$f" | tail -1
}

# Every DNS query that reaches SlowDNS is a new UDP flow for the kernel's
# connection tracking (resolvers pick a new source port for each), kept
# 30 s, or 120 s once a reply was seen. Busy SlowDNS (1,500 queries a
# second from the mobile operators' resolvers, 2026-12-07) filled the
# 65,536-entry table: "nf_conntrack: table full, dropping packet", and every
# customer's new connections were dropped with it (SSH, Xray, UDP Custom).
# Its flows keep 5 s instead: a resolver gives up on an answer long before,
# and the 5300 redirect, which needs tracking, still finds its flow. Not
# "notrack": the answers to 5300 would leave with port 53.
# Plain seconds: nftables before 1.0.9 (Debian 11/12, Ubuntu 20.04/22.04)
# takes only a number there, and "5s" failed the whole table. It is only
# tuning: apply() leaves it out when the rules do not load with it (an old
# nft or a kernel without conntrack timeouts), never the protection.
SD_CT_TIMEOUT="slowdns_dns"
CT_TUNE=1
slowdns_ct_timeout() {
  echo "  ct timeout ${SD_CT_TIMEOUT} {"
  echo "    protocol udp;"
  echo "    policy = { unreplied : 5, replied : 5 };"
  echo "  }"
}

# UDP Custom on every UDP port ("1-65535", as Potato shows it):
# udp-custom (udp-custom-setup) listens on one port and every other UDP
# port of this server is redirected to it. Left alone: its exclude list
# (EXCLUDE in udp/udp.conf, the same one it is started with), the ports
# other services here own (SlowDNS, OpenVPN UDP, DHCP, NTP, anything bound
# on a public address when the rules are applied) and loopback. Only a
# packet that opens a new flow is redirected, so the replies to this
# server's own UDP (DNS lookups, WARP) are not.
UDP_DIR=/usr/sbin/vpnauto/udp
udpcustom_redirect() {
  local p keep=() f q
  [[ -x "${UDP_DIR}/udp-server" && -f "${UDP_DIR}/config.json" ]] || return 0
  systemctl is-enabled --quiet udp-custom 2>/dev/null || return 0
  p=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*":\([0-9]\{1,5\}\)".*/\1/p' "${UDP_DIR}/config.json" | head -1)
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || return 0
  keep=(53 67 68 123 546 547 5300 "$p")
  for q in $(sed -n 's/^EXCLUDE=//p' "${UDP_DIR}/udp.conf" 2>/dev/null | tr ',' ' '); do
    [[ "$q" =~ ^[0-9]{1,5}$ ]] && keep+=("$q")
  done
  f=/usr/sbin/vpnauto/slowdns/slowdns.conf
  if [[ -f "$f" ]]; then
    for q in $(sed -n 's/^PORT2\{0,1\}=\([0-9]\{1,5\}\)$/\1/p' "$f"); do keep+=("$q"); done
  fi
  for f in /etc/openvpn/server/*.conf; do
    [[ -f "$f" ]] && grep -qE '^proto[[:space:]]+udp' "$f" || continue
    q=$(awk '$1=="port"{print $2; exit}' "$f")
    [[ "$q" =~ ^[0-9]+$ ]] && keep+=("$q")
  done
  # Bound on a public (not loopback) address right now.
  while read -r q; do
    [[ "$q" =~ ^[0-9]+$ ]] && keep+=("$q")
  done < <(ss -lunH 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|\[::ffff:127\.)' | sed 's/.*://')
  q=$(printf '%s\n' "${keep[@]}" | awk '$1>=1 && $1<=65535' | sort -nu | paste -sd, - | sed 's/,/, /g')
  echo "    iifname != \"lo\" udp dport != { ${q} } fib daddr type local redirect to :${p}"
}

# The numeric ids of the users allowed on PROXY_PORTS, comma-separated:
# HAProxy's (haproxy-cfg always writes "user haproxy") and Xray's. Not root
# (see PROXY_PORTS). Empty when neither exists: then nothing listens there.
proxy_uids() {
  local u ids=()
  for u in haproxy xray; do
    id -u "$u" >/dev/null 2>&1 && ids+=("$(id -u "$u")")
  done
  local IFS=,; echo "${ids[*]}"
}

ruleset() {
  local v4 v6 redir uids udp sdport
  uids=$(proxy_uids)
  sdport=$(slowdns_port)
  v4=$(api_allow 4 | paste -sd, -)
  v6=$(api_allow 6 | paste -sd, -)
  redir=$(slowdns_redirect)
  udp=$(udpcustom_redirect)
  # "table; delete table" first makes the reload one atomic transaction that
  # works whether or not the table already exists.
  echo "table inet ${TABLE}"
  echo "delete table inet ${TABLE}"
  echo "table inet ${TABLE} {"
  [[ -n "$sdport" ]] && (( CT_TUNE )) && slowdns_ct_timeout
  echo "  chain input {"
  echo "    type filter hook input priority filter - 10; policy accept;"
  # After the 5300 redirect, so both ports' flows are covered.
  [[ -n "$sdport" ]] && (( CT_TUNE )) && echo "    udp dport ${sdport} ct state new ct timeout set \"${SD_CT_TIMEOUT}\""
  echo "    iifname \"lo\" accept"
  [[ -n "$v4" ]] && echo "    tcp dport 8081 ip saddr { ${v4} } accept"
  [[ -n "$v6" ]] && echo "    tcp dport 8081 ip6 saddr { ${v6} } accept"
  echo "    tcp dport { ${LOCAL_TCP_PORTS} } drop"
  echo "  }"
  # Locally made connections (customer tunnels included) leave through lo.
  echo "  chain output {"
  echo "    type filter hook output priority filter - 10; policy accept;"
  echo "    oifname \"lo\" tcp dport ${API_PORT} reject with tcp reset"
  [[ -n "$uids" ]] && echo "    oifname \"lo\" tcp dport { ${PROXY_PORTS} } meta skuid != { ${uids} } reject with tcp reset"
  # Xray's customers reach the Internet only. Xray's own rule (geoip:private)
  # missed this server's public address (nginx :81, UDPGW, anything on
  # 0.0.0.0) and a name that resolves to a private address only when it is
  # dialled (DNS rebinding, cloud metadata at 169.254.169.254).
  local xuid; xuid=$(id -u xray 2>/dev/null)
  # DNS stays open: Xray resolves through the system's resolvers, which may
  # be local (127.0.0.53) or private (a cloud's 10.x/169.254.x one).
  if [[ "$xuid" =~ ^[0-9]+$ ]]; then
    echo "    meta skuid ${xuid} meta l4proto { tcp, udp } th dport 53 accept"
    echo "    meta skuid ${xuid} ct state new fib daddr type local reject"
    echo "    meta skuid ${xuid} ct state new ip daddr { ${PRIV4} } reject"
    echo "    meta skuid ${xuid} ct state new ip6 daddr { ${PRIV6} } reject"
  fi
  # SSH customers the same way, but this server stays open to them (UDPGW,
  # its own ports): an OpenSSH session forwards as the customer's own uid,
  # group "users". Dropbear and udp-custom run as root: their units get
  # the same limit (egress_dropins).
  echo "    meta skuid 1000-59999 meta skgid 100 meta l4proto { tcp, udp } th dport 53 accept"
  echo "    meta skuid 1000-59999 meta skgid 100 ct state new fib daddr type != local ip daddr { ${PRIV4} } reject"
  echo "    meta skuid 1000-59999 meta skgid 100 ct state new fib daddr type != local ip6 daddr { ${PRIV6} } reject"
  echo "  }"
  if [[ -n "$redir$udp" ]]; then
    echo "  chain prerouting {"
    echo "    type nat hook prerouting priority dstnat; policy accept;"
    [[ -n "$redir" ]] && echo "$redir"
    [[ -n "$udp" ]] && echo "$udp"
    echo "  }"
  fi
  echo "}"
}

apply() {
  have_nft || { err "nft not found (apt-get install nftables)."; return 1; }
  local tmp; tmp=$(mktemp)
  ruleset >"$tmp"
  if ! nft -c -f "$tmp" 2>/dev/null && [[ -n "$(slowdns_port)" ]]; then
    CT_TUNE=0; ruleset >"$tmp"
    nft -c -f "$tmp" 2>/dev/null \
      && warn "SlowDNS's short conntrack timeout is not supported here; the rules are applied without it."
  fi
  if ! nft -c -f "$tmp" 2>/dev/null; then
    err "Rules failed validation; nothing was changed:"
    nft -c -f "$tmp" 2>&1 | head -5 | sed 's/^/    /'
    rm -f "$tmp"; return 1
  fi
  nft -f "$tmp"; local rc=$?
  rm -f "$tmp"
  dns_open
  return $rc
}

flush() { have_nft && nft delete table inet "$TABLE" 2>/dev/null; return 0; }

# ---- SlowDNS's ports in a firewall that blocks them ----
DNS_TAG="vpnauto-dns"
# What dns_open added to ufw and firewalld (their rules outlive a reboot
# and cannot all carry a tag), so uninstall removes only those.
DNS_STATE="/usr/sbin/vpnauto/net-guard.dns-open"
# udp 53 and 5300, and SlowDNS's own PORT/PORT2 when set otherwise.
dns_ports() {
  local f=/usr/sbin/vpnauto/slowdns/slowdns.conf q
  { echo 53; echo 5300
    [[ -f "$f" ]] && sed -n 's/^PORT2\{0,1\}=\([0-9]\{1,5\}\)$/\1/p' "$f"
  } | while read -r q; do (( q >= 1 && q <= 65535 )) && echo "$q"; done | sort -nu
}
dns_state_add() {
  grep -qxF "$1" "$DNS_STATE" 2>/dev/null && return 0
  ( umask 077; echo "$1" >>"$DNS_STATE" )
}
# Adds accept rules only where a firewall would drop the ports; prints what
# it opened. Never fails apply().
dns_open() {
  local ports q t fam tbl ch done_ufw=0 opened=()
  mapfile -t ports < <(dns_ports)
  (( ${#ports[@]} )) || return 0
  # ufw (Ubuntu): it owns the iptables INPUT chain while active.
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    done_ufw=1
    for q in "${ports[@]}"; do
      ufw status 2>/dev/null | grep -qE "^${q}/udp[[:space:]]+ALLOW" && continue
      ufw allow "${q}/udp" comment "$DNS_TAG" >/dev/null 2>&1 \
        && { dns_state_add "ufw ${q}/udp"; opened+=("ufw ${q}/udp"); }
    done
  fi
  # firewalld (its own nftables table): runtime and permanent.
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    for q in "${ports[@]}"; do
      firewall-cmd --query-port="${q}/udp" >/dev/null 2>&1 && continue
      firewall-cmd --add-port="${q}/udp" >/dev/null 2>&1 \
        && firewall-cmd --permanent --add-port="${q}/udp" >/dev/null 2>&1
      dns_state_add "firewalld ${q}/udp"; opened+=("firewalld ${q}/udp")
    done
  fi
  # iptables (legacy or iptables-nft): an INPUT policy DROP, or a DROP or
  # REJECT rule in INPUT (some cloud images end INPUT with a REJECT).
  # Not kept by iptables itself: net-guard.service puts it back each boot.
  if (( ! done_ufw )); then
    for t in iptables ip6tables; do
      command -v "$t" >/dev/null 2>&1 || continue
      "$t" -w -S INPUT 2>/dev/null | grep -qE '^-P INPUT DROP|-j (DROP|REJECT)' || continue
      for q in "${ports[@]}"; do
        "$t" -w -C INPUT -p udp --dport "$q" -m comment --comment "$DNS_TAG" -j ACCEPT 2>/dev/null && continue
        "$t" -w -I INPUT -p udp --dport "$q" -m comment --comment "$DNS_TAG" -j ACCEPT 2>/dev/null \
          && opened+=("${t} ${q}/udp")
      done
    done
  fi
  # Native nftables (e.g. /etc/nftables.conf): an input chain with policy
  # drop, other than our own tables, fail2ban's, firewalld's and the ones
  # iptables-nft manages (handled above).
  if have_nft && command -v jq >/dev/null 2>&1; then
    while read -r fam tbl ch; do
      [[ "$fam" =~ ^(ip|ip6|inet)$ && "$tbl" =~ ^[A-Za-z0-9_.-]+$ && "$ch" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
      case "$tbl" in "$TABLE"|vpnauto_ovpn|f2b-table|firewalld) continue ;; esac
      [[ "$fam" != inet && "$tbl" =~ ^(filter|nat|mangle|raw|security)$ ]] && continue
      nft list chain "$fam" "$tbl" "$ch" 2>/dev/null | grep -qF "comment \"${DNS_TAG}\"" && continue
      nft insert rule "$fam" "$tbl" "$ch" udp dport "{ $(paste -sd, - <<<"$(printf '%s\n' "${ports[@]}")") }" \
          accept comment "\"${DNS_TAG}\"" 2>/dev/null \
        && opened+=("nft ${fam} ${tbl} ${ch}")
    done < <(nft -j list chains 2>/dev/null | jq -r '.nftables[] | .chain // empty
               | select(.hook == "input" and .type == "filter" and .policy == "drop")
               | "\(.family) \(.table) \(.name)"' 2>/dev/null)
  fi
  (( ${#opened[@]} )) && info "SlowDNS ports opened in the firewall: ${opened[*]}"
  return 0
}

# uninstall: the accept rules dns_open added, nothing else.
dns_close() {
  local t line kind spec fam tbl ch h
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    "$t" -w -S INPUT 2>/dev/null | grep -F -- "--comment ${DNS_TAG} " | sed 's/^-A /-D /' \
      | while read -r line; do
          # shellcheck disable=SC2086 # one rule, split into its arguments
          "$t" -w $line 2>/dev/null
        done
  done
  if have_nft && command -v jq >/dev/null 2>&1; then
    nft -j list ruleset 2>/dev/null | jq -r --arg c "$DNS_TAG" '.nftables[] | .rule // empty
        | select(.comment == $c) | "\(.family) \(.table) \(.chain) \(.handle)"' 2>/dev/null \
      | while read -r fam tbl ch h; do
          [[ "$h" =~ ^[0-9]+$ ]] && nft delete rule "$fam" "$tbl" "$ch" handle "$h" 2>/dev/null
        done
  fi
  if [[ -f "$DNS_STATE" ]]; then
    while read -r kind spec; do
      [[ "$spec" =~ ^[0-9]{1,5}/udp$ ]] || continue
      case "$kind" in
        ufw)       command -v ufw >/dev/null 2>&1 && ufw delete allow "$spec" >/dev/null 2>&1 ;;
        firewalld) command -v firewall-cmd >/dev/null 2>&1 && {
                     firewall-cmd --remove-port="$spec" >/dev/null 2>&1
                     firewall-cmd --permanent --remove-port="$spec" >/dev/null 2>&1; } ;;
      esac
    done <"$DNS_STATE"
    rm -f "$DNS_STATE"
  fi
  return 0
}

# Dropbear (SSH, SSH-WS, SSL, SlowDNS), udp-custom, BadVPN UDPGW and the WS
# engine (its own UDPGW on 7300) run as root, so the output rules above
# cannot tell their customers' traffic apart: systemd keeps those services off the private networks and the
# metadata address instead, except this server's own addresses and its
# resolvers.
# Written again by every update (addresses may change); the daemon-reload
# applies it to the running services at once, without a restart, so
# connected customers stay connected.
egress_dropins() {
  local u d f allow="" a new changed=0
  for a in $( { ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'
                awk '$1 == "nameserver" {print $2}' /etc/resolv.conf 2>/dev/null; } | sort -u ); do
    [[ "$a" =~ ^[0-9a-fA-F.:]+$ ]] && allow+=" ${a}"
  done
  for u in dropbear udp-custom badvpn@ ssh-ws; do
    [[ -f "/etc/systemd/system/${u}.service" ]] || continue
    d="/etc/systemd/system/${u}.service.d"; f="${d}/90-vpnauto-egress.conf"
    new=$(printf '%s\n' "# vpnauto (net-guard): customers reach the Internet and this server," \
            "# not the provider's private networks or a cloud's metadata address." \
            "[Service]" "IPAddressDeny=${PRIV4//,/} ${PRIV6//,/}" "IPAddressAllow=127.0.0.0/8 ::1/128${allow}")
    [[ -f "$f" && "$(cat "$f")" == "$new" ]] && continue
    mkdir -p "$d" && printf '%s\n' "$new" >"$f" && chmod 644 "$f" && changed=1
  done
  (( changed )) && systemctl daemon-reload
  return 0
}

install_unit() {
  # nftables.service runs "flush ruleset" on start, reload and stop, which
  # would remove this table too: put the rules back after each of them.
  mkdir -p "${NFT_DROPIN%/*}"
  cat >"$NFT_DROPIN" <<EOF
# vpnauto: nftables.conf flushes every table; restore net-guard.
[Service]
ExecStartPost=-${SELF}
ExecReload=-${SELF}
ExecStopPost=-${SELF}
EOF
  cat >"$UNIT" <<EOF
[Unit]
Description=vpnauto: keep the API (8081) closed and UDPGW (7100-7600) local
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF}
ExecStop=${SELF} flush

[Install]
WantedBy=multi-user.target
EOF
  # net-guard.service runs before the network is up, when nothing has bound
  # its UDP port yet, so udpcustom_redirect's "bound on a public address"
  # is empty at boot: a UDP service of the operator's own (Tailscale, a
  # second ZiVPN...) was sent to udp-custom after every reboot until the
  # next update. Applied once more 90 s after boot, with the services up
  # (one atomic replace, as below); not when net-guard was stopped.
  cat >"$BOOT_UNIT" <<EOF
[Unit]
Description=vpnauto: apply net-guard again once the services are up
After=net-guard.service

[Service]
Type=oneshot
# Skipped, not failed, while net-guard is stopped ("systemctl stop" flushes).
ExecCondition=/bin/systemctl is-active --quiet net-guard.service
ExecStart=${SELF}
EOF
  cat >"$BOOT_TIMER" <<EOF
[Unit]
Description=vpnauto: apply net-guard again 90 s after boot

[Timer]
OnBootSec=90s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  egress_dropins
  systemctl enable net-guard.service >/dev/null 2>&1
  # Enabled only: it runs from the next boot (the rules are applied below).
  systemctl enable net-guard-boot.timer >/dev/null 2>&1
  # Already running: the rules are replaced in one transaction (apply). A
  # restart ran ExecStop (flush) first, so a rule set nft then refused left
  # the server with no guard at all, and even a good one left a gap.
  if systemctl is-active --quiet net-guard.service; then
    apply
  else
    systemctl start net-guard.service
  fi
}

case "${1:-apply}" in
  apply)     apply ;;
  flush)     flush ;;
  status)    have_nft && nft list table inet "$TABLE" 2>/dev/null || echo "net-guard: no rules loaded" ;;
  check)     have_nft || { err "nft not found."; exit 1; }
             tmp=$(mktemp); ruleset | tee "$tmp"; nft -c -f "$tmp"; rc=$?; rm -f "$tmp"; exit $rc ;;
  install)   if install_unit && systemctl is-active --quiet net-guard.service; then
               ok "net-guard active: API 8081 closed, UDPGW 7100-7600 reachable from this server only."
             else
               err "net-guard did not start: journalctl -u net-guard -n 20"; exit 1
             fi ;;
  uninstall) systemctl disable --now net-guard-boot.timer >/dev/null 2>&1
             systemctl disable --now net-guard.service >/dev/null 2>&1; flush; dns_close
             rm -f "$UNIT" "$BOOT_UNIT" "$BOOT_TIMER" "$NFT_DROPIN" /etc/systemd/system/{dropbear,udp-custom,badvpn@,ssh-ws}.service.d/90-vpnauto-egress.conf
             rmdir "${NFT_DROPIN%/*}" /etc/systemd/system/{dropbear,udp-custom,badvpn@,ssh-ws}.service.d 2>/dev/null
             systemctl daemon-reload ;;
  *) echo "usage: net-guard [apply|status|flush|install|uninstall]"; exit 2 ;;
esac
