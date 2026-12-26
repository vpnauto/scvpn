#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Write /etc/haproxy/haproxy.cfg (SSH routing, plus the Xray
#              routes when Xray is installed), validate it, reload HAProxy
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: haproxy-cfg [--print | --no-reload]
#   --print      write the config to stdout only
#   --no-reload  install it but do not reload HAProxy
# The running config is replaced only after `haproxy -c` accepts the new
# one, and HAProxy is reloaded (not restarted): connected customers stay.
# A reload can still fail after `haproxy -c` passed (a port taken by another
# program): the old workers keep serving, so the reload is checked and the
# previous file put back, or the next restart or reboot would take every
# port down.
# ========================================================
. "${VPNAUTO_LIB:-/usr/sbin/vpnauto/lib}/xray.sh"
require_root

CFG="${HAPROXY_CFG:-/etc/haproxy/haproxy.cfg}"
PEM="${HAPROXY_PEM:-/usr/sbin/vpnauto/cert/cert.pem}"
# Extra domains (extra-domain, FEATURES 10): their certificates, one file
# each, served by SNI; this server's own (PEM, named first) stays the one
# for any other name. HAProxy reads them from a crt-list naming only the
# listed domains' files that openssl can read (a whole folder would load
# any stray file in it, and one bad file fails the whole config: every
# port down at the next restart). The list file is written even empty:
# a config that names it must find it.
CRT="crt ${PEM}"
XD_DIR="${AS_ETC}/cert/extra"
XD_CRTLIST="${AS_ETC}/cert/extra.crtlist"
xd_crtlist() {
  local d f out=""
  while IFS= read -r d; do
    valid_domain "$d" || continue
    f="${XD_DIR}/${d}.pem"
    [[ -s "$f" ]] && openssl x509 -noout -in "$f" >/dev/null 2>&1 \
      && openssl pkey -noout -in "$f" >/dev/null 2>&1 && out+="${f}"$'\n'
  done < <(cat "${AS_ETC}/extra-domains" 2>/dev/null)
  printf '%s' "$out"
}
if [[ -s "${AS_ETC}/extra-domains" || -f "$XD_CRTLIST" ]]; then
  xd_lines=$(xd_crtlist)
  if [[ ! -f "$XD_CRTLIST" || "$(cat "$XD_CRTLIST")" != "$xd_lines" ]]; then
    if xd_tmp=$(mktemp "${AS_ETC}/cert/.crtlist.XXXXXX"); then
      # A failed write (full disk) must not replace a good list with an
      # empty one: the extra domains would lose their certificates.
      if { [[ -z "$xd_lines" ]] || printf '%s\n' "$xd_lines" >"$xd_tmp"; } && chmod 600 "$xd_tmp"; then
        mv -f "$xd_tmp" "$XD_CRTLIST"
      else
        rm -f "$xd_tmp"
      fi
    fi
  fi
  [[ -n "$xd_lines" ]] && CRT+=" crt-list ${XD_CRTLIST}"
fi
# The master CLI the Debian/Ubuntu unit opens (-S): its "reload" waits for
# the new workers and answers Success=1 or Success=0 (HAProxy 2.7+).
MASTER_SOCK="${HAPROXY_MASTER_SOCK:-/run/haproxy-master.sock}"
mode="${1:-}"

# Keep the connection limit the installer chose for this server's RAM.
maxconn=$(awk '/^global/{g=1; next} /^[^[:space:]]/{g=0} g && $1=="maxconn"{print $2; exit}' "$CFG" 2>/dev/null)
[[ "$maxconn" =~ ^[0-9]+$ ]] || maxconn="${HA_MAXCONN:-8192}"

# HAProxy's version as MAJOR*100+MINOR (300 = 3.0); 0 when it cannot be
# told. Debian 11/12 and Ubuntu 22.04 ship 2.2-2.6.
ha_ver=$(haproxy -v 2>/dev/null | sed -nE '1s/.* version ([0-9]+)\.([0-9]+).*/\1 \2/p' | awk '{print $1 * 100 + $2}')
[[ "$ha_ver" =~ ^[0-9]+$ ]] || ha_ver=0
# The frontend-only keyword exists from 2.8; older versions refuse the whole
# config over it, and know only the one for both sides.
if (( ha_ver >= 208 )); then H2_WINDOW="tune.h2.fe.initial-window-size 1048576"
else H2_WINDOW="tune.h2.initial-window-size 1048576"; fi

XRAY_ON=0
if xr_installed; then XRAY_ON=1; fi


# The HTTP API for websites (api-setup), on a Unix socket only HAProxy can
# reach. Its paths start with /vps/.
API_ON=0
API_SOCK="${VPNAUTO_API_SOCK:-/run/vpnauto-api.sock}"
[[ -f "${VPNAUTO_API_UNIT:-/etc/systemd/system/vpnauto-api.socket}" ]] && API_ON=1
# OpenVPN over TCP on the every-service ports (80, 443 and the rest), when
# its TCP server is installed (it listens on 1194 as well).
OVPN_ON=0
OVPN_PORT=1194
[[ -f "${VPNAUTO_OVPN_CONF:-/etc/openvpn/server/server-tcp-1194.conf}" ]] && OVPN_ON=1
# An OpenVPN TCP client speaks first, with a packet no other client sends:
# a two-byte length (under 512) and the opcode of its hard reset,
# P_CONTROL_HARD_RESET_CLIENT_V2 (0x38) or _V3 (0x50, tls-crypt-v2), key id 0.
ovpn_rules() {
  (( OVPN_ON )) || return 0
  echo "    acl ovpn_len req.payload(0,1) -m bin 00 01"
  echo "    acl ovpn_op  req.payload(2,1) -m bin 38 50"
  echo "    use_backend ovpn_tcp if ovpn_len ovpn_op"
}

# Before the Xray rules: API paths contain "vmess", "vless" and so on.
api_rules() {
  (( API_ON )) || return 0
  cat <<'EOF'
    acl is_api req.payload(0,0) -m beg "GET /vps/" "HEAD /vps/" "POST /vps/" "PATCH /vps/" "PUT /vps/" "DELETE /vps/" "OPTIONS /vps/"
    use_backend vpnauto_api if is_api
EOF
}

# The ports, as Potato Tunneling has them. Each group takes TLS and plain
# alike on every port: a stream that starts with a TLS record (16 03) goes
# through the group's TLS frontend (a Unix socket only HAProxy can open)
# and is routed the same way once decrypted.
#   all  every service; unknown paths are VMess (see ws_rules)
#   sv   SSH alone (WebSocket, SSL/direct)
#   xr   Xray only; unknown paths are VMess
PORTS_ALL="80 443 447 8080 8443 8880 2202"
PORTS_SV="2082 2083"
PORTS_XR="2052 2053"
TLS_SOCK_DIR="${HAPROXY_TLS_SOCK_DIR:-/run/haproxy}"

# The start of a request line: method, space, an optional absolute URI's
# scheme and host. Any line counts, so a dummy request sent before the real
# one ("payload") does not hide it. Only the path is looked at: not a Host
# header ("vmess.example.com"), not a CONNECT target, not the query string.
RL='(^|\n)[a-z]+ ([a-z][a-z0-9+.-]*://[^/ \r\n]*)?'

# Xray WebSocket on the "all" ports, Potato's rules, in its
# order: /vm*, /vl*, /tr* are Xray; then the SSH paths: "/" itself, /ssh*,
# /<any>/ssh*, /<any>/tra* (/cdn-cgi/trace); then every other path is Xray
# too (VMess, or VLESS/Trojan for /<any>/vl*, /<any>/tro*: xray_ws_in
# picks). Requests without a path (CONNECT, odd payloads, raw bytes) are
# SSH. Any request line counts, so a dummy request sent first ("payload")
# does not hide the real one: /vm*, /vl*, /tr* on any line win, then an SSH
# path on any line (after a dummy "GET /" any other path is SSH). The xr
# ports take every path; the sv ports none.
ws_rules() {
  cat <<EOF
    acl xr_pre   req.payload(0,0) -m reg -i '${RL}/(vm|vl|tr)'
    acl ssh_root req.payload(0,0) -m reg -i '${RL}/[ ?#]'
    acl ssh_pre  req.payload(0,0) -m reg -i '${RL}/ssh'
    acl ssh_sub  req.payload(0,0) -m reg -i '${RL}/[^ ?#\r\n]*/(ssh|tra)'
    acl any_path req.payload(0,0) -m reg -i '${RL}/'
    use_backend xray_ws if xr_pre
    use_backend xray_ws if any_path !ssh_root !ssh_pre !ssh_sub
EOF
}

# Xray streams the WebSocket rules do not take (see lib/xray.sh), each
# picked by bytes no SSH payload starts with:
#  - the HTTP/2 preface (gRPC; TLS with ALPN h2, or h2c);
#  - HTTPUpgrade: a GET to its exact paths, passed on unparsed (it must
#    come before the WebSocket rules: "/upvmess" contains "vmess").
xray_stream_rules() {
  cat <<'EOF'
    acl is_xr_h2 req.payload(0,14) -m str "PRI * HTTP/2.0"
    use_backend xray_h2 if is_xr_h2
    acl hu_vmess  req.payload(0,0) -m reg -i '^GET /upvmess(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    acl hu_vless  req.payload(0,0) -m reg -i '^GET /upvless(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    acl hu_trojan req.payload(0,0) -m reg -i '^GET /uptrojan(\?[^ \r\n]*)? HTTP/1\.1\r\n'
    use_backend xr_hu_vmess  if hu_vmess
    use_backend xr_hu_vless  if hu_vless
    use_backend xr_hu_trojan if hu_trojan
EOF
}

# X-Forwarded-For for Xray (Limit IP counts these addresses): the client,
# or behind Cloudflare the address Cloudflare reports. Never one the client
# sent.
xff_rules() {
  cat <<EOF
    http-request del-header x-forwarded-for
    acl from_cf src $(echo $AS_CDN4 $AS_CDN6)
    acl cf_ip req.hdr(cf-connecting-ip) -m found
    http-request set-header X-Forwarded-For %[req.hdr(cf-connecting-ip)] if from_cf cf_ip
    http-request set-header X-Forwarded-For %[src] if !from_cf or !cf_ip
EOF
}

# frontend_pair GROUP: the public frontend of a group and its TLS frontend.
frontend_pair() {
  local g="$1" ports p tls alpn
  case "$g" in all) ports=$PORTS_ALL ;; sv) ports=$PORTS_SV ;; xr) ports=$PORTS_XR ;; esac
  # ALPN h2 first when Xray is on: gRPC apps (browser fingerprints offer
  # both) need it. Routing goes by the bytes the client sends, not by ALPN,
  # so a client that offers h2 and sends its usual payload is not affected.
  if (( XRAY_ON )) && [[ "$g" != sv ]]; then alpn="h2,http/1.1"; else alpn="http/1.1"; fi
  for tls in 0 1; do
    if (( tls )); then
      echo "frontend ${g}_tls"
      echo "    bind ${TLS_SOCK_DIR}/vpnauto-${g}.sock accept-proxy user haproxy mode 600 ssl ${CRT} alpn ${alpn}"
    else
      echo "frontend ${g}_in"
      for p in $ports; do echo "    bind *:${p}"; done
    fi
    cat <<'EOF'
    mode tcp
    # Route as soon as the client has sent anything (a request line, an SSH
    # banner, a ClientHello's first record).
    tcp-request inspect-delay 500ms
    tcp-request content accept if { req.len gt 0 }
EOF
    if (( ! tls )); then
      echo "    acl is_tls req.payload(0,2) -m bin 1603"
      echo "    use_backend to_${g}_tls if is_tls"
    fi
    case "$g" in
      all)
        # OpenVPN TCP (plain on 80/8080/..., inside TLS on 443/8443/447).
        ovpn_rules
        # Direct SSH (plain, or "SSH SSL" once decrypted) -> Dropbear.
        echo "    acl is_direct_ssh req.payload(0,4) -m str SSH-"
        echo "    use_backend ssh_direct if is_direct_ssh"
        if (( tls )); then
          echo '    acl is_web req.payload(0,0) -m beg "GET /vpnauto/" "HEAD /vpnauto/"'
        else
          # req.payload(0,0) is whatever has arrived: a fixed length never
          # matched a shorter request, so ACME challenges reached the WS engine.
          echo '    acl is_acme req.payload(0,0) -m beg "GET /.well-known/acme-challenge/" "HEAD /.well-known/acme-challenge/"'
          echo '    acl is_web  req.payload(0,0) -m beg "GET /vpnauto/" "HEAD /vpnauto/"'
          echo '    use_backend nginx_http if is_acme'
        fi
        # nginx serves the ACME webroot and the OpenVPN profile downloads.
        echo "    use_backend nginx_http if is_web"
        api_rules
        if (( XRAY_ON )); then xray_stream_rules; ws_rules; fi
        cat <<'EOF'
    # Everything else (WebSocket, wild/odd payloads, blocking ISPs) goes
    # straight to the WS engine, which takes any payload.
    default_backend ssh_ws
EOF
        ;;
      sv)
        # The website API answers on every port (api-setup), these too.
        api_rules
        cat <<'EOF'
    acl is_direct_ssh req.payload(0,4) -m str SSH-
    use_backend ssh_direct if is_direct_ssh
    default_backend ssh_ws
EOF
        ;;
      xr)
        api_rules
        xray_stream_rules
        echo "    default_backend xray_ws"
        ;;
    esac
    echo ""
  done
  cat <<EOF
backend to_${g}_tls
    mode tcp
    server ${g}_tls ${TLS_SOCK_DIR}/vpnauto-${g}.sock send-proxy-v2

EOF
}

# SlowDNS: the DNS tunnel ends at dns_mux (127.0.0.1 only), routed as
# port 80 is, as on Potato (its SlowDNS forwards to its port 80): SSH
# ("SSH-" first) to Dropbear; with Xray, VMess, VLESS and Trojan by path
# (WebSocket, HTTPUpgrade, gRPC); TLS through dns_tls, routed the same once
# decrypted; any other payload to the WS engine. Routed as soon as the
# client has sent anything, as on port 80: the tunnel hands over each write
# whole, and payload clients that end without a blank line wait for an
# answer (waiting for the headers' end made them give up). A client that
# sends nothing for 2 s (an SSH client waiting for the server's banner)
# gets Dropbear.
dns_rules() {
  cat <<'EOF'
    tcp-request inspect-delay 2s
    tcp-request content accept if { req.len gt 0 }
EOF
  [[ "$1" == plain ]] && cat <<'EOF'
    acl is_tls req.payload(0,2) -m bin 1603
    use_backend to_dns_tls if is_tls
EOF
  cat <<'EOF'
    acl is_direct_ssh req.payload(0,4) -m str SSH-
    use_backend ssh_direct if is_direct_ssh
EOF
  if (( XRAY_ON )); then xray_stream_rules; ws_rules; fi
  cat <<'EOF'
    acl got_data req.len gt 0
    use_backend ssh_ws if got_data
    default_backend ssh_direct
EOF
}

dns_frontends() {
  local alpn="http/1.1"
  (( XRAY_ON )) && alpn="h2,http/1.1"
  echo "frontend dns_mux"
  echo "    bind 127.0.0.1:${XR_PORT_DNS_MUX}"
  echo "    mode tcp"
  dns_rules plain
  echo ""
  echo "frontend dns_tls"
  echo "    bind ${TLS_SOCK_DIR}/vpnauto-dns.sock accept-proxy user haproxy mode 600 ssl ${CRT} alpn ${alpn}"
  echo "    mode tcp"
  dns_rules tls
  cat <<EOF

backend to_dns_tls
    mode tcp
    server dns_tls ${TLS_SOCK_DIR}/vpnauto-dns.sock send-proxy-v2

EOF
}

render() {
  cat <<EOF
# Written by haproxy-cfg (vpnauto). Edit the script, not this file:
# the panel rewrites it.
global
    log /dev/log local0
    maxconn ${maxconn}
    user haproxy
    group haproxy
    daemon
    tune.ssl.default-dh-param 2048
    # HTTP/2 (gRPC): a 1 MB receive window per stream instead of 64 KB.
    # Upload speed is window / round trip: at 100 ms, 4.6 Mbit/s became 28.
    ${H2_WINDOW}

defaults
    log global
    mode tcp
    option tcplog
    timeout connect 5s
    timeout client 30m
    timeout server 30m

EOF
  frontend_pair all
  frontend_pair sv
  (( XRAY_ON )) && frontend_pair xr
  if (( XRAY_ON )); then
    cat <<EOF
# Xray WebSocket, after the TCP frontends picked it out. HTTP mode, so the
# path can be rewritten to the inbound's own (Xray's is fixed): /vm* VMess,
# /vl* VLESS, /tr* Trojan, then /<any>/vl* or any path with "vless" VLESS,
# /<any>/tro* or "trojan" Trojan, every other path VMess. The Host header is
# free, and a request without "Upgrade: websocket" (a dummy sent before the
# real one, a "payload") is answered 200 on the same connection.
frontend xray_ws_in
    bind 127.0.0.1:${XR_PORT_WS_HTTP} accept-proxy
    mode http
    option http-keep-alive
    timeout http-request 15s
EOF
    xff_rules
    cat <<EOF
    http-request return status 200 if !{ req.hdr(upgrade) -m sub -i websocket }
    http-request set-var(txn.xr) str(vmess)
    http-request set-var(txn.xr) str(trojan) if { path_reg -i ^/.*/tro|trojan }
    http-request set-var(txn.xr) str(vless)  if { path_reg -i ^/.*/vl|vless }
    http-request set-var(txn.xr) str(trojan) if { path_reg -i ^/tr }
    http-request set-var(txn.xr) str(vless)  if { path_reg -i ^/vl }
    http-request set-var(txn.xr) str(vmess)  if { path_reg -i ^/vm }
    http-request set-path /vless  if { var(txn.xr) -m str vless }
    http-request set-path /trojan if { var(txn.xr) -m str trojan }
    http-request set-path /vmess  if { var(txn.xr) -m str vmess }
    use_backend xr_vless  if { var(txn.xr) -m str vless }
    use_backend xr_trojan if { var(txn.xr) -m str trojan }
    default_backend xr_vmess

# HTTP/2 from the TCP frontends (TLS with ALPN h2, or h2c): gRPC by service
# name, the same way (/vl* or "vless" VLESS, /tr* or "trojan" Trojan, else
# VMess), renamed to the inbound's (vmess, vless, trojan; the method, Tun
# or TunMulti, is kept); the website API (/vps/) and nginx (/vpnauto/) for
# browsers and websites that speak HTTP/2. Anything else gets 404.
frontend xray_h2_in
    bind 127.0.0.1:${XR_PORT_H2} accept-proxy proto h2
    mode http
    timeout http-request 15s
EOF
    xff_rules
    cat <<EOF
    acl grpc req.hdr(content-type) -m beg application/grpc
    http-request set-var(txn.xg) str(vmess)  if grpc
    http-request set-var(txn.xg) str(trojan) if grpc { path_reg -i ^/tr|trojan[^/]*/[^/]*$ }
    http-request set-var(txn.xg) str(vless)  if grpc { path_reg -i ^/vl|vless[^/]*/[^/]*$ }
    http-request set-var(txn.xg) str(vmess)  if grpc { path_reg -i ^/vm }
    http-request set-path %[path,regsub(^.*/,/vless/)]  if { var(txn.xg) -m str vless }
    http-request set-path %[path,regsub(^.*/,/trojan/)] if { var(txn.xg) -m str trojan }
    http-request set-path %[path,regsub(^.*/,/vmess/)]  if { var(txn.xg) -m str vmess }
EOF
    (( API_ON )) && echo '    use_backend vpnauto_api if !grpc { path_beg /vps/ }'
    cat <<EOF
    use_backend nginx_h if !grpc { path_beg /vpnauto/ }
    use_backend xr_grpc_vless  if { var(txn.xg) -m str vless }
    use_backend xr_grpc_trojan if { var(txn.xg) -m str trojan }
    use_backend xr_grpc_vmess  if { var(txn.xg) -m str vmess }
    default_backend xr_h2_none

backend xray_ws
    mode tcp
    server xr_ws 127.0.0.1:${XR_PORT_WS_HTTP} send-proxy-v2

backend xray_h2
    mode tcp
    server xr_h2 127.0.0.1:${XR_PORT_H2} send-proxy-v2

backend xr_h2_none
    mode http
    http-request return status 404

# nginx for /vpnauto/ over HTTP/2 (it expects the PROXY protocol).
backend nginx_h
    mode http
    server nginx_h 127.0.0.1:81 send-proxy

backend xr_hu_vmess
    mode tcp
    server xr_hu_vmess 127.0.0.1:${XR_PORT_VMESS_HU} send-proxy-v2

backend xr_hu_vless
    mode tcp
    server xr_hu_vless 127.0.0.1:${XR_PORT_VLESS_HU} send-proxy-v2

backend xr_hu_trojan
    mode tcp
    server xr_hu_trojan 127.0.0.1:${XR_PORT_TROJAN_HU} send-proxy-v2

backend xr_grpc_vmess
    mode http
    server xr_grpc_vmess 127.0.0.1:${XR_PORT_VMESS_GRPC} proto h2

backend xr_grpc_vless
    mode http
    server xr_grpc_vless 127.0.0.1:${XR_PORT_VLESS_GRPC} proto h2

backend xr_grpc_trojan
    mode http
    server xr_grpc_trojan 127.0.0.1:${XR_PORT_TROJAN_GRPC} proto h2

backend xr_vmess
    mode http
    server xr_vmess 127.0.0.1:${XR_PORT_VMESS_WS}

backend xr_vless
    mode http
    server xr_vless 127.0.0.1:${XR_PORT_VLESS_WS}

backend xr_trojan
    mode http
    server xr_trojan 127.0.0.1:${XR_PORT_TROJAN_WS}

EOF
  fi
  dns_frontends
  if (( API_ON )); then
    cat <<EOF
# HTTP API (api-setup). The TCP frontends hand the stream over as HTTP.
# X-Vpnauto-Client carries the real client address (replacing any the client
# sent). One request per connection, so a second request never bypasses the
# frontend's routing. The TCP frontends route a connection once: a second
# HTTP/1.1 request on a kept-alive connection was dropped (browsers, Node
# fetch: "socket hang up"), so every reply tells the client to close.
# HTTP/2 drops the header and keeps its connection (xray_h2_in routes per
# request).
backend vpnauto_api
    mode http
    option httpclose
    http-after-response set-header Connection close
    timeout server 180s
    http-request set-header X-Vpnauto-Client %[src]
    server api ${API_SOCK}

EOF
  fi
  cat <<'EOF'
backend nginx_http
    mode tcp
    server nginx_node 127.0.0.1:81 send-proxy check

backend ssh_ws
    mode tcp
    server ws_node 127.0.0.1:8888 check

backend ssh_direct
    mode tcp
    server dropbear_node 127.0.0.1:109 check
EOF
  if (( OVPN_ON )); then
    printf '\nbackend ovpn_tcp\n    mode tcp\n    server ovpn_node 127.0.0.1:%s\n' "$OVPN_PORT"
  fi
}

if [[ "$mode" == "--print" ]]; then render; exit 0; fi

# The loopback ports the Xray routes and dns_mux add, each held by nothing
# or by HAProxy.
internal_ports() {
  (( XRAY_ON )) && echo "${XR_PORT_WS_HTTP} ${XR_PORT_H2}"
  echo "${XR_PORT_DNS_MUX}"
  return 0
}
port_owner() { ss -ltnpH "( sport = :$1 )" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2; }

ports_free() {
  local p o bad=0
  for p in $(internal_ports); do
    o=$(port_owner "$p")
    if [[ -n "$o" && "$o" != "haproxy" ]]; then
      err "127.0.0.1:${p} is already used by ${o}; HAProxy needs it (Xray routes or dns_mux)."
      bad=1
    fi
  done
  return $bad
}

# Reload and report whether the new config is really serving. "previous":
# putting the old file back, whose ports are not checked.
ha_reload() {
  local out p
  # The master CLI answers "Success=" to reload from HAProxy 2.7 on.
  if (( ha_ver >= 207 )) && [[ -S "$MASTER_SOCK" ]] && command -v socat >/dev/null 2>&1; then
    out=$(echo reload | socat -t 120 stdio "unix-connect:${MASTER_SOCK}" 2>&1)
    grep -q '^Success=1' <<<"$out" && return 0
    grep -E 'ALERT' <<<"$out" | head -3 | sed 's/^/    /' >&2
    return 1
  fi
  # No master CLI: "systemctl reload" succeeds even when the new workers
  # failed, so check that HAProxy holds the ports only the new config has.
  systemctl reload haproxy || return 1
  [[ "${1:-}" == "previous" ]] && return 0
  sleep 2
  for p in $(internal_ports); do
    [[ "$(port_owner "$p")" == "haproxy" ]] || { err "HAProxy is not listening on 127.0.0.1:${p}."; return 1; }
  done
  return 0
}

mkdir -p /etc/haproxy /run/haproxy
tmp=$(mktemp /etc/haproxy/.haproxy.cfg.XXXXXX) || exit 1
render >"$tmp"
if ! out=$(haproxy -c -f "$tmp" 2>&1); then
  err "HAProxy rejected the new config; ${CFG} was not changed:"
  grep -E 'ALERT|error' <<<"$out" | head -5 | sed 's/^/    /' >&2
  rm -f "$tmp"; exit 1
fi
if [[ -f "$CFG" ]] && cmp -s "$tmp" "$CFG"; then
  rm -f "$tmp"; ok "HAProxy config unchanged."; exit 0
fi
if ! ports_free; then rm -f "$tmp"; err "${CFG} was not changed."; exit 1; fi
[[ -f "$CFG" ]] && cp -fp "$CFG" "${CFG}.prev"
chmod 644 "$tmp"; mv -f "$tmp" "$CFG"
if [[ "$mode" != "--no-reload" ]] && systemctl is-active --quiet haproxy; then
  if ha_reload; then
    ok "HAProxy config written and reloaded (previous one: ${CFG}.prev)."
  else
    err "HAProxy reload failed; putting the previous config back."
    if [[ -f "${CFG}.prev" ]]; then
      cp -fp "${CFG}.prev" "$CFG"
      ha_reload previous || err "Reloading the previous config failed too: systemctl status haproxy"
    fi
    exit 1
  fi
else
  ok "HAProxy config written (previous one: ${CFG}.prev)."
fi
exit 0
