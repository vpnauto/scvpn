#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: UDP Custom on every UDP port, as on Potato Tunneling:
#              udp-custom by ePro Dev. Team (HTTP Custom's UDP mode)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: udp-custom-setup install     download (pinned sha256), config, unit,
#                                     start
#        udp-custom-setup refresh     rewrite the exclude list and the unit;
#                                     restart only when one of them changed
#        udp-custom-setup status
#        udp-custom-setup reauth      restart udp-custom when an account was
#                                     locked, deleted or expired since its
#                                     last start (timer, daily 03:30)
#        udp-custom-setup uninstall
#
# Customers log in with their SSH account ("host:1-65535@user:pass" in HTTP
# Custom). udp-custom checks the server's own accounts, so a locked
# (usermod -L) or deleted SSH account stops working there with nothing to
# sync. It listens on one port (36712) and itself sends every other UDP
# port of eth0 there with iptables NAT rules, except its -exclude list
# (EXCLUDE in udp.conf), as on Potato (its udp-server runs
# "server -exclude 7100,7200,..."). net-guard does the same on every
# interface, minus whatever is bound on a public address, so UDP Custom
# keeps working even when the binary's own rules are missing.
#
# The binary is closed source (http-custom/udp-custom on GitHub, amd64
# only) and runs as root: it reads /etc/shadow. Its checksum is pinned
# (asset_sha256 in lib/common.sh); the unit leaves it only the network
# capabilities and keeps /usr and /etc read-only but for its own folder.
# A restart drops the UDP customers for a moment: nothing here restarts it
# unless its unit or its exclude list changed, or (reauth) an account was
# ended since its last start.
#
# udp-custom checks an account only when an app connects, and cannot end
# one user's session: a locked, deleted or expired account kept a session
# it already had until the app reconnected. acc_ssh_kick (lib/account.sh)
# notes such an account in /run/vpnauto/udp-reauth; the reauth timer
# restarts udp-custom at 03:30 when the list holds one ended after the
# last start. Every UDP customer drops for about two seconds and HTTP
# Custom reconnects; the ended account does not get back in. Days without
# such an account have no restart.
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh

UDP_DIR=/usr/sbin/vpnauto/udp
BIN="${UDP_DIR}/udp-server"
CONF="${UDP_DIR}/config.json"
ENVF="${UDP_DIR}/udp.conf"
SVC=udp-custom
UNIT="/etc/systemd/system/${SVC}.service"
RA_NAME=udp-custom-reauth
RA_SVC="/etc/systemd/system/${RA_NAME}.service"
RA_TIMER="/etc/systemd/system/${RA_NAME}.timer"
RA_LIST=/run/vpnauto/udp-reauth
RA_TIME="03:30"
# Written by "uninstall", removed by "install": while it exists, menu-update
# does not install UDP Custom again (an operator who removed it to run a UDP
# service of their own got it back with the next update).
REMOVED=/usr/sbin/vpnauto/udp-custom.removed
PORT=36712
ASSET=udp-custom-linux-amd64
# The upstream commit the checksum was taken from (2023-09-29, still the
# newest on 2026-12-07).
URL="https://raw.githubusercontent.com/http-custom/udp-custom/fcf839259e623af001cfa85fe1e1e343c58df264/bin/${ASSET}"
# Potato's list (BadVPN, OpenVPN UDP, DNS and SlowDNS, the SSH
# ports...) plus DHCP and NTP, which this server's own clients use.
BASE_EXCLUDE="7100 7200 7300 7400 7500 7600 25000 8488 5355 53 5300 443 80 69 444 22 2222 143 1194 55 808 10000 67 68 123 546 547"

require_root

supported() { [[ "$(uname -m)" == x86_64 ]]; }
installed() { [[ -f "$UNIT" && -x "$BIN" ]]; }

# BASE_EXCLUDE, SlowDNS's ports, the new UDP protocols' ports and every
# OpenVPN UDP port, comma-separated.
exclude_list() {
  local f q out=()
  read -ra out <<<"$BASE_EXCLUDE"
  f=/usr/sbin/vpnauto/slowdns/slowdns.conf
  if [[ -f "$f" ]]; then
    for q in $(sed -n 's/^PORT2\{0,1\}=\([0-9]\{1,5\}\)$/\1/p' "$f"); do out+=("$q"); done
  fi
  # ZiVPN's UDP port (5667), and those of WireGuard, L2TP/IPsec and
  # Hysteria2 (taken out 2026-12-09; their ports stay out, so the list,
  # and UDP Custom with it, did not change and restart for that).
  out+=(51820 500 4500 1701 5667)
  for f in /etc/openvpn/server/*.conf; do
    [[ -f "$f" ]] && grep -qE '^proto[[:space:]]+udp' "$f" || continue
    q=$(awk '$1 == "port" {print $2; exit}' "$f")
    [[ "$q" =~ ^[0-9]+$ ]] && out+=("$q")
  done
  printf '%s\n' "${out[@]}" | awk -v p="$PORT" '$1 ~ /^[0-9]+$/ && $1 >= 1 && $1 <= 65535 && $1 != p' \
    | sort -nu | paste -sd, -
}

unit_text() {
  cat <<EOF
[Unit]
Description=UDP Custom (udp-custom by ePro Dev. Team) on every UDP port
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
WorkingDirectory=${UDP_DIR}
EnvironmentFile=${ENVF}
# udp-custom leaves its NAT rules behind when it stops; with an older
# exclude list they would keep sending L2TP, WireGuard... ports to it.
ExecStartPre=-/usr/sbin/udp-custom-setup drop-nat
ExecStart=${BIN} server -exclude \${EXCLUDE}
# Also when it stops: turned off, its rules kept sending a port moved
# later (WireGuard, Hysteria...) to the stopped udp-custom until a reboot.
ExecStopPost=-/usr/sbin/udp-custom-setup drop-nat
Restart=always
RestartSec=2
LimitNOFILE=1048576
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true
ProtectSystem=full
ReadWritePaths=${UDP_DIR}
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
}

config_text() {
  cat <<EOF
{
  "listen": ":${PORT}",
  "stream_buffer": 33554432,
  "receive_buffer": 83886080,
  "auth": {
    "mode": "passwords"
  }
}
EOF
}

fetch() {
  local tmp
  tmp=$(mktemp "${UDP_DIR}/.udp-server.XXXXXX") || return 1
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "$tmp" "$URL"; then
    rm -f "$tmp"; err "Download failed: ${URL}"; return 1
  fi
  if ! asset_ok "$tmp" "$ASSET"; then
    rm -f "$tmp"; err "The downloaded udp-custom does not have the pinned checksum; not installed."; return 1
  fi
  chmod 755 "$tmp" && mv -f "$tmp" "$BIN"
}

# Write FILE from stdin when it differs; true when it changed.
put() {
  local f="$1" mode="$2" new
  new=$(cat)
  [[ -f "$f" && "$(cat "$f")" == "$new" ]] && return 1
  ( umask 022; printf '%s\n' "$new" >"${f}.tmp" ) && chmod "$mode" "${f}.tmp" && mv -f "${f}.tmp" "$f"
  return 0
}

# The reauth timer and its service. Not part of write_files: a change here
# never restarts udp-custom.
reauth_units() {
  local ch=0
  put "$RA_SVC" 644 <<EOF && ch=1
[Unit]
Description=Restart UDP Custom when an account was ended since its last start
After=${SVC}.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/udp-custom-setup reauth
EOF
  put "$RA_TIMER" 644 <<EOF && ch=1
[Unit]
Description=Daily UDP Custom re-login of ended accounts (${RA_TIME})

[Timer]
OnCalendar=*-*-* ${RA_TIME}:00
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
  (( ch )) && systemctl daemon-reload
  systemctl is-enabled --quiet "${RA_NAME}.timer" 2>/dev/null && systemctl is-active --quiet "${RA_NAME}.timer" \
    || systemctl enable --now --quiet "${RA_NAME}.timer" 2>/dev/null
  return 0
}

# Restart udp-custom when RA_LIST names an account ended after its last
# start. A restart since then (reboot, refresh) already ended those
# sessions: the list is just cleared. The list is moved aside first, so an
# account noted while this runs waits for the next day.
do_reauth() {
  [[ -s "$RA_LIST" ]] || return 0
  if ! installed || ! systemctl is-active --quiet "$SVC"; then
    rm -f "$RA_LIST"; return 0
  fi
  local since users n run="${RA_LIST}.run"
  mv -f "$RA_LIST" "$run" || return 1
  since=$(date -d "$(systemctl show "$SVC" -p ActiveEnterTimestamp --value)" +%s 2>/dev/null) || since=0
  # Only accounts still ended now: gone (deleted, expired) or locked. One
  # unlocked again since (a Limit IP lock that ran out, a renew) or kicked
  # without being ended needs no restart.
  users=$(awk -v s="$since" '$1 ~ /^[0-9]+$/ && $1 >= s && $2 != "" {print $2}' "$run" | sort -u \
    | while read -r u; do
        valid_username "$u" || continue
        if ! id "$u" &>/dev/null || [[ "$(passwd -S "$u" 2>/dev/null | awk '{print $2}')" == L ]]; then
          echo "$u"
        fi
      done)
  rm -f "$run"
  if [[ -z "$users" ]]; then
    echo "UDP Custom: no account to end (restarted since, or active again); nothing to do."; return 0
  fi
  n=$(wc -l <<<"$users")
  systemctl restart "$SVC" 2>/dev/null
  sleep 2
  if systemctl is-active --quiet "$SVC"; then
    echo "UDP Custom restarted to end ${n} account(s): $(paste -sd' ' <<<"$users")"
  else
    err "udp-custom did not come back after the restart: journalctl -u ${SVC} -n 30"; return 1
  fi
}

# Exclude list and unit; prints "changed" when either changed.
# write_files: prints "changed" when the exclude list changed (udp-custom
# must restart to use it), "unit" when only the unit did (a daemon-reload
# is enough: the stop/start lines apply from the next stop or start, and
# nobody is disconnected).
write_files() {
  local ch=0 cu=0
  put "$ENVF" 644 <<<"EXCLUDE=$(exclude_list)" && ch=1
  unit_text | put "$UNIT" 644 && cu=1
  if (( ch )); then echo changed; elif (( cu )); then echo unit; fi
  return 0
}

do_install() {
  supported || { warn "UDP Custom skipped: udp-custom is built for amd64 only (this is $(uname -m))."; return 0; }
  # Asked for again: later updates keep it (and retry a failed install).
  rm -f "$REMOVED"
  command -v curl >/dev/null 2>&1 || { err "curl is needed."; return 1; }
  mkdir -p "$UDP_DIR"; chmod 755 "$UDP_DIR"
  # The download first: when it fails, nothing has changed.
  if [[ ! -x "$BIN" ]] || ! asset_ok "$BIN" "$ASSET"; then
    info "Downloading udp-custom (ePro Dev. Team)..."
    fetch || return 1
  fi
  [[ -f "$CONF" ]] || config_text | put "$CONF" 644
  write_files >/dev/null
  systemctl daemon-reload
  systemctl enable --quiet "$SVC" 2>/dev/null
  systemctl restart "$SVC" 2>/dev/null
  reauth_units
  # net-guard's redirect of every UDP port follows the new service.
  [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard install >/dev/null 2>&1
  sleep 1
  if systemctl is-active --quiet "$SVC"; then
    ok "UDP Custom (udp-custom) running on udp/${PORT}; every other UDP port is sent to it."
  else
    err "udp-custom did not start: journalctl -u ${SVC} -n 30"; return 1
  fi
}

do_refresh() {
  installed || return 0
  reauth_units
  local w; w=$(write_files)
  [[ -n "$w" ]] && systemctl daemon-reload
  local rc=0
  if [[ "$w" == changed ]]; then
    if systemctl is-enabled --quiet "$SVC" 2>/dev/null; then
      systemctl restart "$SVC" 2>/dev/null
      # The restart is the one thing here that can leave UDP Custom down:
      # said so (exit 1, menu-update retries and warns), not hidden.
      sleep 1
      systemctl is-active --quiet "$SVC" \
        || { err "udp-custom did not come back after the restart: journalctl -u ${SVC} -n 30"; rc=1; }
    fi
    [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard install >/dev/null 2>&1
  fi
  # Turned off: no rule of its may stay (one stopped before ExecStopPost
  # existed left them until a reboot).
  systemctl is-enabled --quiet "$SVC" 2>/dev/null || drop_nat
  return "$rc"
}

do_status() {
  if ! installed; then echo " UDP Custom : not installed"; return 0; fi
  printf ' %-11s: %s\n' "UDP Custom" "$(systemctl is-active "$SVC" 2>/dev/null) ($(systemctl is-enabled "$SVC" 2>/dev/null))"
  printf ' %-11s: %s\n' "Port" "1-65535 (udp-custom on ${PORT})"
  printf ' %-11s: %s\n' "Excluded" "$(sed -n 's/^EXCLUDE=//p' "$ENVF" 2>/dev/null)"
  if asset_ok "$BIN" "$ASSET"; then printf ' %-11s: %s\n' "Binary" "checksum OK"
  else printf ' %-11s: %s\n' "Binary" "checksum differs (run: udp-custom-setup install)"; fi
  printf ' %-11s: %s\n' "Reauth" "daily ${RA_TIME} ($(systemctl is-active "${RA_NAME}.timer" 2>/dev/null)), $( [[ -s "$RA_LIST" ]] && awk '{print $2}' "$RA_LIST" | sort -u | wc -l || echo 0) ended account(s) waiting"
}

# udp-custom adds its own iptables rules (NAT: every UDP port of eth0 but
# -exclude, to :36712; filter: accept udp/36712) and keeps them in step
# while it runs; they may stay behind when it stops, sending UDP to a port
# nothing listens on.
drop_nat() {
  local t r
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    { "$t" -w -t nat -S PREROUTING 2>/dev/null | grep -- "--to-destination :${PORT}\$" | sed 's/^-A /-t nat -D /'
      "$t" -w -S INPUT 2>/dev/null | grep -- "^-A INPUT -p udp -m udp --dport ${PORT} -j ACCEPT\$" | sed 's/^-A /-D /'
    } | while read -r r; do
          # shellcheck disable=SC2086 # one rule, split into its arguments
          "$t" -w $r 2>/dev/null
        done
  done
}

do_uninstall() {
  systemctl disable --now --quiet "${RA_NAME}.timer" 2>/dev/null
  systemctl disable --now --quiet "$SVC" 2>/dev/null
  drop_nat
  rm -f "$UNIT" "$BIN" "$CONF" "$ENVF" "$RA_SVC" "$RA_TIMER" "$RA_LIST"
  systemctl daemon-reload
  [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard install >/dev/null 2>&1
  # Not put back by the next update (see REMOVED); "install" brings it back.
  [[ -d "${REMOVED%/*}" ]] && : >"$REMOVED"
  ok "UDP Custom removed."
}

case "${1:-}" in
  install)   do_install ;;
  refresh)   do_refresh ;;
  status)    do_status ;;
  reauth)    do_reauth ;;
  drop-nat)  drop_nat ;;
  uninstall) do_uninstall ;;
  *) echo "Usage: udp-custom-setup install|refresh|status|reauth|drop-nat|uninstall"; exit 2 ;;
esac
