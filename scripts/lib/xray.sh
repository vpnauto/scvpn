#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Xray accounts (VMess, VLESS, Trojan): config built from the
#              database, share links
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# How the traffic reaches Xray: the way Potato Tunneling routes it, so its
# customers' configs work here. HAProxy owns every public port (haproxy-cfg);
# Xray listens on 127.0.0.1 only, one process per protocol.
#
#  - Ports: 80, 8080, 8880, 2202, 443, 8443, 447 carry every service, TLS or not
#    (HAProxy tells a TLS ClientHello apart and terminates it); 2052 and
#    2053 carry Xray only, 2082 and 2083 SSH alone. Trojan is offered with
#    TLS only, as Potato does.
#  - WebSocket: HAProxy routes by the request line's path, in Potato's
#    order. /vm* is VMess, /vl* VLESS, /tr* Trojan; then "/" itself (any
#    query), /ssh*, /<any>/ssh* and /<any>/tra* are SSH; /<any>/vl* VLESS,
#    /<any>/tro* Trojan; every other path is VMess ("path ws: /vmess -
#    /whatever"), /ovpn* included. A path that still contains vless or
#    trojan reaches them too (older links). Requests with no path (CONNECT,
#    raw SSH) are SSH. HAProxy's xray_ws frontend rewrites the path to the inbound's
#    (/vmess, /vless, /trojan), sets X-Forwarded-For, and answers a request
#    without "Upgrade" (a dummy sent before the real one) with 200 OK. Any
#    Host/SNI works (bug host).
#  - HTTPUpgrade: paths exactly /upvmess, /upvless, /uptrojan (a query is
#    allowed, but not ?ed=: Xray's HTTPUpgrade early data loses bytes,
#    tested with v26.11.9 alone). New cores send Sec-WebSocket-Key too and
#    old ones send none, which HAProxy's HTTP mode refuses, so the TCP
#    frontends pick these request lines out and pass them on unparsed (PROXY
#    protocol); the path is not rewritten.
#  - gRPC: HTTP/2 only, service names vmess, vless, trojan. TLS offers ALPN
#    h2 first, but only a stream that starts with the HTTP/2 preface goes to
#    the xray_h2 frontend, TLS or plain (h2c). It routes gRPC by the service
#    name (/vm*, /vl*, /tr*; anything else is VMess) and also serves /vps/
#    (API) and /vpnauto/ (nginx) to clients that speak HTTP/2.
#  - SlowDNS: the tunnel ends at HAProxy's dns_mux (127.0.0.1:10022), which
#    routes as port 80 does, as on Potato (its SlowDNS forwards to its port
#    80): the same WebSocket, HTTPUpgrade and gRPC links work inside it (TLS
#    or not), next to SSH. The account shows the NameServer and PUB Key.
# ========================================================
[[ -n "${__AS_XRAY_LOADED:-}" ]] && return 0
__AS_XRAY_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

XR_VERSION="v26.11.9"
# sha256 of Xray-linux-64.zip / Xray-linux-arm64-v8a.zip for XR_VERSION, from
# the release's .dgst files. xray-setup refuses a download that differs.
XR_SHA256_AMD64="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
XR_SHA256_ARM64="64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"
# Not v26.1.23, the last release with the TLS option allowInsecure: that
# option is only read by Xray as a client (apps), never by this server, and
# v26.1.23 cannot put its API on a Unix socket (see xr_sock), so every
# account change would restart Xray. Old apps still get allowInsecure=1 in
# the links (xr_links).

# The binary and its geo files in /usr/bin, as on the panel this copies.
XR_BIN="/usr/bin/xray"
XR_ASSETS="/usr/bin"
# One Xray process per protocol (xray@vmess, xray@vless, xray@trojan), each
# with its own folder, as on the panel this copies:
#   /etc/default/xray/<protocol>/<protocol>.json   log, API, stats, inbounds
#   /etc/default/xray/<protocol>/outbounds.json    where traffic leaves
#   /etc/default/xray/<protocol>/rules.json        routing rules
# Xray merges the three, given in that order (xr_conf_args): its -confdir
# would read them by name, outbounds.json first. A change to one protocol
# (or a restart of it) leaves the others' customers connected.
XR_CONF_DIR="/etc/default/xray"
XR_UNIT="/etc/systemd/system/xray@.service"
# xr_conf_files PROTO: the folder's files, the panel's own first.
xr_conf_files() { echo "${1}.json outbounds.json rules.json"; }
# xr_conf_args DIR PROTO: the "-config" flags for those files in DIR.
xr_conf_args() { local f; for f in $(xr_conf_files "$2"); do printf -- '-config %s/%s ' "$1" "$f"; done; }
# The panel's own Xray state (quota-xray's pending updates); used by the
# scripts, not in this file.
# shellcheck disable=SC2034
XR_STATE="${AS_ETC}/xray"
# One log for the three processes: each line is a single append (O_APPEND),
# so their lines never mix, and Limit IP reads one file.
XR_LOG_DIR="/var/log/xray"
XR_ACCESS_LOG="${XR_LOG_DIR}/access.log"
XR_ERROR_LOG="${XR_LOG_DIR}/error.log"

# Xray's API (add and remove users without a restart), one per process: a
# Unix socket in a directory only the xray user and root can enter
# (/run/xray-<protocol>/). Customers' tunnels reach TCP ports on 127.0.0.1,
# and OpenSSH can forward to Unix sockets, but not into that directory.
xr_dir()  { echo "${XR_CONF_DIR}/$1"; }
xr_sock() { echo "/run/xray-$1/api.sock"; }

# True when SlowDNS carries Xray: set up (NS and key) and forwarding to
# HAProxy's dns_mux, not straight to Dropbear (kept on 109 when dns_mux was
# not listening). Only then do Xray accounts and the API show SlowDNS's
# NameServer and PUB Key: otherwise customers were told Xray works over a
# SlowDNS that cannot carry it.
xr_sd_on() {
  [[ -n "$(sd_pubkey)" && -n "$(sd_nsdomain)" ]] || return 1
  grep -qE "^FORWARD=\"?127\.0\.0\.1:${XR_PORT_DNS_MUX}\"?$" /usr/sbin/vpnauto/slowdns/slowdns.conf 2>/dev/null
}

XR_PROTOS="vmess vless trojan"
XR_PROTOS_SQL="'vmess','vless','trojan'"

# Internal ports, all on 127.0.0.1.
XR_PORT_VMESS_WS=10001
XR_PORT_VLESS_WS=10002
XR_PORT_TROJAN_WS=10003
XR_PORT_DNS_MUX=10022     # HAProxy, SlowDNS's forward target (SSH and Xray)
XR_PORT_WS_HTTP=10080     # HAProxy's HTTP-mode frontend for Xray WebSocket
XR_PORT_H2=10082          # HAProxy's HTTP/2 frontend (gRPC)
XR_PORT_VMESS_HU=10011    # HTTPUpgrade
XR_PORT_VLESS_HU=10012
XR_PORT_TROJAN_HU=10013
XR_PORT_VMESS_GRPC=10031
XR_PORT_VLESS_GRPC=10032
XR_PORT_TROJAN_GRPC=10033

xr_proto_ok() { case "$1" in vmess|vless|trojan) return 0 ;; esac; return 1; }

# One Xray process per protocol, systemd units xray@vmess, xray@vless and
# xray@trojan: restarting one protocol does not disconnect the others.
xr_unit() { echo "xray@$1"; }
xr_units() { local p; for p in $XR_PROTOS; do echo "xray@${p}"; done; }
# "ON" when every protocol's Xray runs, "OFF" when none does, else "PARTIAL".
xr_state() {
  local u on=0 n=0
  for u in $(xr_units); do n=$((n + 1)); systemctl is-active --quiet "$u" 2>/dev/null && on=$((on + 1)); done
  if (( on == n )); then echo ON; elif (( on == 0 )); then echo OFF; else echo PARTIAL; fi
}

xr_label() {
  case "$1" in
    vmess) echo "VMess" ;; vless) echo "VLESS" ;; trojan) echo "Trojan" ;; *) echo "$1" ;;
  esac
}

# The paths and service names the links carry (the same as Potato
# Tunneling's, so its customers' configs work here). HAProxy accepts more
# than these (see haproxy-cfg): any path that starts with /vm, /vl or /tr,
# "/anything/vl...", "/anything/tro...", and every other path is VMess.
xr_ws_path() {
  case "$1" in vmess) echo "/vmess" ;; vless) echo "/vless" ;; trojan) echo "/trojan" ;; esac
}

xr_hu_path() {
  case "$1" in vmess) echo "/upvmess" ;; vless) echo "/upvless" ;; trojan) echo "/uptrojan" ;; esac
}

xr_grpc_service() {
  case "$1" in vmess) echo "vmess" ;; vless) echo "vless" ;; trojan) echo "trojan" ;; esac
}

# An example of a free ("multi") path: what the API calls path.multi.
xr_multi_path() {
  case "$1" in vmess) echo "/yourbug" ;; vless) echo "/yourbug/vless" ;; trojan) echo "/yourbug/trojan" ;; esac
}

# The ports each protocol is offered on (Trojan: TLS only).
xr_ports_tls()  { echo "443, 8443"; }
xr_ports_none() { [[ "$1" == trojan ]] && echo "" || echo "80, 8080"; }
xr_ports_any()  { echo "2052, 2053, 8880"; }

# "FROM|TO" for the last SECS seconds, as Xray stamps its access log: in its
# own process's time zone (Go reads TZ, else /etc/localtime, once at start;
# xray-setup's unit sets TZ=UTC). The server's zone could have changed since
# Xray started, and the window was then hours off. TO (a minute ahead) keeps
# lines from a zone further east out.
xr_log_window() {
  local secs="$1" pid tz="" now
  [[ "$secs" =~ ^[0-9]{1,6}$ ]] || return 1
  local u
  for u in $(xr_units); do
    pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null)
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] && break
  done
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && tz=$(tr '\0' '\n' <"/proc/${pid}/environ" 2>/dev/null | sed -n 's/^TZ=//p' | tail -1)
  now=$(date +%s)
  if [[ -n "$tz" ]]; then
    printf '%s|%s\n' "$(TZ="$tz" date -d "@$(( now - 10#$secs ))" '+%Y/%m/%d %H:%M:%S')" \
                     "$(TZ="$tz" date -d "@$(( now + 60 ))" '+%Y/%m/%d %H:%M:%S')"
  else
    printf '%s|%s\n' "$(date -d "@$(( now - 10#$secs ))" '+%Y/%m/%d %H:%M:%S')" \
                     "$(date -d "@$(( now + 60 ))" '+%Y/%m/%d %H:%M:%S')"
  fi
}

# xray-setup writes the configs last: without them, an install stopped
# half-way and has to be run again.
xr_installed() { [[ -x "$XR_BIN" && -f "$XR_UNIT" && -s "$(xr_dir vmess)/vmess.json" ]]; }

xr_uuid() { cat /proc/sys/kernel/random/uuid; }
xr_valid_uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }

# The routing identity of each protocol (FEATURES 14, Check Config Routing):
# one client per protocol whose details another server puts in its own
# Outbounds Routing to send traffic through this one. Its UUID (the Trojan
# password too) is kept in ${AS_ETC}/xray/.routing<proto> as PROTOCOL=,
# HOST=, UUID= and PATH_= lines. "routing-panel" is not a valid account
# name, so no customer can take that client's email.
XR_ROUTE_USER="routing-panel"
# _xr_routing_write PROTO: (re)write the file, keeping its UUID; prints it.
_xr_routing_write() {
  local p="$1" f="${AS_ETC}/xray/.routing$1" u new
  u=$(sed -n 's/^UUID="\([0-9a-f-]*\)"$/\1/p' "$f" 2>/dev/null | head -1)
  xr_valid_uuid "$u" || u=$(xr_uuid)
  new=$(printf 'PROTOCOL="%s"\nHOST="%s"\nUUID="%s"\nPATH_="%s"' \
          "${p^^}" "$(get_domain)" "$u" "$(xr_ws_path "$p")")
  if [[ ! -f "$f" || "$(cat "$f")" != "$new" ]]; then
    mkdir -p "${AS_ETC}/xray" && chmod 755 "${AS_ETC}/xray"
    ( umask 077; printf '%s\n' "$new" >"${f}.tmp" ) && mv -f "${f}.tmp" "$f"
  fi
  echo "$u"
}
# xr_routing_ident PROTO: the path of that file (false without Xray).
xr_routing_ident() {
  xr_proto_ok "$1" && xr_installed || return 1
  _xr_routing_write "$1" >/dev/null || return 1
  echo "${AS_ETC}/xray/.routing$1"
}

# VMess and VLESS log in with a UUID; Trojan with a password (the same
# character set as SSH passwords, so it is safe in every link).
xr_valid_secret() {
  case "$1" in
    vmess|vless) xr_valid_uuid "$2" ;;
    trojan) valid_password "$2" ;;
    *) return 1 ;;
  esac
}
xr_new_secret() {
  case "$1" in vmess|vless|trojan) xr_uuid ;; esac
}

# Xray compares emails ("user@proto") ignoring case and refuses a config
# with two that differ only in case, so usernames must be unique that way.
# Expired and IP-locked accounts count: renewing them puts them back.
xr_user_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$1")'
                  AND lower(username)=lower('$(sql_escape "$2")') AND status!='deleted';")
  [[ "$c" != "0" ]]
}

# Trojan tells users apart by the password alone. The routing client's UUID
# (FEATURES 14) is taken too: a customer with it would push that client out.
# A third argument leaves that account's own row out (an expired account
# coming back: its secret must be its own alone).
xr_secret_taken() {
  local c l self=""
  [[ -n "${3:-}" ]] && self=" AND username!='$(sql_escape "$3")'"
  # Read here, not by grep: the secret would be on grep's command line.
  if [[ -n "$2" && -f "${AS_ETC}/xray/.routing$1" ]]; then
    while IFS= read -r l || [[ -n "$l" ]]; do [[ "$l" == "UUID=\"$2\"" ]] && return 0; done <"${AS_ETC}/xray/.routing$1"
  fi
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$1")'
                  AND secret='$(sql_escape "$2")' AND status!='deleted'${self};")
  [[ "$c" != "0" ]]
}

# ---- CONFIG ----
# Prints a protocol's own file (<protocol>.json) for the given account rows
# ("protocol<US>username<US>secret" lines; rows of other protocols are
# ignored). outbounds.json and rules.json come from xr_routing_file.
xr_render() {
  local proto="$1" file="$2" rows="$3"
  printf '%s' "$rows" | jq -Rn --arg proto "$proto" --arg file "$file" \
    --arg alog "$XR_ACCESS_LOG" --arg elog "$XR_ERROR_LOG" --arg api "$(xr_sock "$proto")" \
    --argjson ws "$(xr_port "$proto" ws)" --argjson hu "$(xr_port "$proto" hu)" \
    --argjson gr "$(xr_port "$proto" grpc)" \
    --arg wspath "$(xr_ws_path "$proto")" --arg hupath "$(xr_hu_path "$proto")" \
    --arg gname "$(xr_grpc_service "$proto")" '
    # One client per email (ignoring case) and per secret: Xray refuses the
    # whole config over one duplicate, which would stall every later change.
    # The oldest account wins; the menu refuses new duplicates anyway.
    ([inputs | select(length > 0) | split("\u001f") | {p: .[0], u: .[1], s: .[2]}
      | select(.p == $proto)]
     | reduce .[] as $r ({seen: {}, out: []};
         ("u\u0000\($r.u | ascii_downcase)") as $ku | ("s\u0000\($r.s)") as $ks |
         if .seen[$ku] or .seen[$ks] then .
         else .seen[$ku] = true | .seen[$ks] = true | .out += [$r] end)
     | .out) as $rows |
    def clients:
      if $proto == "trojan" then [$rows[] | {password: .s, email: "\(.u)@\(.p)"}]
      else [$rows[] | {id: .s, email: "\(.u)@\(.p)"}] end;
    def settings: if $proto == "vless" then {decryption: "none", clients: clients}
                  else {clients: clients} end;
    # HAProxy sets X-Forwarded-For to the real client (and drops any the
    # client sent); Xray uses it only when told to trust that header.
    # HTTPUpgrade comes unparsed, with the PROXY protocol instead.
    def inbound($tag; $port; $stream):
      {tag: $tag, listen: "127.0.0.1", port: $port, protocol: $proto,
       settings: settings, streamSettings: $stream};
    if $file == ($proto + ".json") then {
      log: {loglevel: "warning", access: $alog, error: $elog},
      # Users are added and removed through this, so an account change does
      # not restart Xray (which would drop every connected user). The
      # traffic counters (StatsService) are read by quota-xray.
      api: {tag: "api", listen: $api, services: ["HandlerService", "StatsService"]},
      stats: {},
      policy: {levels: {"0": {statsUserUplink: true, statsUserDownlink: true}}},
      inbounds: [
        inbound("\($proto)-ws"; $ws;
          {network: "ws", wsSettings: {path: $wspath},
           sockopt: {trustedXForwardedFor: ["X-Forwarded-For"]}}),
        inbound("\($proto)-hu"; $hu;
          {network: "httpupgrade", httpupgradeSettings: {path: $hupath},
           sockopt: {acceptProxyProtocol: true}}),
        inbound("\($proto)-grpc"; $gr;
          {network: "grpc", grpcSettings: {serviceName: $gname},
           sockopt: {trustedXForwardedFor: ["X-Forwarded-For"]}})
      ]}
    else empty end'
}

# The panel's own routing rules, first in every rules.json (ruleTag vpnauto-*):
# customers must not reach the local services of this server (the ssh-ws
# API, nginx on 81, ...) through Xray, so private and loopback addresses are
# refused, names that resolve to them included.
# xr_routing_file PROTO outbounds.json|rules.json CURRENT_FILE [default]
# Prints the file with the operator's own outbounds and rules (FEATURES ->
# Routing) kept: only the vpnauto-* rules are rewritten, and the "block"
# outbound they need is added when missing. "default" ignores CURRENT.
xr_routing_file() {
  local file="$2" cur="$3" base='{}'
  if [[ "${4:-}" != default && -s "$cur" ]] && jq -e 'type == "object"' "$cur" >/dev/null 2>&1; then
    base=$(jq -c . "$cur")
  fi
  jq -n --argjson c "$base" --arg file "$file" '
    if $file == "outbounds.json" then
      (($c.outbounds | if type == "array" and length > 0 then . else null end)
        // [{tag: "direct", protocol: "freedom"}]) as $o
      | $c + {outbounds: ($o + (if any($o[]; .tag? == "block") then []
                                else [{tag: "block", protocol: "blackhole"}] end))}
    else
      (($c.routing | if type == "object" then . else null end) // {}) as $r
      | [{type: "field", ruleTag: "vpnauto-private", ip: ["geoip:private"], outboundTag: "block"}] as $mine
      | ([($r.rules | if type == "array" then .[] else empty end)
          | select(type == "object")
          | select(((.ruleTag // "") | tostring | startswith("vpnauto-")) | not)]) as $theirs
      | $c + {routing: ($r + {domainStrategy: ($r.domainStrategy // "IPIfNonMatch"),
                              rules: ($mine + $theirs)})}
    end'
}

# xr_routing_check PROTO: is the protocol's folder a config Xray runs with?
# Prints Xray's complaint when not.
xr_routing_check() {
  local out
  xr_proto_ok "$1" || return 1
  # shellcheck disable=SC2046 # xr_conf_args: one word per -config argument
  if out=$(XRAY_LOCATION_ASSET="$XR_ASSETS" "$XR_BIN" run -test $(xr_conf_args "$(xr_dir "$1")" "$1") 2>&1); then
    return 0
  fi
  grep -vE '\[Warning\]' <<<"$out" | tail -5
  return 1
}

# xr_restart PROTO: restart that protocol's Xray (its customers reconnect;
# the other protocols are not touched). Needed after a routing edit.
xr_restart() {
  xr_proto_ok "$1" || return 1
  systemctl restart "$(xr_unit "$1")" && sleep 1 && systemctl is-active --quiet "$(xr_unit "$1")"
}

# xr_port PROTO ws|hu|grpc: the inbound's port on 127.0.0.1.
xr_port() {
  local v="XR_PORT_${1^^}_"
  case "$2" in ws) v+="WS" ;; hu) v+="HU" ;; grpc) v+="GRPC" ;; *) return 1 ;; esac
  echo "${!v}"
}

# Rebuild every protocol's folder from the active accounts. When only the
# user lists changed (an account created, deleted, renewed, expired or
# IP-locked), the running Xray of that protocol gets the same change
# through its API: nobody is disconnected. A removed user cannot open new
# connections; ones already open run until the client closes them. An Xray
# is restarted only when something else in its folder changed (a new panel
# version) or the API call failed, and only that protocol's customers
# reconnect. Bulk callers set XR_DEFER_SYNC=1 and sync once at the end.
xr_sync() {
  [[ -n "${XR_DEFER_SYNC:-}" ]] && return 0
  xr_installed || return 0
  acc_locked _xr_sync "$@"
}
# _xr_sync [PROTO]: every protocol is synced; with PROTO only that one's
# result counts, so a caller changing a VMess account is not told it failed
# (and rolls back) because VLESS could not be applied at the same time.
_xr_sync() {
  local rows p rc=0 only="${1:-}"
  # A failed read is not "no accounts": that would log every customer out.
  if ! rows=$(db_query "SELECT protocol, username, secret FROM accounts
                        WHERE protocol IN (${XR_PROTOS_SQL}) AND status='active'
                        ORDER BY id;" $'\x1f'); then
    echo "xr_sync: could not read the account database; Xray config left unchanged" >&2
    return 1
  fi
  for p in $XR_PROTOS; do
    # The routing client (see _xr_routing_write) after the accounts.
    _xr_sync_one "$p" "${rows}"$'\n'"${p}"$'\x1f'"${XR_ROUTE_USER}"$'\x1f'"$(_xr_routing_write "$p")" \
      || [[ -n "$only" && "$only" != "$p" ]] || rc=1
  done
  return $rc
}

# _xr_sync_one PROTO ROWS
_xr_sync_one() {
  local proto="$1" rows="$2" dir unit tmp old f same=1 sum only_users=1 files main
  dir=$(xr_dir "$proto"); unit=$(xr_unit "$proto")
  files=$(xr_conf_files "$proto"); main="${proto}.json"
  mkdir -p "$dir"; chmod 755 "$dir"
  tmp=$(mktemp -d "${XR_CONF_DIR}/.${proto}.XXXXXX") || return 1
  for f in $files; do
    if [[ "$f" == "$main" ]]; then xr_render "$proto" "$f" "$rows" >"${tmp}/${f}"
    else
      # An operator's file that is not a JSON object cannot be merged: the
      # panel's defaults replace it, and the file is kept aside.
      if [[ -s "${dir}/${f}" ]] && ! jq -e 'type == "object"' "${dir}/${f}" >/dev/null 2>&1; then
        cp -f "${dir}/${f}" "${dir}/${f}.rejected"
        echo "xr_sync: ${dir}/${f} is not valid JSON; the panel's defaults are in use, the file is ${dir}/${f}.rejected" >&2
      fi
      xr_routing_file "$proto" "$f" "${dir}/${f}" >"${tmp}/${f}"
    fi
    if [[ ! -s "${tmp}/${f}" ]]; then
      rm -rf "$tmp"; echo "xr_sync: could not build ${proto}/${f}" >&2; return 1
    fi
    cmp -s "${tmp}/${f}" "${dir}/${f}" || same=0
  done
  if (( same )); then
    rm -rf "$tmp"
    # The database asks for the running files again (a failed change was
    # rolled back): a failed config remembered below no longer applies, and
    # the same request (the website retrying it) may be tried once more.
    rm -f "${dir}/.failed.sum"
    # The files are current, but a sync stopped between writing them and
    # telling Xray (Ctrl-C, a killed API call): the running Xray may still
    # have the old users. Without this, every later sync saw "no change" and
    # a deleted customer kept access until Xray restarted for another reason.
    if [[ -f "${dir}/.apply-pending" ]]; then
      systemctl try-restart "$unit" >/dev/null 2>&1
      rm -f "${dir}/.apply-pending"
    fi
    return 0
  fi
  # The very files Xray could not run with last time (see below): not again.
  sum=$(cd "$tmp" && cat $files | sha256sum | cut -d' ' -f1)
  if [[ -f "${dir}/.failed.sum" && "$(cat "${dir}/.failed.sum" 2>/dev/null)" == "$sum" ]]; then
    rm -rf "$tmp"; return 1
  fi
  # "xray run -test" (as root) creates the log files when they are missing,
  # root-owned: the xray user could then not open them and Xray would not
  # start. Create them for it first.
  for f in "$XR_ACCESS_LOG" "$XR_ERROR_LOG"; do
    [[ -e "$f" ]] || { touch "$f" && chown xray:xray "$f" 2>/dev/null && chmod 640 "$f"; }
  done
  # shellcheck disable=SC2046 # xr_conf_args: one word per -config argument
  if ! XRAY_LOCATION_ASSET="$XR_ASSETS" "$XR_BIN" run -test $(xr_conf_args "$tmp" "$proto") >/dev/null 2>&1; then
    # The operator's routing (outbounds.json, rules.json) may be what Xray
    # refuses: account changes must not stop over it. The panel's defaults
    # are used instead and the refused files kept aside (*.rejected).
    for f in outbounds.json rules.json; do xr_routing_file "$proto" "$f" "" default >"${tmp}/${f}"; done
    # shellcheck disable=SC2046 # xr_conf_args: one word per -config argument
    if ! XRAY_LOCATION_ASSET="$XR_ASSETS" "$XR_BIN" run -test $(xr_conf_args "$tmp" "$proto") >/dev/null 2>&1; then
      rm -rf "$tmp"; echo "xr_sync: Xray rejected the new ${proto} config; the old one is kept" >&2; return 1
    fi
    for f in outbounds.json rules.json; do
      [[ -f "${dir}/${f}" ]] && cp -f "${dir}/${f}" "${dir}/${f}.rejected"
    done
    echo "xr_sync: Xray refused the ${proto} routing (outbounds.json/rules.json); the panel's defaults are in use, the refused files are ${dir}/*.rejected" >&2
    sum=$(cd "$tmp" && cat $files | sha256sum | cut -d' ' -f1)
  fi
  old=""
  if [[ -s "${dir}/${main}" ]]; then
    old=$(mktemp -d) || { rm -rf "$tmp"; return 1; }
    for f in $files; do [[ -f "${dir}/${f}" ]] && cp -f "${dir}/${f}" "${old}/${f}"; done
    for f in outbounds.json rules.json; do cmp -s "${tmp}/${f}" "${old}/${f}" || only_users=0; done
  else
    only_users=0
  fi
  : >"${dir}/.apply-pending"
  for f in $files; do
    chown root:xray "${tmp}/${f}" 2>/dev/null; chmod 640 "${tmp}/${f}"
    mv -f "${tmp}/${f}" "${dir}/${f}"
  done
  rm -rf "$tmp"
  # A stopped Xray reads the new files when it starts.
  if systemctl is-active --quiet "$unit"; then
    if (( ! only_users )) || ! xr_api_apply "$proto" "${old}/${main}" "${dir}/${main}"; then
      systemctl try-restart "$unit" >/dev/null 2>&1
      # "xray run -test" binds no port: a port taken since only shows now,
      # and Xray then exits. Put the previous files back so this protocol's
      # customers are not left without Xray, and remember the failed ones so
      # the minute job does not try them again.
      sleep 2
      if [[ -n "$old" ]] && ! systemctl is-active --quiet "$unit"; then
        printf '%s\n' "$sum" >"${dir}/.failed.sum"
        for f in $files; do
          [[ -f "${old}/${f}" ]] && { cp -f "${old}/${f}" "${dir}/${f}"; chown root:xray "${dir}/${f}" 2>/dev/null; chmod 640 "${dir}/${f}"; }
        done
        systemctl restart "$unit" >/dev/null 2>&1
        rm -rf "$old"; rm -f "${dir}/.apply-pending"
        echo "xr_sync: ${unit} did not start with the new config; the previous one is back (journalctl -u ${unit})" >&2
        return 1
      fi
    fi
  fi
  rm -f "${dir}/.failed.sum" "${dir}/.apply-pending"
  [[ -n "$old" ]] && rm -rf "$old"
  return 0
}

# xr_api PROTO COMMAND [ARGS...] on that protocol's Xray. The flags go before
# the arguments, or Go's flag parser would take them for email addresses.
xr_api() {
  local p="$1" c="$2"; shift 2
  "$XR_BIN" api "$c" --server="unix://$(xr_sock "$p")" -t 5 "$@"
}

# Bring the running Xray of PROTO from config OLD to config NEW through the
# API. Fails (and the caller restarts it) unless only client lists differ and
# every changed inbound ends up with exactly the users NEW lists.
xr_api_apply() {
  local proto="$1" old="$2" new="$3" plan tag emails add n=0
  [[ -S "$(xr_sock "$proto")" && -s "$old" ]] || return 1
  # Anything besides the users changed: only a restart applies that.
  [[ "$(jq -cS 'del(.inbounds[].settings.clients)' "$old" 2>/dev/null)" == \
     "$(jq -cS 'del(.inbounds[].settings.clients)' "$new" 2>/dev/null)" ]] || return 1
  # Per inbound: the emails to remove (gone, or the secret changed) and the
  # inbound with only the clients to add (new, or the secret changed).
  plan=$(jq -nc --slurpfile o "$old" --slurpfile n "$new" '
    [$n[0].inbounds[] as $ni
     | ([$o[0].inbounds[] | select(.tag == $ni.tag)][0].settings.clients // []) as $oc
     | ($ni.settings.clients // []) as $nc
     | {tag: $ni.tag,
        rm:  [$oc[] | . as $c | select(($nc | index([$c])) == null) | .email],
        add: ($ni | .settings.clients = [$nc[] | . as $c | select(($oc | index([$c])) == null)])}
     | select((.rm | length) > 0 or (.add.settings.clients | length) > 0)]') || return 1
  [[ "$plan" == "[]" ]] && return 0
  while IFS=$'\t' read -r tag emails; do
    [[ -n "$emails" ]] || continue
    local -a em; read -ra em <<<"$emails"
    xr_api "$proto" rmu -tag="$tag" "${em[@]}" >/dev/null 2>&1 || return 1
  done < <(jq -r '.[] | [.tag, (.rm | join(" "))] | @tsv' <<<"$plan")
  add=$(mktemp --suffix=.json) || return 1
  jq -c '{inbounds: [.[] | select((.add.settings.clients | length) > 0) | .add]}' <<<"$plan" >"$add"
  if [[ "$(jq '.inbounds | length' "$add")" != "0" ]]; then
    # adu exits 0 even when an inbound is refused: the check below counts.
    xr_api "$proto" adu "$add" >/dev/null 2>&1 || { rm -f "$add"; return 1; }
  fi
  rm -f "$add"
  # Every inbound touched must now hold exactly NEW's users, each with
  # NEW's UUID/password: rmu and adu exit 0 on failure, so a changed
  # secret whose rmu failed (adu then refused as "exists") left the old
  # one working while the emails alone still matched.
  while IFS= read -r tag; do
    [[ "$(xr_api "$proto" inbounduser -tag="$tag" 2>/dev/null \
          | jq -c '[.users[]? | [.email, (.account.id // .account.password)]] | sort')" == \
       "$(jq -c --arg t "$tag" '[.inbounds[] | select(.tag == $t) | .settings.clients[]? | [.email, (.id // .password)]] | sort' "$new")" ]] \
      || return 1
    n=$(( n + 1 ))
  done < <(jq -r '.[].tag' <<<"$plan")
  (( n > 0 ))
}

# ---- ACCOUNTS ----
# Account notes (accounts.note) that keep an account 'suspended':
#   iplimit-until:<epoch>  Limit IP lock; xp-xray lifts it at that time
#   quota                  traffic quota used up (quota-xray); lifted by a
#                          renewal, a higher quota or a usage reset
#   locked                 locked by the operator (menu or API); lifted only
#                          by an unlock
XR_GB=1073741824

# xr_create_at PROTO USER SECRET LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL] [QUOTA_GB]
xr_create_at() { acc_locked _xr_create_at "$@"; }
_xr_create_at() {
  local proto="$1" user="$2" secret="$3" limit_ip="$4" exp_epoch="$5" detail="${6:-}" quota="${7:-0}"
  # shellcheck disable=SC2034  # read by db_insert_account
  [[ "$detail" == "trial "* ]] && local ACC_KIND=TRIAL
  xr_proto_ok "$proto" || { err "unknown protocol" >&2; return 1; }
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  xr_valid_secret "$proto" "$secret" || { err "invalid UUID/password" >&2; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  [[ "$exp_epoch" =~ ^[0-9]{1,12}$ ]] || { err "invalid expiry" >&2; return 1; }
  [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  if xr_user_taken "$proto" "$user"; then err "username '$user' already exists" >&2; return 9; fi
  if xr_secret_taken "$proto" "$secret"; then err "that UUID/password is already used" >&2; return 8; fi
  # A deleted account of the same name makes room (one row per name), but
  # is put back as it was when the new one cannot be made: Recovery would
  # have lost it.
  local w keep
  w="protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'"
  keep=$(db_query "SELECT 'INSERT INTO accounts(id,protocol,username,secret,quota_bytes,used_bytes,limit_ip,expired_at,status,created_at,updated_at,note,created_by,kind) VALUES('
                    || quote(id) || ',' || quote(protocol) || ',' || quote(username) || ',' || quote(secret) || ','
                    || quote(quota_bytes) || ',' || quote(used_bytes) || ',' || quote(limit_ip) || ',' || quote(expired_at) || ','
                    || quote(status) || ',' || quote(created_at) || ',' || quote(updated_at) || ',' || quote(note) || ','
                    || quote(created_by) || ',' || quote(kind) || ');'
                   FROM accounts WHERE ${w} AND status='deleted';")
  db_purge_deleted "$proto" "$user"
  if ! db_insert_account "$proto" "$user" "$secret" "$(( 10#$quota * XR_GB ))" "$(( 10#$limit_ip ))" "$exp_epoch"; then
    [[ -n "$keep" ]] && db_exec "$keep"
    err "database insert failed; account not created" >&2; return 1
  fi
  if ! xr_sync "$proto"; then
    # Never tell the operator "created" for an account Xray does not have.
    db_exec "DELETE FROM accounts WHERE ${w} AND status='active';
             ${keep}"
    err "Xray did not accept the new config; account not created" >&2; return 1
  fi
  db_audit "create" "$proto" "$user" "$detail"
  return 0
}

xr_delete() { acc_locked _xr_delete "$@"; }
_xr_delete() {
  local proto="$1" user="$2" prev
  xr_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  prev=$(db_get_field "$proto" "$user" "status")
  db_set_status "$proto" "$user" "deleted" || { err "database update failed; account not deleted" >&2; return 1; }
  if ! xr_sync "$proto"; then
    db_set_status "$proto" "$user" "${prev:-active}"
    err "Xray did not accept the new config; account not deleted" >&2; return 1
  fi
  db_audit "delete" "$proto" "$user" ""
  return 0
}

# xr_renew PROTO USER DAYS [QUOTA_GB]
# Prints the new expiry (epoch). A renewal starts a new period: the traffic
# used is reset (and the quota set, when given), and an expired, IP-locked
# or quota-locked account is active again. One locked by the operator stays
# locked.
xr_renew() { acc_locked _xr_renew "$@"; }
_xr_renew() {
  local proto="$1" user="$2" days="$3" quota="${4:-}" cur now base new qsql=""
  xr_proto_ok "$proto" || return 1
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
    qsql=", quota_bytes=$(( 10#$quota * XR_GB ))"
  fi
  cur=$(db_get_field "$proto" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  # An expired account back to active: Xray keeps one client per secret
  # (the lowest id), so a shared one would push another customer out.
  if [[ "$(db_get_field "$proto" "$user" "status")" == expired ]] \
     && xr_secret_taken "$proto" "$(db_get_field "$proto" "$user" "secret")" "$user"; then
    err "its UUID/password is used by another account" >&2; return 8
  fi
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  # One statement: as two, a failed second one (database locked) left the
  # row suspended with its note cleared, and no job ever lifted it.
  db_exec "UPDATE accounts SET used_bytes=0${qsql}, expired_at=${new},
             note=CASE WHEN note='locked' THEN note ELSE '' END,
             status=CASE WHEN note='locked' THEN 'suspended' ELSE 'active' END,
             updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  xr_sync "$proto" >&2 || { err "the new expiry is saved, but Xray did not reload; run: xray-sync" >&2; }
  db_audit "renew" "$proto" "$user" "+$((10#$days))d${quota:+ quota=${quota}GB}"
  echo "$new"
  return 0
}

# One account's row as "status<US>note<US>expired_at"; empty if none.
_xr_row() {
  db_query "SELECT status, note, expired_at FROM accounts WHERE protocol='$(sql_escape "$1")'
              AND username='$(sql_escape "$2")' AND status!='deleted';" $'\x1f'
}

# xr_lock PROTO USER: the account stops working until xr_unlock.
xr_lock() { acc_locked _xr_lock "$@"; }
_xr_lock() {
  local proto="$1" user="$2" row st
  xr_proto_ok "$proto" || return 1
  row=$(_xr_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ _ <<<"$row"
  [[ "$st" == "expired" ]] && { err "account has expired" >&2; return 1; }
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status IN ('active','suspended');" || return 1
  xr_sync "$proto" || { err "locked in the database, but Xray did not take it; run: xray-sync" >&2; return 1; }
  db_audit "lock" "$proto" "$user" ""
}

# xr_unlock PROTO USER: lifts any lock (operator, Limit IP or quota; a
# quota lock comes back at the next check unless the usage is reset).
xr_unlock() { acc_locked _xr_unlock "$@"; }
_xr_unlock() {
  local proto="$1" user="$2" row st exp
  xr_proto_ok "$proto" || return 1
  row=$(_xr_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ exp <<<"$row"
  if [[ "$st" == "expired" || ! "$exp" =~ ^[0-9]{1,12}$ ]] || (( 10#$exp <= $(date +%s) )); then
    err "account has expired; renew it instead" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status='suspended';" || return 1
  xr_sync "$proto" || { err "unlocked in the database, but Xray did not take it; run: xray-sync" >&2; return 1; }
  db_audit "unlock" "$proto" "$user" ""
}

# xr_set_secret PROTO USER SECRET: a new UUID (VMess/VLESS) or password.
xr_set_secret() { acc_locked _xr_set_secret "$@"; }
_xr_set_secret() {
  local proto="$1" user="$2" secret="$3" old
  xr_proto_ok "$proto" || return 1
  xr_valid_secret "$proto" "$secret" || { err "invalid UUID/password" >&2; return 8; }
  old=$(db_get_field "$proto" "$user" "secret")
  [[ -n "$old" ]] && db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  [[ "$old" == "$secret" ]] && return 0
  xr_secret_taken "$proto" "$secret" && { err "that UUID/password is already used" >&2; return 8; }
  db_exec "UPDATE accounts SET secret='$(sql_escape "$secret")', updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'
             AND status!='deleted';" || return 1
  if ! xr_sync "$proto"; then
    db_exec "UPDATE accounts SET secret='$(sql_escape "$old")' WHERE protocol='$(sql_escape "$proto")'
               AND username='$(sql_escape "$user")' AND status!='deleted';"
    err "Xray did not accept the new config; nothing changed" >&2; return 1
  fi
  db_audit "modify" "$proto" "$user" "secret"
}

# xr_set_limitip PROTO USER|"*" N: "*" sets every account of PROTO. Under
# the account lock like every other change: limit-ip-xray (also locked)
# locked an account with the old limit right after the new one was set.
xr_set_limitip() { acc_locked _xr_set_limitip "$@"; }
_xr_set_limitip() {
  local proto="$1" user="$2" n="$3" where
  xr_proto_ok "$proto" || return 1
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_audit "limitip" "$proto" "$user" "ip=$(( 10#$n ))"
}

# xr_set_quota PROTO USER|"*" GB RESET(yes|no): 0 GB = unlimited. A quota
# lock is lifted when the account is back under its quota.
xr_set_quota() { acc_locked _xr_set_quota "$@"; }
_xr_set_quota() {
  local proto="$1" user="$2" gb="$3" reset="${4:-no}" where n
  xr_proto_ok "$proto" || return 1
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  n=$(db_query "BEGIN IMMEDIATE;
                UPDATE accounts SET quota_bytes=$(( 10#$gb * XR_GB ))$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
                  updated_at=strftime('%s','now') WHERE ${where};
                UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
                WHERE ${where} AND status='suspended' AND note='quota'
                  AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');
                SELECT changes();
                COMMIT;") || { err "database update failed" >&2; return 1; }
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) && { xr_sync "$proto" || return 1; }
  db_audit "quota" "$proto" "$user" "${gb}GB reset=${reset}"
}

# xr_set_expiry PROTO USER EPOCH: the expiry set to EPOCH, in the future
# (the API's negative days). xp-xray enforces it; nothing to sync.
xr_set_expiry() { acc_locked _xr_set_expiry "$@"; }
_xr_set_expiry() {
  local proto="$1" user="$2" new="$3"
  xr_proto_ok "$proto" || return 1
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  db_exec "UPDATE accounts SET expired_at=$(( 10#$new )), updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")' AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "expiry" "$proto" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# xr_ban PROTO USER UNTIL: locked until the epoch UNTIL, as a Limit IP lock
# (xp-xray lifts it then). An account already banned gets the new time;
# one locked otherwise (operator, quota) or expired is left alone (return 3).
xr_ban() { acc_locked _xr_ban "$@"; }
_xr_ban() {
  local proto="$1" user="$2" until="$3" row st note w
  xr_proto_ok "$proto" || return 1
  [[ "$until" =~ ^[0-9]{1,12}$ ]] || { err "invalid ban time" >&2; return 1; }
  w="protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'"
  row=$(_xr_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st note _ <<<"$row"
  if [[ "$st" == suspended && "$note" == iplimit-until:* ]]; then
    db_exec "UPDATE accounts SET note='iplimit-until:$(( 10#$until ))', updated_at=strftime('%s','now')
             WHERE ${w} AND status='suspended' AND note LIKE 'iplimit-until:%';" || return 1
  else
    [[ "$st" == active ]] || { err "account is locked or expired" >&2; return 3; }
    db_exec "UPDATE accounts SET status='suspended', note='iplimit-until:$(( 10#$until ))',
               updated_at=strftime('%s','now') WHERE ${w} AND status='active';" || return 1
    if ! xr_sync "$proto"; then
      db_exec "UPDATE accounts SET status='active', note='' WHERE ${w} AND note LIKE 'iplimit-until:%';"
      err "Xray did not accept the new config; not banned" >&2; return 1
    fi
  fi
  db_audit "ban" "$proto" "$user" "until=$(date -d "@$until" '+%Y-%m-%d %H:%M')"
}

# xr_recover PROTO USER EPOCH: an expired or deleted account ("RECOVERY")
# active again until EPOCH, its traffic at 0 and any lock lifted. A deleted
# one only if its name and UUID/password are still free.
xr_recover() { acc_locked _xr_recover "$@"; }
_xr_recover() {
  local proto="$1" user="$2" new="$3" w st sec
  xr_proto_ok "$proto" || return 1
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  w="protocol='$(sql_escape "$proto")' AND username='$(sql_escape "$user")'"
  st=$(db_query "SELECT status FROM accounts WHERE ${w};")
  case "$st" in
    expired)
      xr_secret_taken "$proto" "$(db_query "SELECT secret FROM accounts WHERE ${w};")" "$user" \
        && { err "its UUID/password is used by another account" >&2; return 8; } ;;
    deleted)
      xr_user_taken "$proto" "$user" && { err "username ${user} is used by another account" >&2; return 9; }
      sec=$(db_query "SELECT secret FROM accounts WHERE ${w};")
      xr_secret_taken "$proto" "$sec" && { err "its UUID/password is used by another account" >&2; return 8; } ;;
    *) err "${user} is not expired or deleted" >&2; return 3 ;;
  esac
  # Kept for the rollback: a failed recover put back only the status, and
  # left the new expiry (a second recover then counted from it: 60 days for
  # 30), the traffic at 0 and an operator's lock note gone.
  local o_exp o_used o_note
  IFS='|' read -r o_exp o_used o_note < <(db_query "SELECT expired_at, used_bytes, quote(note) FROM accounts WHERE ${w};")
  [[ "$o_exp" =~ ^[0-9]+$ && "$o_used" =~ ^[0-9]+$ && -n "$o_note" ]] || { err "database read failed" >&2; return 1; }
  db_exec "UPDATE accounts SET used_bytes=0, expired_at=$(( 10#$new )), note='', status='active',
             updated_at=strftime('%s','now') WHERE ${w} AND status='${st}';" \
    || { err "database update failed" >&2; return 1; }
  if ! xr_sync "$proto"; then
    db_exec "UPDATE accounts SET status='${st}', expired_at=${o_exp}, used_bytes=${o_used}, note=${o_note} WHERE ${w};"
    err "Xray did not accept the new config; account not recovered" >&2; return 1
  fi
  db_audit "recover" "$proto" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# ---- SHARE LINKS ----
xr_urlenc() { jq -rn --arg v "$1" '$v | @uri'; }
xr_b64() { printf '%s' "$1" | base64 -w0; }

# vmess:// is base64 of the v2rayN JSON, laid out as Potato Tunneling's
# (pretty-printed, these keys in this order); EXTRA (JSON) is appended.
# xr_vmess_link NAME ID PORT NET PATH TLS(tls|none) [EXTRA]
xr_vmess_link() {
  local name="$1" id="$2" port="$3" net="$4" path="$5" tls="$6" extra="${7:-}" d json
  [[ -n "$extra" ]] || extra='{}'
  d=$(get_domain)
  # The UUID in jq's environment, not on its command line (see api-exec).
  json=$(VPNAUTO_SECRET="$id" jq -n --arg ps "$name" --arg add "$d" --arg port "$port" \
    --arg net "$net" --arg path "$path" --arg tls "$tls" --argjson extra "$extra" \
    '{v: "2", ps: $ps, add: $add, port: $port, id: $ENV.VPNAUTO_SECRET, aid: "0", net: $net, path: $path,
      type: "none", host: $add, sni: $add, tls: $tls} + $extra')
  echo "vmess://$(printf '%s\n' "$json" | base64 -w0)"
}

# The certificate HAProxy serves on every TLS port, whatever the SNI.
XR_TLS_PEM="/usr/sbin/vpnauto/cert/cert.pem"

# How an app checks that certificate, as "key=value" pairs (one per line).
# Customers often swap the SNI for a bug host, which the certificate does
# not match. Apps on an Xray core older than v26.2.6 skip the check with
# allowInsecure=1; newer cores refuse allowInsecure and need instead:
#  - vcn=<domain>: verify the certificate against that name, whatever the
#    SNI. Needs a CA-signed certificate (Let's Encrypt), and survives its
#    renewals.
#  - pcs=<sha256>: pin this exact certificate. Used for a self-signed one,
#    which vcn cannot accept. A new certificate (Let's Encrypt issued later)
#    breaks these links in new apps: hand out the links again.
# Xray's advice is to send allowInsecure together with pcs/vcn.
xr_tls_check() {
  local d="$1" pin
  echo "allowInsecure=1"
  if openssl verify -untrusted "$XR_TLS_PEM" "$XR_TLS_PEM" >/dev/null 2>&1; then
    echo "vcn=${d}"
  elif pin=$(openssl x509 -in "$XR_TLS_PEM" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1) \
       && [[ "$pin" =~ ^[0-9a-f]{64}$ && "$pin" != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]]; then
    echo "pcs=${pin}"
  fi
}

# Prints "KEY|LINK" lines for one account, KEY being the API's link field:
# tls, none (WebSocket), grpc, uptls, upntls (HTTPUpgrade). Trojan has no
# plain links (tls, grpc, uptls only). The links are Potato Tunneling's, plus
# what lets a bug-host SNI pass the certificate check (xr_tls_check) on the
# TLS ones.
xr_links() {
  local proto="$1" user="$2" secret="$3"
  local d path hp gs tlsq tlsj
  d=$(get_domain); path=$(xr_ws_path "$proto"); hp=$(xr_hu_path "$proto")
  gs=$(xr_grpc_service "$proto")
  # The same check as a query string and as JSON (VMess links).
  tlsq=$(xr_tls_check "$d" | while IFS='=' read -r k v; do printf '&%s=%s' "$k" "$(xr_urlenc "$v")"; done)
  tlsj=$(xr_tls_check "$d" | jq -Rnc '[inputs | capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}] | add // {}')
  case "$proto" in
    vmess)
      echo "tls|$(xr_vmess_link "$user" "$secret" 443 ws "$path" tls "$tlsj")"
      echo "none|$(xr_vmess_link "$user" "$secret" 80 ws "$path" none)"
      echo "grpc|$(xr_vmess_link "$user" "$secret" 443 grpc "$gs" tls "$tlsj")"
      echo "uptls|$(xr_vmess_link "$user" "$secret" 443 httpupgrade "$hp" tls "$tlsj")"
      echo "upntls|$(xr_vmess_link "$user" "$secret" 80 httpupgrade "$hp" none)"
      ;;
    vless)
      local b="vless://${secret}@${d}"
      echo "tls|${b}:443?path=${path}&security=tls&encryption=none&host=${d}&type=ws&sni=${d}${tlsq}#${user}"
      echo "none|${b}:80?path=${path}&security=none&encryption=none&host=${d}&type=ws#${user}"
      echo "grpc|${b}:443?mode=gun&security=tls&encryption=none&type=grpc&serviceName=${gs}&sni=${d}${tlsq}#${user}"
      echo "uptls|${b}:443?path=${hp}&security=tls&encryption=none&host=${d}&type=httpupgrade&sni=${d}${tlsq}#${user}"
      echo "upntls|${b}:80?path=${hp}&security=none&encryption=none&host=${d}&type=httpupgrade#${user}"
      ;;
    trojan)
      local b="trojan://${secret}@${d}"
      echo "tls|${b}:443?path=${path}&security=tls&host=${d}&type=ws&sni=${d}${tlsq}#${user}"
      echo "grpc|${b}:443?mode=gun&security=tls&type=grpc&serviceName=${gs}&sni=${d}${tlsq}#${user}"
      echo "uptls|${b}:443?path=${hp}&security=tls&host=${d}&type=httpupgrade&sni=${d}${tlsq}#${user}"
      ;;
  esac
}

# The link of one KEY (see xr_links), or nothing.
xr_link() { xr_links "$1" "$2" "$3" | sed -n "s/^$4|//p"; }

# The expiry as accounts show it: the date, and the time too for a trial.
xr_exp_disp() {
  local e="$1"
  [[ "$e" =~ ^[0-9]+$ ]] || { echo "-"; return; }
  if [[ "${2:-}" == trial ]]; then date -d "@${e}" '+%Y-%m-%d %H:%M'
  else date -d "@${e}" +%Y-%m-%d; fi
}

# One account's details, as Potato Tunneling prints them ("Check Config" and
# after Create or Trial): its rules and titles (acc_cline, acc_ctitle in
# account.sh), blank lines and label widths.
# xr_print_cli PROTO USER SECRET EXPIRY_EPOCH [trial]
# SlowDNS, once it is set up: what the customer's app needs besides the
# link (HTTP Custom: V2Ray with DNSTT/SlowDNS on). As on the SSH account.
# xr_sd_kv [WIDTH]
xr_sd_kv() {
  local key ns
  xr_sd_on || return 0
  key=$(sd_pubkey); ns=$(sd_nsdomain)
  pt_kv "NameServer" "${ns:-not set}" "${1:-13}"
  pt_kv "PUB Key" "$key" "${1:-13}"
}

xr_print_cli() {
  local proto="$1" user="$2" secret="$3" exp="$4" kind="${5:-}"
  local d city isp nc
  d=$(get_domain); city=$(server_city); isp=$(server_isp); nc=$(pt_esc "$NC")
  acc_cbrand
  case "$proto" in
    vmess)
      acc_ctitle "XRAY VMESS" "$nc"
      acc_cline
      echo ""
      echo " VMESS"
      echo ""
      pt_kv "Remarks" "$user"
      pt_kv "CITY" "$city"
      pt_kv "ISP" "$isp"
      pt_kv "Domain" "$d"
      pt_kv "Port TLS" "443,8443"
      pt_kv "Port none TLS" "80,8080"
      pt_kv "Port any" "2052,2053,8880"
      pt_kv "id" "$secret"
      pt_kv "alterId" "0"
      pt_kv "Security" "auto"
      pt_kv "network" "ws,grpc,upgrade"
      pt_kv "path ws" "/vmess - /whatever"
      pt_kv "serviceName" "vmess"
      pt_kv "path upgrade" "/upvmess"
      xr_sd_kv
      echo ""
      acc_cline
      printf ' %-17s : %s\n' "link TLS" "$(xr_link vmess "$user" "$secret" tls)"
      acc_cline
      printf ' %-17s : %s\n' "link none TLS" "$(xr_link vmess "$user" "$secret" none)"
      acc_cline
      printf ' %-17s : %s\n' "link GRPC" "$(xr_link vmess "$user" "$secret" grpc)"
      acc_cline
      printf ' %-17s : %s\n' "link Upgrade TLS" "$(xr_link vmess "$user" "$secret" uptls)"
      acc_cline
      printf ' %-17s : %s\n' "link Upgrade nTLS" "$(xr_link vmess "$user" "$secret" upntls)"
      ;;
    vless)
      acc_ctitle "XRAY VLESS" "$nc"
      acc_cline
      echo ""
      echo " VLESS"
      echo ""
      pt_kv "Remarks" "$user"
      pt_kv "CITY" "$city"
      pt_kv "ISP" "$isp"
      pt_kv "Domain" "$d"
      pt_kv "Port TLS" "443,8443"
      pt_kv "Port none TLS" "80,8080"
      pt_kv "Port any" "2052,2053,8880"
      pt_kv "id" "$secret"
      pt_kv "Encryption" "none"
      pt_kv "Network" "ws,grpc,upgrade"
      pt_kv "Path ws" "/vless"
      pt_kv "serviceName" "vless"
      pt_kv "Path upgrade" "/upvless"
      xr_sd_kv
      echo ""
      acc_cline
      printf ' %-16s : %s\n' "Link TLS" "$(xr_link vless "$user" "$secret" tls)"
      acc_cline
      printf ' %-16s : %s\n' "Link none TLS" "$(xr_link vless "$user" "$secret" none)"
      acc_cline
      printf ' %-16s : %s\n' "Link GRPC" "$(xr_link vless "$user" "$secret" grpc)"
      acc_cline
      printf ' %-16s : %s\n' "Link Upgrade TLS" "$(xr_link vless "$user" "$secret" uptls)"
      acc_cline
      printf ' %s: %s\n' "Link Upgrade nTLS" "$(xr_link vless "$user" "$secret" upntls)"
      ;;
    trojan)
      acc_ctitle "TROJAN" "                 ${nc}"
      acc_cline
      echo ""
      echo " TROJAN"
      echo ""
      pt_kv "Remarks" "$user" 12
      pt_kv "CITY" "$city" 12
      pt_kv "ISP" "$isp" 12
      pt_kv "Domain" "$d" 12
      pt_kv "Port" "443,8443" 12
      pt_kv "Port any" "2052,2053,8880" 12
      pt_kv "Key" "$secret" 12
      pt_kv "Network" "ws,grpc,upgrade" 12
      pt_kv "Path ws" "/trojan" 12
      pt_kv "serviceName" "trojan" 12
      pt_kv "Path upgrade" "/uptrojan" 12
      xr_sd_kv 12
      echo ""
      acc_cline
      printf ' %-11s : %s\n' "Link WS" "$(xr_link trojan "$user" "$secret" tls)"
      acc_cline
      printf ' %-11s : %s\n' "Link GRPC" "$(xr_link trojan "$user" "$secret" grpc)"
      acc_cline
      printf ' %s: %s\n' "Link Upgrade" "$(xr_link trojan "$user" "$secret" uptls)"
      ;;
  esac
  acc_cline
  printf '%s         Expired  :  %s\n' "$(pt_esc "$PT_HDR")" "$(xr_exp_disp "$exp" "$kind")"
  acc_cline
  echo ""
}

# The same for Telegram (HTML).
# xr_tg_text PROTO USER SECRET EXPIRY_EPOCH [trial]
xr_tg_text() {
  local proto="$1" user="$2" secret="$3" exp="$4" kind="${5:-}"
  local d title key link label
  d=$(get_domain)
  case "$proto" in vmess) title="XRAY VMESS" ;; vless) title="XRAY VLESS" ;; *) title="TROJAN" ;; esac
  [[ "$kind" == trial ]] && title="${title} TRIAL"
  cat <<EOF
<b>————————————————————</b>
<b>$(html_escape "$(get_brand)")</b>
<b>${title}</b>
<b>————————————————————</b>
<b>Remarks :</b> <code>$(html_escape "$user")</code>
<b>CITY    :</b> $(html_escape "$(server_city)")
<b>ISP     :</b> $(html_escape "$(server_isp)")
<b>Domain  :</b> <code>$(html_escape "$d")</code>
EOF
  if [[ "$proto" == trojan ]]; then
    printf '<b>Port    :</b> 443,8443\n<b>Port any:</b> 2052,2053,8880\n<b>Key     :</b> <code>%s</code>\n' "$(html_escape "$secret")"
  else
    printf '<b>Port TLS     :</b> 443,8443\n<b>Port none TLS:</b> 80,8080\n<b>Port any     :</b> 2052,2053,8880\n<b>id           :</b> <code>%s</code>\n' "$(html_escape "$secret")"
  fi
  printf '<b>Network :</b> ws,grpc,upgrade\n<b>Path ws :</b> %s\n<b>serviceName :</b> %s\n<b>Path upgrade :</b> %s\n' \
    "$(xr_ws_path "$proto")" "$(xr_grpc_service "$proto")" "$(xr_hu_path "$proto")"
  local npk="" ns; xr_sd_on && npk=$(sd_pubkey)
  if [[ -n "$npk" ]]; then
    ns=$(sd_nsdomain)
    echo "<b>NameServer :</b> <code>$(html_escape "${ns:-not set}")</code>"
    echo "<b>PUB Key    :</b> <code>$(html_escape "$npk")</code>"
  fi
  echo "<b>————————————————————</b>"
  while IFS='|' read -r key link; do
    [[ -z "$link" ]] && continue
    case "$key" in
      tls) [[ "$proto" == trojan ]] && label="Link WS" || label="Link TLS" ;;
      none) label="Link none TLS" ;; grpc) label="Link GRPC" ;;
      uptls) [[ "$proto" == trojan ]] && label="Link Upgrade" || label="Link Upgrade TLS" ;;
      upntls) label="Link Upgrade nTLS" ;; *) label="$key" ;;
    esac
    printf '<b>%s :</b>\n<code>%s</code>\n' "$label" "$(html_escape "$link")"
  done < <(xr_links "$proto" "$user" "$secret")
  echo "<b>————————————————————</b>"
  echo "<b>Expired :</b> $(xr_exp_disp "$exp" "$kind")"
}
