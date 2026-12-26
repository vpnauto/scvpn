#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: The SlowDNS server: ePro Dev Team's (HTTP Custom) on amd64,
#              upstream dnstt on arm64; its binary, keys and unit
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: slowdns-setup binary    install the pinned server for this machine
#                                (kept as dnstt-server.prev before a swap)
#        slowdns-setup keys      make the key pair when there is none
#        slowdns-setup unit      write the unit (daemon-reload, net-guard)
#        slowdns-setup upgrade   binary + unit + forward on a server with
#                                SlowDNS set up (after haproxy-cfg); restarts
#                                a running SlowDNS once, only when one of
#                                them changed, and puts all back when it
#                                does not stay up. That same upgrade is not
#                                tried again until this script changes
#                                (each try cut SlowDNS customers twice);
#                                "upgrade --retry" tries it anyway
#        slowdns-setup rollback  the previous binary and unit back
#        slowdns-setup forward [--no-restart]
#                                SSH mode (Dropbear 109) moved to HAProxy's
#                                dns_mux once it listens, so VMess, VLESS
#                                and Trojan ride on SlowDNS too; a running
#                                SlowDNS restarts, and goes back to 109
#                                when it does not stay up
#        slowdns-setup status
#
# HTTP Custom 8.x stays at "DNSTT connecting" against upstream dnstt; ePro's
# server (bin/epro/README.md) answers it and still takes dnstt's command
# line and key files, so keys, nameserver and slowdns.conf stay as they
# are. It is closed source: the unit runs it as a throwaway user
# (DynamicUser) that cannot read the panel's files, gives it the private
# key as a credential (%d/server.key) and leaves it only CAP_NET_BIND_SERVICE.
# Keys are made with openssl (X25519, the same raw 32-byte hex dnstt uses),
# never by the closed binary as root.
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh

SD_DIR=/usr/sbin/vpnauto/slowdns
SD_BIN=/usr/sbin/dnstt-server
SD_KEY="${SD_DIR}/server.key"
SD_PUB="${SD_DIR}/server.pub"
SD_CONF="${SD_DIR}/slowdns.conf"
SD_UNIT=/etc/systemd/system/slowdns.service
SD_FWD_SSH="127.0.0.1:109"      # Dropbear (SSH alone)
SD_FWD_MUX="127.0.0.1:10022"    # HAProxy dns_mux: SSH and Xray (haproxy-cfg)
REPO_RAW="https://raw.githubusercontent.com/vpnauto/scvpn/main"
BIN_CHANGED=0 UNIT_CHANGED=0 FWD_CHANGED=0

# "asset-name path-in-the-repository" for this machine.
sd_asset() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "slowdns-epro-linux-amd64 bin/epro/slowdns-linux-amd64" ;;
    aarch64|arm64) echo "dnstt-server-linux-arm64 bin/dnstt/dnstt-server-linux-arm64" ;;
    *) return 1 ;;
  esac
}

# The pinned server, from a checkout when one has it, else from the
# repository. Nothing that misses the checksum is installed.
sd_binary() {
  local a name rel d src="" tmp
  a=$(sd_asset) || { err "Unsupported architecture: $(uname -m) (need x86_64 or aarch64)."; return 1; }
  read -r name rel <<<"$a"
  [[ -x "$SD_BIN" ]] && asset_ok "$SD_BIN" "$name" && return 0
  for d in "${SLOWDNS_SRC:-}" "$(dirname "$(readlink -f "$0")")/../.." /root/scvpn /root/script-v1; do   # the last: the name before the rename
    [[ -n "$d" && -f "${d}/${rel}" ]] && asset_ok "${d}/${rel}" "$name" && { src="${d}/${rel}"; break; }
  done
  tmp=$(mktemp /usr/sbin/.dnstt-server.XXXXXX) || { err "Cannot write to /usr/sbin."; return 1; }
  if [[ -n "$src" ]]; then
    cp -f "$src" "$tmp"
  else
    info "Downloading the SlowDNS server (${name})..."
    if ! curl -fsSL --connect-timeout 15 --max-time 300 -o "$tmp" "${REPO_RAW}/${rel}"; then
      rm -f "$tmp"; err "Download failed: ${REPO_RAW}/${rel}"; return 1
    fi
  fi
  if ! asset_ok "$tmp" "$name"; then
    rm -f "$tmp"; err "${name}: not the known checksum; not installed."; return 1
  fi
  chmod 0755 "$tmp"
  [[ -f "$SD_BIN" ]] && cp -fp "$SD_BIN" "${SD_BIN}.prev"
  mv -f "$tmp" "$SD_BIN"
  BIN_CHANGED=1
  ok "SlowDNS server installed: ${name}."
}

# X25519 key pair as dnstt stores it: 64 hex digits each. The last 32
# bytes of the PKCS#8 / SubjectPublicKeyInfo DER are the raw keys.
sd_keys() {
  local tmp priv pub old
  [[ -s "$SD_KEY" && -s "$SD_PUB" ]] && return 0
  mkdir -p "$SD_DIR"; chmod 755 "$SD_DIR"
  tmp=$(mktemp -d) || return 1
  old=""
  [[ -s "$SD_KEY" ]] && old=$(tr -d ' \r\n' <"$SD_KEY")
  if [[ "$old" =~ ^[0-9a-f]{64}$ ]]; then
    # Only the public key is missing: derive it. A new pair would change
    # the PUB Key every SlowDNS client has.
    printf "$(printf '302e020100300506032b656e04220420%s' "$old" | sed 's/../\\x&/g')" >"${tmp}/k.der"
    if openssl pkey -inform DER -in "${tmp}/k.der" -pubout -outform DER -out "${tmp}/p.der" 2>/dev/null; then
      pub=$(tail -c 32 "${tmp}/p.der" | od -An -tx1 -v | tr -d ' \n')
    fi
    rm -rf "$tmp"
    [[ "$pub" =~ ^[0-9a-f]{64}$ ]] || { err "The SlowDNS public key could not be made from ${SD_KEY}."; return 1; }
    printf '%s\n' "$pub" >"$SD_PUB"; chmod 644 "$SD_PUB"
    ok "SlowDNS public key made from the existing private key."
    return 0
  fi
  if openssl genpkey -algorithm X25519 -outform DER -out "${tmp}/k.der" 2>/dev/null \
     && openssl pkey -inform DER -in "${tmp}/k.der" -pubout -outform DER -out "${tmp}/p.der" 2>/dev/null; then
    priv=$(tail -c 32 "${tmp}/k.der" | od -An -tx1 -v | tr -d ' \n')
    pub=$(tail -c 32 "${tmp}/p.der" | od -An -tx1 -v | tr -d ' \n')
  fi
  rm -rf "$tmp"
  if [[ ! "$priv" =~ ^[0-9a-f]{64}$ || ! "$pub" =~ ^[0-9a-f]{64}$ ]]; then
    err "Key generation failed."; return 1
  fi
  ( umask 077; printf '%s\n' "$priv" >"$SD_KEY" )
  printf '%s\n' "$pub" >"$SD_PUB"; chmod 644 "$SD_PUB"
  ok "SlowDNS key pair made."
}

# systemd's major version (SD_SYSTEMD_VERSION overrides it, for tests).
sd_systemd_version() {
  local v
  v=${SD_SYSTEMD_VERSION:-$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2}')}
  v=${v%%[!0-9]*}
  echo "${v:-0}"
}

# How the private key reaches the sandboxed server. %d needs systemd 251
# and LoadCredential= 247: an unknown specifier makes systemd refuse the
# whole ExecStart (Debian 11 and Ubuntu 22.04 ship 247 and 249). There the
# shell reads $CREDENTIALS_DIRECTORY instead; without LoadCredential=
# (Ubuntu 20.04, systemd 245) root copies the key into the runtime
# directory, which belongs to the dynamic user, before the server starts.
sd_unit_key_lines() {
  local v
  v=$(sd_systemd_version)
  if (( v >= 251 )); then
    cat <<'EOF'
LoadCredential=server.key:/usr/sbin/vpnauto/slowdns/server.key
ExecStart=/usr/sbin/dnstt-server -udp :${PORT} -privkey-file %d/server.key ${NSDOMAIN} ${FORWARD}
EOF
  elif (( v >= 247 )); then
    cat <<'EOF'
LoadCredential=server.key:/usr/sbin/vpnauto/slowdns/server.key
ExecStart=/bin/sh -c 'exec /usr/sbin/dnstt-server -udp ":$${PORT}" -privkey-file "$${CREDENTIALS_DIRECTORY}/server.key" "$${NSDOMAIN}" "$${FORWARD}"'
EOF
  else
    cat <<'EOF'
RuntimeDirectory=slowdns
RuntimeDirectoryMode=0700
ExecStartPre=+/bin/sh -c 'install -m 0400 -o "$$(stat -c %%u /run/slowdns)" /usr/sbin/vpnauto/slowdns/server.key /run/slowdns/server.key'
ExecStart=/usr/sbin/dnstt-server -udp :${PORT} -privkey-file /run/slowdns/server.key ${NSDOMAIN} ${FORWARD}
EOF
  fi
}

sd_unit_text() {
  cat <<'EOF'
[Unit]
Description=SlowDNS (DNSTT) DNS Tunneling Server
Documentation=https://github.com/vpnauto/scvpn/blob/main/bin/epro/README.md
After=network-online.target dropbear.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
EnvironmentFile=/usr/sbin/vpnauto/slowdns/slowdns.conf
# The server may be closed source (ePro's): a throwaway user that cannot
# read the panel's files, the private key handed over as a credential, and
# no privilege but binding udp/53.
DynamicUser=yes
EOF
  sd_unit_key_lines
  cat <<'EOF'
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
UMask=0077
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

# Written only when it differs (the previous one kept as .prev). The
# server binds PORT only (it keeps just the last -udp); net-guard sends
# PORT2 to it.
sd_unit() {
  local tmp
  tmp=$(mktemp "${SD_UNIT}.XXXXXX") || { err "Cannot write ${SD_UNIT}."; return 1; }
  sd_unit_text >"$tmp"; chmod 644 "$tmp"
  if cmp -s "$tmp" "$SD_UNIT"; then rm -f "$tmp"; return 0; fi
  [[ -f "$SD_UNIT" ]] && cp -fp "$SD_UNIT" "${SD_UNIT}.prev"
  mv -f "$tmp" "$SD_UNIT"
  systemctl daemon-reload
  UNIT_CHANGED=1
  [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard >/dev/null 2>&1
  return 0
}

# Up for 5 s and bound to PORT.
sd_check() {
  local port
  port=$(sed -n 's/^PORT=\([0-9]*\)$/\1/p' "$SD_CONF" 2>/dev/null | tail -1); port=${port:-53}
  for _ in 1 2 3 4 5; do
    sleep 1
    systemctl is-active --quiet slowdns || return 1
  done
  ss -ulnH 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
}

# sd_rollback [changed]: with "changed", only what this run replaced.
sd_rollback() {
  local any=0
  if [[ -f "${SD_BIN}.prev" ]] && { [[ "${1:-}" != changed ]] || (( BIN_CHANGED )); }; then
    mv -f "${SD_BIN}.prev" "$SD_BIN"; any=1
  fi
  if [[ -f "${SD_UNIT}.prev" ]] && { [[ "${1:-}" != changed ]] || (( UNIT_CHANGED )); }; then
    mv -f "${SD_UNIT}.prev" "$SD_UNIT"; systemctl daemon-reload; any=1
  fi
  (( any )) || { warn "Nothing to put back."; return 1; }
  if systemctl is-enabled --quiet slowdns 2>/dev/null; then systemctl restart slowdns; fi
  ok "Previous SlowDNS server and unit put back."
}

# What an upgrade installs follows from this script alone (pinned binary,
# unit text, forward target) and the machine.
SD_FAILED="${SD_DIR}/.upgrade-failed"
sd_upgrade_id() { { cat "$(readlink -f "$0")"; uname -m; } 2>/dev/null | sha256sum | cut -c1-64; }

sd_upgrade() {
  local id
  if [[ ! -f "$SD_CONF" || ! -f "$SD_UNIT" ]]; then
    info "SlowDNS is not set up on this server; nothing to upgrade."; return 0
  fi
  id=$(sd_upgrade_id)
  [[ "${1:-}" == --retry ]] && rm -f "$SD_FAILED"
  if [[ -n "$id" && "$(cat "$SD_FAILED" 2>/dev/null)" == "$id" ]]; then
    warn "This SlowDNS upgrade did not stay up before; the working setup is kept. Retry: slowdns-setup upgrade --retry"
    return 0
  fi
  sd_binary || return 1
  sd_unit || return 1
  sd_forward --no-restart
  if (( ! BIN_CHANGED && ! UNIT_CHANGED && ! FWD_CHANGED )); then ok "SlowDNS server is up to date."; return 0; fi
  if systemctl is-enabled --quiet slowdns 2>/dev/null || systemctl is-active --quiet slowdns; then
    systemctl restart slowdns
    if ! sd_check; then
      err "SlowDNS did not stay up with the new server. Log:"
      journalctl -u slowdns -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
      (( FWD_CHANGED )) && sd_set_forward "$SD_FWD_SSH"
      if (( BIN_CHANGED || UNIT_CHANGED )); then sd_rollback changed; else systemctl restart slowdns; fi
      [[ -n "$id" ]] && echo "$id" >"$SD_FAILED"
      return 1
    fi
  fi
  rm -f "$SD_FAILED"
  ok "SlowDNS server upgraded."
}

# FORWARD replaced, the rest of slowdns.conf kept.
sd_set_forward() {
  local tmp
  tmp=$(mktemp "${SD_CONF}.XXXXXX") || return 1
  if { grep -v '^FORWARD=' "$SD_CONF"; echo "FORWARD=$1"; } >"$tmp"; then
    chmod 644 "$tmp"; mv -f "$tmp" "$SD_CONF"
  else
    rm -f "$tmp"; return 1
  fi
}

# Only from Dropbear to dns_mux: OpenVPN mode (1194) and any other target
# the operator chose stay. dns_mux must be listening first (haproxy-cfg
# writes it; HAProxy runs as "haproxy").
sd_forward() {
  local cur
  [[ -f "$SD_CONF" ]] || return 0
  cur=$(grep -E '^FORWARD=' "$SD_CONF" | tail -1 | cut -d= -f2-)
  [[ "$cur" == "$SD_FWD_SSH" ]] || return 0
  # A HAProxy reload just before: give its new worker a moment to bind.
  for _ in 1 2 3 4 5; do
    ss -ltnpH "( sport = :${SD_FWD_MUX##*:} )" 2>/dev/null | grep -q '"haproxy"' && break
    sleep 1
  done
  if ! ss -ltnpH "( sport = :${SD_FWD_MUX##*:} )" 2>/dev/null | grep -q '"haproxy"'; then
    warn "HAProxy's dns_mux is not listening: SlowDNS stays on Dropbear (run haproxy-cfg)."
    return 0
  fi
  sd_set_forward "$SD_FWD_MUX" || { err "Cannot write ${SD_CONF}."; return 1; }
  FWD_CHANGED=1
  if [[ "${1:-}" != --no-restart ]] && systemctl is-active --quiet slowdns; then
    systemctl restart slowdns
    if ! sd_check; then
      err "SlowDNS did not stay up forwarding to dns_mux; back on Dropbear."
      sd_set_forward "$SD_FWD_SSH"; systemctl restart slowdns
      return 1
    fi
  fi
  ok "SlowDNS forwards to HAProxy's dns_mux (${SD_FWD_MUX}): SSH, VMess, VLESS, Trojan."
}

sd_status() {
  local a name
  a=$(sd_asset) && read -r name _ <<<"$a"
  if [[ ! -x "$SD_BIN" ]]; then echo "server : not installed"
  elif [[ -n "$name" ]] && asset_ok "$SD_BIN" "$name"; then echo "server : ${name}"
  else echo "server : another build ($(sha256sum "$SD_BIN" | cut -c1-12))"; fi
  echo "service: $(systemctl is-active slowdns 2>/dev/null)"
  [[ -f "$SD_CONF" ]] && echo "forward: $(grep -E '^FORWARD=' "$SD_CONF" | tail -1 | cut -d= -f2-)"
  [[ -s "$SD_PUB" ]] && echo "pubkey : $(tr -d '[:space:]' <"$SD_PUB")"
  return 0
}

require_root
case "${1:-}" in
  binary)   sd_binary ;;
  keys)     sd_keys ;;
  unit)     sd_unit ;;
  upgrade)  sd_upgrade "${2:-}" ;;
  rollback) sd_rollback ;;
  forward)  sd_forward "${2:-}" ;;
  status)   sd_status ;;
  *) echo "Usage: slowdns-setup binary|keys|unit|upgrade|rollback|forward|status"; exit 1 ;;
esac
