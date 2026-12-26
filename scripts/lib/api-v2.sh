#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Root side of the website API's /vps/new/ routes (Potato
#              Tunneling's "API 2.9"), sourced by api-exec
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# api-exec runs "v2-ACTION JSON": the HTTP side (api-setup's server) has
# checked the request and sends its fields as one JSON object; they are
# checked again here. The answer is api-exec's {"http","code","message",
# "data"}; the server wraps it as {"meta": {"code","message","success"},
# "data"}. data may be an object, an array (PATCH) or nothing (204).
#
# Protocols (the path's {proto}): ssh, openvpn, vmess, vless, trojan, and
# since 2026-12-08 zivpn (proto.sh; V2_X is the library prefix: xr or np,
# whose account functions take the same arguments). Potato's noobzvpns,
# hysteria, l2tp and wireguard answer 503 (here 2026-12-08, taken out
# 2026-12-09).
# OpenVPN logs in with SSH accounts here, so "openvpn" is the SSH accounts,
# shown with OpenVPN's ports and profile link.
#
# How Potato's fields map onto this panel's accounts:
#   status        ACTIVE (active, locked) or RECOVERY (expired, deleted)
#   status_lock   LOCKED while the account is suspended (operator, Limit IP,
#                 quota or a ban from the API), else UNLOCKED
#   banned_until  the end of a timed lock (note iplimit-until:<epoch>: a
#                 Limit IP lock or PATCH "banned"); 0 when none
#   type          accounts.kind (NORMAL, TRIAL)
#   created_by    accounts.created_by (the reseller)
#   max_bw/use_bw quota and traffic (Xray); SSH traffic is not counted: 0
#   online        live sessions: SSH/Dropbear (limit-ip-ssh's list),
#                 OpenVPN (its management sockets), Xray (its access log,
#                 the last two minutes)
# shellcheck disable=SC2154  # A (the request), reply/fail/success from api-exec

V2_DEVICE_CONF="${AS_ETC}/api-device.conf"
V2_GB=1073741824
V2_TRIAL_MAX=$(( 7 * 86400 ))
V2_OVPN_URL_FILE=/var/www/html/vpnauto/openvpn/config.zip

# ---- the request ----
V2_REQ="" V2_LANG=en
v2_get() { jq -r --arg k "$1" '.[$k] // "" | if type == "boolean" then tostring else . end | tostring' <<<"$V2_REQ"; }

# Messages in the language asked for (Accept-Language: id or en).
v2_t() {
  local en="$1" id="$2"
  if [[ "$V2_LANG" == id ]]; then printf '%s' "$id"; else printf '%s' "$en"; fi
}
v2_fail() { reply "$1" "$1" "$2"; }
v2_ok() { reply 200 200 "$(v2_t "OK" "OK")" "$1"; }

# The protocol of the path -> the accounts' protocol (V2_P, V2_DB).
v2_proto() {
  V2_P="$1"
  case "$1" in
    ssh) V2_DB=ssh ;;
    openvpn)
      V2_DB=ssh
      [[ -f /etc/openvpn/server/server-tcp-1194.conf || -f /etc/openvpn/server/server-udp-25000.conf ]] \
        || v2_fail 503 "$(v2_t "OpenVPN is not installed on this server" "OpenVPN tidak terpasang di server ini")" ;;
    vmess|vless|trojan)
      V2_DB="$1"; V2_X=xr
      xr_installed || v2_fail 503 "$(v2_t "Xray is not installed on this server" "Xray tidak terpasang di server ini")" ;;
    noobzvpns|hysteria|l2tp|wireguard)
      v2_fail 503 "$(v2_t "${1} is not available on this server" "${1} tidak tersedia di server ini")" ;;
    zivpn)
      V2_DB="$1"; V2_X=np
      . "${VPNAUTO_LIB:-/usr/sbin/vpnauto/lib}/proto.sh" && np_load "$V2_DB" \
        || v2_fail 500 "cannot load the protocol library"
      np_installed "$V2_DB" \
        || v2_fail 503 "$(v2_t "$(np_label "$V2_DB") is not installed on this server" "$(np_label "$V2_DB") tidak terpasang di server ini")" ;;
    *) v2_fail 404 "$(v2_t "Protocol not found" "Protokol tidak ditemukan")" ;;
  esac
}
V2_X=""
v2_xray() { [[ "$V2_DB" != ssh ]]; }

# ---- formats ----
# Bytes as Potato shows them: 1GB, 1.5GB, 512MB, 0B.
v2_hum() {
  awk -v b="${1:-0}" 'BEGIN {
    split("B KB MB GB TB PB", u, " "); i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    s = sprintf("%.2f", b); sub(/\.?0+$/, "", s); print s u[i] }'
}
# A stable id for an account: its row, protocol and creation time as a UUID.
v2_id() {
  local h
  h=$(printf 'nadia:%s:%s:%s' "$1" "$2" "$3" | md5sum | cut -c1-32)
  printf '%s-%s-%s-%s-%s' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
}
v2_arr() { jq -nc --arg s "$1" '[$s | scan("[0-9]+") | tonumber]'; }

# ---- what every answer shares (once per request) ----
V2_FACTS=""
v2_facts() {
  [[ -n "$V2_FACTS" ]] && return 0
  local d ns="" pub=""
  d=$(get_domain)
  if [[ "$V2_DB" == ssh ]] || { [[ "$V2_X" == xr ]] && xr_sd_on; }; then ns=$(sd_nsdomain); pub=$(sd_pubkey); fi
  V2_FACTS=$(jq -nc --arg d "$d" --arg isp "$(server_isp)" --arg city "$(server_city)" \
    --arg ns "$ns" --arg pub "$pub" --argjson ports "$(v2_ports)" \
    --arg url "$([[ "$V2_P" == openvpn && -s "$V2_OVPN_URL_FILE" ]] && echo "https://${d}/vpnauto/openvpn/config.zip")" '
    {domain: {cloudfront: {status: false, value: ""}, dns: {status: true, value: $d},
              proxied: {status: false, value: ""}, wildcard: {status: false, values: []}},
     isp: $isp, city: $city, ns: (if $pub == "" then "" else $ns end), pubkey: $pub,
     ports: $ports, url_config: $url}')
}

# The ports of the protocol (Potato's PortSSH, PortOpenVPN, PortKeep).
v2_ports() {
  local tls none
  if [[ "$V2_X" == np ]]; then v2_ports_np; return; fi
  if [[ "$V2_DB" == ssh ]]; then tls=$(acc_ports tls); none=$(acc_ports none)
  else tls=$(xr_ports_tls "$V2_DB"); none=$(xr_ports_none "$V2_DB"); fi
  case "$V2_P" in
    ssh)
      jq -nc --arg tls "$tls" --arg none "$none" --argjson ta "$(v2_arr "$tls")" --argjson na "$(v2_arr "$none")" \
        --arg ohp "$(acc_ports sshohp)" --arg sd "$(acc_ports slowdns)" --arg squid "$(acc_ports squid)" \
        --arg udpc "$(acc_ports udpcustom)" --arg udpgw "$(acc_ports udpgw)" \
        '{none: $none, none_arr: $na, ohp: $ohp, slowdns: $sd, squid: $squid, tls: $tls, tls_arr: $ta,
          udpcustom: $udpc, udpgw: $udpgw}' ;;
    openvpn)
      local ssl tcp
      ssl=$(acc_ports ovpnssl); tcp=$(acc_ports ovpntcp)
      [[ -n "$tcp" ]] && ovpn_via_haproxy && tcp="80, ${tcp}"
      jq -nc --arg tls "$ssl" --arg none "$(ovpn_via_haproxy && echo 80)" \
        --argjson ta "$(v2_arr "$ssl")" --argjson na "$(v2_arr "$(ovpn_via_haproxy && echo 80)")" \
        --arg ohp "$(acc_ports ovpnohp)" --arg squid "$(acc_ports squid)" --arg tcp "$tcp" \
        --arg udp "$(acc_ports ovpnudp)" \
        '{none: $none, none_arr: $na, ohp: $ohp, squid: $squid, tcp: $tcp, tls: $tls, tls_arr: $ta, udp: $udp}' ;;
    *)
      jq -nc --arg tls "$tls" --arg none "$none" --argjson ta "$(v2_arr "$tls")" --argjson na "$(v2_arr "$none")" \
        '{none: $none, none_arr: $na, tls: $tls, tls_arr: $ta}' ;;
  esac
}

# ZiVPN's ports (Potato's PortKeep: its UDP ports in "none").
v2_ports_np() {
  local none="" tls=""
  case "$V2_DB" in
    zivpn) none=$(zv_range); [[ "$none" == none ]] && none=$(zv_port) ;;
  esac
  jq -nc --arg tls "$tls" --arg none "$none" --argjson ta "$(v2_arr "${tls//-/ }")" --argjson na "$(v2_arr "${none//-/ }")" \
    '{none: $none, none_arr: $na, tls: $tls, tls_arr: $ta}'
}

# ZiVPN has no share link: Potato's ResultLink with every link empty.
v2_links_np() {
  jq -nc '{grpc: {link: "", serviceName: ""}, httpupgrade: {link: "", path: ""},
           tcp: {link: ""}, ws: {link: "", path: ""}, xhttp: {link: "", path: ""}}'
}

# Xray's share links as Potato's ResultLink (WebSocket, HTTPUpgrade, gRPC
# with TLS; no raw TCP or XHTTP here). The links hold the secret: on jq's
# stdin, not its command line.
v2_links() {
  local user="$1" l
  if [[ "$V2_X" == np ]]; then v2_links_np "$user"; return; fi
  l=$(xr_links "$V2_DB" "$user" "$V2_SECRET" \
    | jq -Rnc '[inputs | capture("^(?<k>[a-z]+)\\|(?<v>.*)$")? | {(.k): .v}] | add // {}') || l='{}'
  jq -c --arg ws "$(xr_ws_path "$V2_DB")" --arg hu "$(xr_hu_path "$V2_DB")" \
    --arg grpc "$(xr_grpc_service "$V2_DB")" '
    . as $l |
    {grpc: {link: ($l.grpc // ""), serviceName: $grpc},
     httpupgrade: {link: ($l.uptls // ""), path: $hu},
     tcp: {link: ""},
     ws: {link: ($l.tls // $l.none // ""), path: $ws},
     xhttp: {link: "", path: ""}}' <<<"$l"
}

# ---- who is online ----
# {"user": [{connected_since, pid_ip, protocol}, ...]} for the protocol.
V2_ONLINE=""
v2_online() {
  [[ -n "$V2_ONLINE" ]] && return 0
  if [[ "$V2_DB" == ssh ]]; then V2_ONLINE=$(v2_online_ssh)
  elif [[ "$V2_X" == np ]]; then V2_ONLINE=$(np_online "$V2_DB")
  else V2_ONLINE=$(v2_online_xray); fi
  [[ -n "$V2_ONLINE" ]] || V2_ONLINE='{}'
}
v2_since() { date -d "@$1" '+%d-%m-%Y %H:%M:%S' 2>/dev/null; }
v2_online_ssh() {
  {
    # SSH and Dropbear: "USER ADDRESS PEERPORT PIDS" (limit-ip-ssh, every minute).
    local u a _p pids pid comm st boot hz
    boot=$(awk '/^btime/ {print $2}' /proc/stat); hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
    while read -r u a _p pids; do
      valid_username "$u" || continue
      pid="${pids%%,*}"
      [[ "$pid" =~ ^[0-9]+$ && -d "/proc/$pid" ]] || continue
      comm=$(cat "/proc/$pid/comm" 2>/dev/null)
      st=$(acc_proc_start "$pid") || continue
      [[ "$a" == "?" || -z "$a" ]] && a="$pid"
      printf '%s\t%s\t%s\t%s\n' "$u" "$(v2_since $(( boot + st / hz )))" "$a" \
        "$([[ "$comm" == dropbear* ]] && echo dropbear || echo openssh)"
    done <"$ACC_SESS_LIST" 2>/dev/null
    # OpenVPN: its management sockets ("status 3": tab-separated).
    local s
    for s in /run/openvpn-server/*.sock; do
      [[ -S "$s" ]] || continue
      timeout 8 python3 -I -c '
import socket, sys
c = socket.socket(socket.AF_UNIX); c.settimeout(5); c.connect(sys.argv[1])
f = c.makefile("rb"); f.readline()
c.sendall(b"status 3\n")
for raw in f:
    line = raw.decode("utf-8", "replace").rstrip("\r\n")
    if line == "END": break
    p = line.split("\t")
    if p[0] == "CLIENT_LIST" and len(p) > 9:
        user = p[9] if p[9] not in ("", "UNDEF") else p[1]
        print("%s\t%s\t%s" % (user, p[8], p[2].rsplit(":", 1)[0]))
c.sendall(b"quit\n")
' "$s" 2>/dev/null | while IFS=$'\t' read -r u t a; do
        valid_username "$u" && [[ "$t" =~ ^[0-9]+$ ]] || continue
        printf '%s\t%s\t%s\topenvpn\n' "$u" "$(v2_since "$t")" "$a"
      done
    done
  } | jq -Rnc '[inputs | split("\t") | select(length == 4)
                | {u: .[0], s: {connected_since: .[1], pid_ip: .[2], protocol: .[3]}}]
               | group_by(.u) | map({(.[0].u): map(.s)}) | add // {}'
}
v2_online_xray() {
  local win cutoff upto pid tz=""
  win=$(xr_log_window 120) || { echo '{}'; return; }
  cutoff="${win%|*}"; upto="${win#*|}"
  pid=$(systemctl show -p MainPID --value "xray@${V2_DB}" 2>/dev/null)
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && tz=$(tr '\0' '\n' <"/proc/${pid}/environ" 2>/dev/null | sed -n 's/^TZ=//p' | tail -1)
  tail -n 50000 "$XR_ACCESS_LOG" 2>/dev/null \
    | awk -v c="$cutoff" -v t="$upto" -v p="@${V2_DB}" '
      $3 == "from" && $5 == "accepted" && ($1 " " substr($2, 1, 8)) >= c && ($1 " " substr($2, 1, 8)) <= t {
        ip = $4; sub(/^(tcp|udp):/, "", ip); sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip)
        em = ""; for (i = 6; i <= NF; i++) if ($i == "email:") em = $(i + 1)
        n = length(em) - length(p)
        if (n < 1 || substr(em, n + 1) != p || ip == "127.0.0.1" || ip == "::1") next
        k = substr(em, 1, n) "\t" ip
        if (!(k in first)) first[k] = $1 " " substr($2, 1, 8)
      }
      END { for (k in first) print k "\t" first[k] }' \
    | while IFS=$'\t' read -r u a ts; do
        valid_username "$u" || continue
        local e
        if [[ -n "$tz" ]]; then e=$(TZ="$tz" date -d "${ts//\//-}" +%s 2>/dev/null); else e=$(date -d "${ts//\//-}" +%s 2>/dev/null); fi
        [[ -n "$e" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$u" "$(v2_since "$e")" "$a" "$V2_DB"
      done \
    | jq -Rnc '[inputs | split("\t") | select(length == 4)
                | {u: .[0], s: {connected_since: .[1], pid_ip: .[2], protocol: .[3]}}]
               | group_by(.u) | map({(.[0].u): map(.s)}) | add // {}'
}

# ---- one account ----
# The columns an answer needs, as one JSON object per row.
V2_COLS="json_object('rid', id, 'username', username, 'secret', secret, 'quota', quota_bytes,
  'used', used_bytes, 'limit_ip', limit_ip, 'expired_at', expired_at, 'status', status,
  'created_at', created_at, 'updated_at', updated_at, 'note', note,
  'created_by', created_by, 'kind', kind)"
v2_row() {
  db_query "SELECT ${V2_COLS} FROM accounts WHERE protocol='$(sql_escape "$V2_DB")'
              AND username='$(sql_escape "$1")' LIMIT 1;"
}

# ListAccountData from a row (v2_row's JSON).
v2_account() {
  local row="$1" user rid created links='null'
  user=$(jq -r .username <<<"$row"); rid=$(jq -r .rid <<<"$row"); created=$(jq -r .created_at <<<"$row")
  V2_SECRET=$(jq -r .secret <<<"$row")
  v2_xray && links=$(v2_links "$user")
  # The row (with the secret), the links and the online list (which grows
  # with the sessions) go in on stdin: on the command line one argument is
  # at most 128 KiB and every local user can read it.
  printf '%s\n' "$row" "$V2_FACTS" "$V2_ONLINE" "$links" \
  | VPNAUTO_SECRET="$V2_SECRET" jq -nc \
    --arg id "$(v2_id "$V2_DB" "$rid" "$created")" --argjson now "$(date +%s)" \
    --arg maxh "$(v2_hum "$(jq -r .quota <<<"$row")")" --arg useh "$(v2_hum "$(jq -r .used <<<"$row")")" '
    input as $r | input as $f | input as $on | input as $links |
    ($on[$r.username] // []) as $s |
    (if $r.status == "suspended" and ($r.note | startswith("iplimit-until:"))
     then ($r.note | ltrimstr("iplimit-until:") | tonumber? // 0) else 0 end) as $ban |
    ($r.status == "expired" or $r.status == "deleted") as $rec |
    {banned_until: $ban, created_at: $r.created_at, created_by: $r.created_by,
     expired_at: $r.expired_at, id: $id, limit_ip: $r.limit_ip}
    + (if $links == null then {} else {links: $links} end)
    + {max_bw: $r.quota, max_bw_human: $maxh, ns: $f.ns,
       online: {session: $s, total_login: ($s | length)},
       password: $ENV.VPNAUTO_SECRET, pubkey: $f.pubkey,
       status: (if $rec then "RECOVERY" else "ACTIVE" end),
       status_lock: (if $r.status == "suspended" then "LOCKED" else "UNLOCKED" end),
       type: $r.kind, updated_at: $r.updated_at, url_config: $f.url_config, url_detail: "",
       use_bw: $r.used, use_bw_human: $useh, username: $r.username}
    + (if $ban > 0 then {banned_reason: {session: $s, total_login: ($s | length)}} else {} end)
    + (if $rec then {remove_reason: {expired: ($r.status == "expired"), total_use_bw: $r.used,
                                     total_use_bw_human: $useh}} else {} end)'
}

# Style*New (create and trial) from a row.
v2_created() {
  local row="$1" user rid created links='null'
  user=$(jq -r .username <<<"$row"); rid=$(jq -r .rid <<<"$row"); created=$(jq -r .created_at <<<"$row")
  V2_SECRET=$(jq -r .secret <<<"$row")
  v2_xray && links=$(v2_links "$user")
  # Row and links on stdin, as in v2_account.
  printf '%s\n' "$row" "$V2_FACTS" "$links" \
  | VPNAUTO_SECRET="$V2_SECRET" jq -nc --arg p "$V2_P" \
    --arg id "$(v2_id "$V2_DB" "$rid" "$created")" \
    --arg maxh "$(v2_hum "$(jq -r .quota <<<"$row")")" '
    input as $r | input as $f | input as $links |
    {city: $f.city, created_by: $r.created_by, domain: $f.domain, expired_at: $r.expired_at, id: $id,
     isp: $f.isp, limit_ip: $r.limit_ip, max_bw: $r.quota, max_bw_human: $maxh, ports: $f.ports,
     url_detail: "", username: $r.username}
    + if $p == "ssh" then {ns: $f.ns, password: $ENV.VPNAUTO_SECRET, pubkey: $f.pubkey}
      elif $p == "openvpn" then {password: $ENV.VPNAUTO_SECRET, url_config: $f.url_config}
      else {links: $links, uuid: $ENV.VPNAUTO_SECRET} end'
}

# ---- library calls ----
# v2_try FUNCTION ARGS...: runs it; on failure V2_ERR holds its last error
# line and the return code is kept (4 not found, 8 bad secret, 9 taken,
# 3 refused for the account's state).
V2_ERR=""
v2_try() {
  local tmp rc
  tmp=$(mktemp) || { V2_ERR="internal error"; return 1; }
  "$@" >"$tmp" 2>&1; rc=$?
  if (( rc != 0 )); then
    V2_ERR=$(grep -a '\[ERROR\]' "$tmp" | tail -1 | sed 's/^.*\[ERROR\] *//')
    [[ -n "$V2_ERR" ]] || V2_ERR="request failed on the server"
  fi
  rm -f "$tmp"
  return $rc
}
# A failed create or delete as an HTTP answer.
v2_lib_fail() {
  case "$1" in
    9) v2_fail 409 "$(v2_t "Username already exists" "Username sudah dipakai")" ;;
    8) v2_fail 409 "${V2_ERR}" ;;
    4) v2_fail 404 "$(v2_t "Account not found" "Akun tidak ditemukan")" ;;
  esac
  case "$V2_ERR" in
    *failed*|*"did not"*|*cannot*|*"could not"*|*"no free address"*) v2_fail 500 "$V2_ERR" ;;
    *"still running"*) v2_fail 503 "$V2_ERR" ;;
  esac
  v2_fail 400 "$V2_ERR"
}

# Device presets (create's "device"): limit_ip and quota (GB) per device,
# from ${AS_ETC}/api-device.conf (PONSEL_LIMIT_IP=2 PONSEL_QUOTA=0
# STB_LIMIT_IP=1 STB_QUOTA=0 unless set there) and the trial length
# TRIAL_TIME (seconds, 3600).
v2_conf() {
  local k="$1" def="$2" v
  v=$(sed -n "s/^${k}=//p" "$V2_DEVICE_CONF" 2>/dev/null | tail -1 | tr -d '[:space:]"')
  [[ "$v" =~ ^[0-9]{1,6}$ ]] && echo $(( 10#$v )) || echo "$def"
}

# ---- actions ----
v2_list() {
  local where page per total off rows out now since until k
  page=$(v2_get page); per=$(v2_get per_page)
  [[ "$page" =~ ^[0-9]{1,6}$ ]] && (( page >= 1 )) || page=1
  [[ "$per" =~ ^[0-9]{1,3}$ ]] && (( per >= 1 && per <= 100 )) || per=25
  now=$(date +%s)
  where="protocol='$(sql_escape "$V2_DB")'"
  case "$(v2_get status)" in
    ACTIVE) where+=" AND status IN ('active','suspended')" ;;
    RECOVERY) where+=" AND status IN ('expired','deleted')" ;;
  esac
  case "$(v2_get status_lock)" in
    LOCKED) where+=" AND status='suspended'" ;;
    UNLOCKED) where+=" AND status!='suspended'" ;;
  esac
  case "$(v2_get type)" in NORMAL|TRIAL) where+=" AND kind='$(v2_get type)'" ;; esac
  case "$(v2_get limit_ip)" in 1) where+=" AND limit_ip>0" ;; 2) where+=" AND limit_ip=0" ;; esac
  case "$(v2_get max_bw)" in 1) where+=" AND quota_bytes>0" ;; 2) where+=" AND quota_bytes=0" ;; esac
  local banned="status='suspended' AND note LIKE 'iplimit-until:%' AND CAST(substr(note, 15) AS INTEGER) > ${now}"
  case "$(v2_get banned_until)" in 1) where+=" AND ${banned}" ;; 2) where+=" AND NOT (${banned})" ;; esac
  k=$(v2_get created_by)
  [[ -n "$k" ]] && where+=" AND created_by='$(sql_escape "$k")'"
  for k in created expired updated; do
    since=$(v2_get "${k}_start"); until=$(v2_get "${k}_end")
    if [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      since=$(date -d "$since" +%s 2>/dev/null) || v2_fail 400 "${k}_start: YYYY-MM-DD"
      where+=" AND ${k}_at >= ${since}"
    fi
    if [[ "$until" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      until=$(date -d "$until + 1 day" +%s 2>/dev/null) || v2_fail 400 "${k}_end: YYYY-MM-DD"
      where+=" AND ${k}_at < ${until}"
    fi
  done
  v2_online
  case "$(v2_get online)" in
    true|false)
      local names
      names=$(jq -r 'keys | map("'"'"'" + gsub("'"'"'"; "'"''"'") + "'"'"'") | join(",")' <<<"$V2_ONLINE")
      if [[ "$(v2_get online)" == true ]]; then where+=" AND username IN (${names:-''})"
      else where+=" AND username NOT IN (${names:-''})"; fi ;;
  esac
  total=$(db_query "SELECT COUNT(*) FROM accounts WHERE ${where};") || v2_fail 500 "database error"
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  off=$(( (page - 1) * per ))
  v2_facts
  out=$(mktemp) || v2_fail 500 "internal error"
  rows=$(db_query "SELECT ${V2_COLS} FROM accounts WHERE ${where}
                   ORDER BY created_at DESC, id DESC LIMIT ${per} OFFSET ${off};") || v2_fail 500 "database error"
  local row
  while IFS= read -r row; do
    [[ -n "$row" ]] && v2_account "$row" >>"$out"
  done <<<"$rows"
  local pages=$(( (total + per - 1) / per ))
  local j
  j=$(jq -sc --argjson page "$page" --argjson per "$per" --argjson total "$total" --argjson pages "$pages" '
    {accounts: ., pages: {current_page: $page, per_page: $per, total_data: $total, total_page: $pages,
      next_page: (if $page < $pages then ($page + 1 | tostring) else "" end),
      prev_page: (if $page > 1 and $pages > 0 then ([$page - 1, $pages] | min | tostring) else "" end)}}' "$out")
  rm -f "$out"
  [[ -n "$j" ]] || v2_fail 500 "internal error"
  v2_ok "$j"
}

v2_get_one() {
  local user row
  user=$(v2_get username)
  valid_username "$user" || v2_fail 400 "$(v2_t "Invalid username" "Username tidak valid")"
  row=$(v2_row "$user")
  [[ -n "$row" ]] || v2_fail 404 "$(v2_t "Account not found" "Akun tidak ditemukan")"
  v2_facts; v2_online
  v2_ok "$(v2_account "$row")"
}

# create and trial: USER SECRET LIMIT_IP QUOTA_GB EXPIRY DETAIL
v2_make() {
  local user="$1" sec="$2" ip="$3" gb="$4" exp="$5" detail="$6" rc=0
  if v2_xray; then
    v2_try "${V2_X}_create_at" "$V2_DB" "$user" "$sec" "$ip" "$exp" "$detail" "$gb" || rc=$?
  else
    v2_try acc_ssh_create_at "$user" "$sec" "$ip" "$exp" "$detail" || rc=$?
  fi
  (( rc == 0 )) || v2_lib_fail "$rc"
  local row
  row=$(v2_row "$user"); [[ -n "$row" ]] || v2_fail 500 "internal error"
  v2_facts
  notify create "$V2_DB" "$user"
  v2_ok "$(v2_created "$row")"
}

# The secret of a new account: SECRET (checked) or a new one.
v2_secret() {
  local s="$1"
  if [[ -z "$s" ]]; then
    if v2_xray; then s=$("${V2_X}_new_secret" "$V2_DB"); else s=$(trial_pass); fi
    # A short brand word makes trial_pass shorter than ZiVPN's rule.
    [[ "$V2_X" == np ]] && ! np_valid_secret "$V2_DB" "$s" && s=$(np_new_secret "$V2_DB")
  elif [[ "$V2_X" == np ]]; then
    np_valid_secret "$V2_DB" "$s" \
      || v2_fail 400 "pass_uuid: $(np_call "$V2_DB" secret_rule)"
  elif [[ "$V2_DB" == vmess || "$V2_DB" == vless ]]; then
    s="${s,,}"
    xr_valid_secret "$V2_DB" "$s" || v2_fail 400 "$(v2_t "pass_uuid must be a UUID" "pass_uuid harus UUID")"
  else
    { valid_password "$s" && (( ${#s} <= 36 )); } \
      || v2_fail 400 "$(v2_t "pass_uuid: 3-36 characters (letters, numbers, . _ -)" "pass_uuid: 3-36 karakter (huruf, angka, . _ -)")"
  fi
  V2_NEWSEC="$s"
}

v2_by() {
  local by="$1"
  [[ -z "$by" || "$by" =~ ^[A-Za-z0-9\ ]{1,17}$ ]] \
    || v2_fail 400 "$(v2_t "created_by: at most 17 letters, numbers and spaces" "created_by: maksimal 17 huruf, angka dan spasi")"
  ACC_CREATED_BY="$by"
}

v2_create() {
  local user days ip gb dev
  user=$(v2_get username); days=$(v2_get days); ip=$(v2_get limit_ip); gb=$(v2_get quota); dev=$(v2_get device)
  [[ "$user" =~ ^[A-Za-z0-9_]{4,17}$ ]] \
    || v2_fail 400 "$(v2_t "username: 4-17 characters (letters, numbers, _)" "username: 4-17 karakter (huruf, angka, _)")"
  [[ "$days" =~ ^[0-9]{1,3}$ ]] && (( 10#$days >= 1 && 10#$days <= 365 )) \
    || v2_fail 400 "$(v2_t "days: 1-365" "days: 1-365")"
  [[ "$ip" =~ ^[0-9]{1,4}$ ]] || ip=0
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || gb=0
  case "$dev" in
    PONSEL) ip=$(v2_conf PONSEL_LIMIT_IP 2); gb=$(v2_conf PONSEL_QUOTA 0) ;;
    STB)    ip=$(v2_conf STB_LIMIT_IP 1);    gb=$(v2_conf STB_QUOTA 0) ;;
    "") ;;
    *) v2_fail 400 "$(v2_t "device: PONSEL or STB" "device: PONSEL atau STB")" ;;
  esac
  v2_by "$(v2_get created_by)"
  v2_secret "$(v2_get pass_uuid)"
  # SSH traffic is not counted here: no quota.
  v2_xray || gb=0
  days=$(( 10#$days ))
  v2_make "$user" "$V2_NEWSEC" "$(( 10#$ip ))" "$(( 10#$gb ))" "$(( $(date +%s) + days * 86400 ))" \
    "ip=$(( 10#$ip )) days=${days} quota=$(( 10#$gb ))GB${ACC_CREATED_BY:+ by=${ACC_CREATED_BY}}"
}

v2_trial() {
  local user secs ip gb
  user=$(v2_get username); secs=$(v2_get time); ip=$(v2_get limit_ip); gb=$(v2_get quota)
  [[ "$secs" =~ ^[0-9]{1,7}$ ]] || secs=$(v2_conf TRIAL_TIME 3600)
  secs=$(( 10#$secs ))
  (( secs >= 120 && secs <= V2_TRIAL_MAX )) \
    || v2_fail 400 "$(v2_t "time: 120-604800 seconds" "time: 120-604800 detik")"
  [[ "$ip" =~ ^[0-9]{1,4}$ ]] || ip=0
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || gb=0
  v2_xray || gb=0
  if [[ -z "$user" ]]; then
    local _
    for _ in 1 2 3 4 5; do
      user=$(trial_user)
      if v2_xray; then "${V2_X}_user_taken" "$V2_DB" "$user" || break
      else db_account_exists ssh "$user" || id "$user" &>/dev/null || break; fi
    done
  else
    [[ "$user" =~ ^[A-Za-z0-9_]{4,17}$ ]] \
      || v2_fail 400 "$(v2_t "username: 4-17 characters (letters, numbers, _)" "username: 4-17 karakter (huruf, angka, _)")"
  fi
  v2_by "$(v2_get created_by)"
  v2_secret "$(v2_get pass_uuid)"
  if v2_xray && [[ -z "$(v2_get pass_uuid)" ]]; then
    local _
    for _ in 1 2 3 4 5; do "${V2_X}_secret_taken" "$V2_DB" "$V2_NEWSEC" || break; V2_NEWSEC=$("${V2_X}_new_secret" "$V2_DB"); done
  fi
  v2_make "$user" "$V2_NEWSEC" "$(( 10#$ip ))" "$(( 10#$gb ))" "$(( $(date +%s) + secs ))" "trial ${secs}s"
}

# DELETE: a live account goes to RECOVERY; one in RECOVERY is removed for good.
v2_delete() {
  local user st rc=0
  user=$(v2_get username)
  valid_username "$user" || v2_fail 400 "$(v2_t "Invalid username" "Username tidak valid")"
  # The status read and the action it picks under one account lock: a
  # recover, or the minute's expiry, landing in between made the action the
  # wrong one, and the answer a false 500 or 400.
  acc_lock 2>/dev/null \
    || v2_fail 503 "$(v2_t "another account change is still running; try again in a moment" "perubahan akun lain masih berjalan; coba lagi sebentar")"
  st=$(db_query "SELECT status FROM accounts WHERE protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$user")';")
  case "$st" in
    active|suspended)
      if v2_xray; then v2_try "${V2_X}_delete" "$V2_DB" "$user" || rc=$?
      else v2_try acc_ssh_delete "$user" || rc=$?; fi
      notify delete "$V2_DB" "$user" ;;
    expired|deleted)
      if [[ "$V2_X" == np ]]; then v2_try np_purge "$V2_DB" "$user" || rc=$?
      else v2_try acc_purge_recovery "$V2_DB" "$user" || rc=$?; fi
      [[ "$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$user")';")" == 0 ]] \
        || { V2_ERR="could not remove ${user} (its Unix user is still in use)"; rc=1; } ;;
    *) acc_unlock; v2_fail 404 "$(v2_t "Account not found" "Akun tidak ditemukan")" ;;
  esac
  acc_unlock
  (( rc == 0 )) || v2_lib_fail "$rc"
  reply 204 204 "No Content" 'null'
}

# ---- PATCH ----
# One account; prints its PatchAccountResponse. The request's fields are in
# P_* (v2_patch). Order: recover, or unlock, banned, pass_uuid, created_by,
# days, limit_ip, quota, reset_bandwidth_usage.
v2_patch_one() {
  local user="$1" row st note exp sec ip quota used by now lock_b reasons=() ok=true
  local J_rec='null' J_ban='null' J_pass='null' J_by='null' J_days='null' J_ip='null' J_q='null' J_bw='null'
  now=$(date +%s)
  row=$(v2_row "$user")
  if [[ -z "$row" ]]; then
    jq -nc --arg u "$user" --arg r "$(v2_t "Account not found" "Akun tidak ditemukan")" \
      '{username: $u, status: false, reason: $r}'
    return
  fi
  _v2_load() {
    row=$(v2_row "$user")
    st=$(jq -r .status <<<"$row"); note=$(jq -r .note <<<"$row"); exp=$(jq -r .expired_at <<<"$row")
    sec=$(jq -r .secret <<<"$row"); ip=$(jq -r .limit_ip <<<"$row"); quota=$(jq -r .quota <<<"$row")
    used=$(jq -r .used <<<"$row"); by=$(jq -r .created_by <<<"$row")
  }
  _v2_lock() { [[ "$st" == suspended ]] && echo LOCKED || echo UNLOCKED; }
  _v2_until() { [[ "$st" == suspended && "$note" == iplimit-until:* ]] && echo "${note#iplimit-until:}" || echo 0; }
  _v2_err() { ok=false; reasons+=("$1: ${V2_ERR}"); }
  _v2_load
  lock_b=$(_v2_lock)
  local rec=false
  [[ "$st" == expired || "$st" == deleted ]] && rec=true

  if [[ "$P_RECOVER" == true ]]; then
    if [[ "$rec" != true ]]; then
      ok=false; V2_NOCHANGE=409; reasons+=("$(v2_t "the account is not in RECOVERY" "akun tidak dalam RECOVERY")")
    else
      local new
      if (( 10#$P_DAYS > 0 )); then new=$(( now + 10#$P_DAYS * 86400 ))
      elif (( 10#$exp > now )); then new=$exp
      else new=""; fi
      if [[ -z "$new" ]]; then
        ok=false; V2_NOCHANGE=409; reasons+=("$(v2_t "days (1-365) is required: the old expiry has passed" "days (1-365) wajib: masa aktif lama sudah lewat")")
      else
        local r=0
        if v2_xray; then v2_try "${V2_X}_recover" "$V2_DB" "$user" "$new" || r=$?
        else v2_try acc_ssh_recover "$user" "$new" || r=$?; fi
        if (( r != 0 )); then _v2_err recover
        else
          # Not cumulative: the values given, blank = no limit / unlimited.
          local nip=$(( P_IP > 0 ? P_IP : 0 )) ngb=$(( P_QUOTA > 0 ? P_QUOTA : 0 ))
          if v2_xray; then
            v2_try "${V2_X}_set_limitip" "$V2_DB" "$user" "$nip" || _v2_err limit_ip
            v2_try "${V2_X}_set_quota" "$V2_DB" "$user" "$ngb" yes || _v2_err quota
          else
            v2_try acc_ssh_set_limitip "$user" "$nip" || _v2_err limit_ip
          fi
          if [[ -n "$P_PASS" && "$P_PASS" != "$sec" ]]; then
            if v2_xray; then v2_try "${V2_X}_set_secret" "$V2_DB" "$user" "$P_PASS" || _v2_err pass_uuid
            else v2_try acc_ssh_set_password "$user" "$P_PASS" || _v2_err pass_uuid; fi
          fi
          if [[ -n "$P_BY" ]] && ! db_exec "UPDATE accounts SET created_by='$(sql_escape "$P_BY")'
                                       WHERE protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$user")';"; then
            ok=false; reasons+=("created_by: $(v2_t "database update failed" "gagal menulis database")")
          fi
          _v2_load
          J_rec=$(VPNAUTO_SECRET="$sec" jq -nc --arg by "$by" --argjson e "$exp" --argjson ip "$ip" \
            --argjson q "$quota" --arg qh "$(v2_hum "$quota")" \
            '{created_by: $by, expired_at: $e, limit_ip: $ip, max_bw: $q, max_bw_human: $qh,
              pass_uuid: $ENV.VPNAUTO_SECRET}')
        fi
      fi
    fi
  elif [[ "$rec" == true ]]; then
    ok=false; V2_NOCHANGE=409; reasons+=("$(v2_t "the account is in RECOVERY: recover it first" "akun dalam RECOVERY: recover dulu")")
  else
    # unlock
    if [[ "$P_UNLOCK" == true && "$st" == suspended ]]; then
      if v2_xray; then v2_try "${V2_X}_unlock" "$V2_DB" "$user" || _v2_err unlock
      else v2_try acc_ssh_unlock "$user" || _v2_err unlock; fi
      _v2_load
    fi
    # banned (seconds, + or -)
    if (( P_BAN != 0 )); then
      local ub ua=0 bok=false r
      ub=$(_v2_until)
      if (( P_BAN > 0 )); then
        if (( ub > 0 )); then ua=$(( (ub > now ? ub : now) + P_BAN )); else ua=$(( now + P_BAN )); fi
        r=0
        if v2_xray; then v2_try "${V2_X}_ban" "$V2_DB" "$user" "$ua" || r=$?
        else v2_try acc_ssh_ban "$user" "$ua" || r=$?; fi
        if (( r == 0 )); then bok=true
        else ua=$ub; _v2_err banned; fi
      elif (( ub > 0 )); then
        ua=$(( ub + P_BAN ))
        if (( ua <= now )); then
          ua=0; r=0
          if v2_xray; then v2_try "${V2_X}_unlock" "$V2_DB" "$user" || r=$?
          else v2_try acc_ssh_unlock "$user" || r=$?; fi
        else
          r=0
          if v2_xray; then v2_try "${V2_X}_ban" "$V2_DB" "$user" "$ua" || r=$?
          else v2_try acc_ssh_ban "$user" "$ua" || r=$?; fi
        fi
        if (( r == 0 )); then bok=true; else ua=$ub; _v2_err banned; fi
      fi
      _v2_load
      J_ban=$(jq -nc --argjson b "$ub" --argjson a "$ua" --argjson v "$P_BAN" --argjson s "$bok" \
        '{after: $a, before: $b, success: $s, value: $v}')
    fi
    # pass_uuid and created_by: only on an unlocked account
    if [[ -n "$P_PASS" ]]; then
      local pok=false old="$sec"
      if [[ "$P_PASS" == "$sec" ]]; then :
      elif [[ "$st" == suspended ]]; then
        ok=false; reasons+=("pass_uuid: $(v2_t "the account is locked (send unlock: true)" "akun terkunci (kirim unlock: true)")")
      else
        if v2_xray; then v2_try "${V2_X}_set_secret" "$V2_DB" "$user" "$P_PASS" && pok=true || _v2_err pass_uuid
        else v2_try acc_ssh_set_password "$user" "$P_PASS" && pok=true || _v2_err pass_uuid; fi
        _v2_load
      fi
      J_pass=$(VPNAUTO_SECRET="$old" VPNAUTO_SECRET2="$sec" jq -nc --argjson s "$pok" \
        '{after: $ENV.VPNAUTO_SECRET2, before: $ENV.VPNAUTO_SECRET, success: $s}')
    fi
    if [[ -n "$P_BY" ]]; then
      local cok=false oldby="$by"
      if [[ "$P_BY" != "$by" && "$st" == suspended ]]; then
        ok=false; reasons+=("created_by: $(v2_t "the account is locked (send unlock: true)" "akun terkunci (kirim unlock: true)")")
      elif [[ "$P_BY" != "$by" ]]; then
        if db_exec "UPDATE accounts SET created_by='$(sql_escape "$P_BY")', updated_at=strftime('%s','now')
                 WHERE protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$user")';"; then
          cok=true; db_audit "created_by" "$V2_DB" "$user" "${oldby} -> ${P_BY}"
        else
          ok=false; reasons+=("created_by: $(v2_t "database update failed" "gagal menulis database")")
        fi
        _v2_load
      fi
      J_by=$(jq -nc --arg b "$oldby" --arg a "$by" --argjson s "$cok" '{after: $a, before: $b, success: $s}')
    fi
    # days (+ or -): a reduction past the end deletes the account
    local deleted=false
    if (( P_DAYS != 0 )); then
      local eb="$exp" ea dst=UPDATED r=0
      if (( P_DAYS > 0 )); then ea=$(( (exp > now ? exp : now) + P_DAYS * 86400 ))
      else ea=$(( exp + P_DAYS * 86400 )); fi
      if (( ea <= now )); then
        if v2_xray; then v2_try "${V2_X}_delete" "$V2_DB" "$user" || r=$?
        else v2_try acc_ssh_delete "$user" || r=$?; fi
        if (( r == 0 )); then
          dst=DELETED; deleted=true
          # Its time ran out: a recovery needs new days.
          db_exec "UPDATE accounts SET expired_at=${now} WHERE protocol='$(sql_escape "$V2_DB")'
                     AND username='$(sql_escape "$user")' AND status='deleted';"
        else dst=ERROR; ea=$eb; _v2_err days; fi
      else
        if v2_xray; then v2_try "${V2_X}_set_expiry" "$V2_DB" "$user" "$ea" || r=$?
        else v2_try acc_ssh_set_expiry "$user" "$ea" || r=$?; fi
        (( r == 0 )) || { dst=ERROR; ea=$eb; _v2_err days; }
      fi
      J_days=$(jq -nc --argjson b "$eb" --argjson a "$ea" --arg s "$dst" --argjson v "$P_DAYS" \
        '{after: $a, before: $b, status: $s, value: $v}')
      _v2_load
    fi
    if [[ "$deleted" != true ]]; then
      # limit_ip: added (or set with is_replace); -10000 = no limit. Only
      # -10000 removes the limit: a reduction stops at 1 IP (past 0 it gave
      # 0 = no limit, more for the customer instead of less), and an account
      # with no limit keeps none.
      if (( P_IP != 0 )) || [[ "$P_REPLACE" == true && "$P_HAS_IP" == true ]]; then
        local ib="$ip" ia
        if [[ "$P_REPLACE" == true ]]; then ia=$P_IP
        elif (( P_IP == -10000 )); then ia=0
        elif (( P_IP < 0 )); then
          if (( ib == 0 )); then ia=0; else ia=$(( ib + P_IP )); (( ia >= 1 )) || ia=1; fi
        else ia=$(( ib + P_IP )); fi
        if v2_xray; then v2_try "${V2_X}_set_limitip" "$V2_DB" "$user" "$ia" || { ia=$ib; _v2_err limit_ip; }
        else v2_try acc_ssh_set_limitip "$user" "$ia" || { ia=$ib; _v2_err limit_ip; }; fi
        J_ip=$(jq -nc --argjson b "$ib" --argjson a "$ia" --argjson v "$P_IP" '{after: $a, before: $b, value: $v}')
      fi
      # quota (GB): added (or set); -10000 = unlimited. As with limit_ip, a
      # reduction stops at 1 GB (or at the quota, if that is less) instead of
      # 0 = unlimited, and an unlimited account stays so. Kept in bytes
      # (v2_set_quota): a quota imported from Potato need not be whole GB.
      if (( P_QUOTA != 0 )) || [[ "$P_REPLACE" == true && "$P_HAS_QUOTA" == true ]]; then
        local qb="$quota" qa
        if ! v2_xray; then
          qa=0; reasons+=("quota: $(v2_t "SSH traffic is not counted on this server" "trafik SSH tidak dihitung di server ini")")
        elif [[ "$P_REPLACE" == true ]]; then qa=$(( P_QUOTA * V2_GB ))
        elif (( P_QUOTA == -10000 )); then qa=0
        elif (( P_QUOTA < 0 )); then
          if (( qb == 0 )); then qa=0
          else qa=$(( qb + P_QUOTA * V2_GB )); (( qa > 0 )) || qa=$(( qb < V2_GB ? qb : V2_GB )); fi
        else qa=$(( qb + P_QUOTA * V2_GB )); fi
        if v2_xray; then
          v2_try v2_set_quota "$user" "$qa" no || { qa=$qb; _v2_err quota; }
          _v2_load; qa=$quota
        fi
        J_q=$(jq -nc --argjson b "$qb" --argjson a "$qa" --argjson v "$(( P_QUOTA == -10000 ? -10000 : P_QUOTA * V2_GB ))" \
          --arg bh "$(v2_hum "$qb")" --arg ah "$(v2_hum "$qa")" \
          '{after: $a, after_human: $ah, before: $b, before_human: $bh, value: $v}')
      fi
      if [[ "$P_RESET" == true ]]; then
        local ub2="$used"
        # The quota as it is (not rounded to whole GB: under 1 GB that was 0,
        # unlimited); only the usage changes.
        if v2_xray; then v2_try v2_set_quota "$user" "$quota" yes || _v2_err reset_bandwidth_usage; fi
        _v2_load
        J_bw=$(jq -nc --argjson b "$ub2" --argjson a "$used" --arg bh "$(v2_hum "$ub2")" --arg ah "$(v2_hum "$used")" \
          '{after: $a, after_human: $ah, before: $b, before_human: $bh}')
      fi
    fi
  fi
  local lock_a; lock_a=$(_v2_lock)
  local reason=""
  (( ${#reasons[@]} )) && reason=$(printf '%s; ' "${reasons[@]}") && reason="${reason%; }"
  # recovery and pass_uuid hold the secret: on stdin, not the command line.
  printf '%s\n' "$J_rec" "$J_pass" \
  | jq -nc --arg u "$user" --argjson ok "$ok" --arg reason "$reason" --arg lb "$lock_b" --arg la "$lock_a" \
    --argjson ban "$J_ban" --argjson by "$J_by" \
    --argjson days "$J_days" --argjson ip "$J_ip" --argjson q "$J_q" --argjson bw "$J_bw" '
    input as $rec | input as $pass |
    {username: $u, status: $ok, reason: $reason, status_lock: {after: $la, before: $lb}}
    + (if $rec == null then {} else {recovery: $rec} end)
    + (if $ban == null then {} else {banned: $ban} end)
    + (if $pass == null then {} else {pass_uuid: $pass} end)
    + (if $by == null then {} else {created_by: $by} end)
    + (if $days == null then {} else {days: $days} end)
    + (if $ip == null then {} else {limit_ip: $ip} end)
    + (if $q == null then {} else {quota: $q} end)
    + (if $bw == null then {} else {bandwidth_usage: $bw} end)'
}

# v2_set_quota USER BYTES RESET(yes|no): the quota set to BYTES (0 =
# unlimited), RESET yes = the usage to 0 too. The library setters take whole
# GB: a quota that is not (Potato's max_bw is imported in bytes) came out
# rounded down, under 1 GB as 0 = unlimited, even from a reset of the usage
# alone. Such a quota is written here as it is, with the setter's steps (a
# quota lock lifted once under the quota, the sync). Called under the
# account lock (v2_patch).
v2_set_quota() {
  local user="$1" b="$2" reset="$3" w n
  if (( b % V2_GB == 0 )); then
    "${V2_X}_set_quota" "$V2_DB" "$user" "$(( b / V2_GB ))" "$reset"; return
  fi
  (( b > 0 && b / V2_GB <= 999999 )) || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  db_account_exists "$V2_DB" "$user" || { err "account not found" >&2; return 4; }
  w="protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$user")' AND status!='deleted'"
  n=$(db_query "BEGIN IMMEDIATE;
                UPDATE accounts SET quota_bytes=${b}$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
                  updated_at=strftime('%s','now') WHERE ${w};
                UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
                WHERE ${w} AND status='suspended' AND note='quota'
                  AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');
                SELECT changes();
                COMMIT;") || { err "database update failed" >&2; return 1; }
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if [[ "$V2_X" == xr ]]; then
    (( n == 0 )) || xr_sync "$V2_DB" || return 1
  elif (( n > 0 )); then
    np_sync "$V2_DB" >&2 || warn "quota saved; $(np_label "$V2_DB") takes it at the next sync (within a minute)" >&2
  fi
  db_audit "quota" "$V2_DB" "$user" "$(v2_hum "$b") reset=${reset}"
}

# VAR NAME LO HI: sets VAR to the request's integer field (0 when absent).
# Not called inside $( ): v2_fail there only ended the subshell, the
# request went on with the error text in the variable.
v2_int() {
  local v n=0; v=$(v2_get "$2")
  if [[ -n "$v" ]]; then
    [[ "$v" =~ ^-?[0-9]{1,9}$ ]] || v2_fail 400 "$2: $3..$4"
    n=$(( 10#${v#-} )); [[ "$v" == -* ]] && n=$(( -n ))
    (( n >= $3 && n <= $4 )) || v2_fail 400 "$2: $3..$4"
  fi
  printf -v "$1" '%d' "$n"
}
v2_bool() { [[ "$(v2_get "$1")" == true ]] && echo true || echo false; }

v2_patch() {
  local users u out
  users=$(v2_get username)
  v2_int P_DAYS days -3650 3650; v2_int P_BAN banned -31536000 31536000
  v2_int P_IP limit_ip -10000 9999; v2_int P_QUOTA quota -10000 999999
  P_REPLACE=$(v2_bool is_replace); P_RECOVER=$(v2_bool recover); P_UNLOCK=$(v2_bool unlock)
  P_RESET=$(v2_bool reset_bandwidth_usage)
  P_HAS_IP=$(jq -r 'has("limit_ip") and .limit_ip != null' <<<"$V2_REQ")
  P_HAS_QUOTA=$(jq -r 'has("quota") and .quota != null' <<<"$V2_REQ")
  P_PASS=$(v2_get pass_uuid); P_BY=$(v2_get created_by)
  [[ -n "$P_BY" ]] && { v2_by "$P_BY"; unset ACC_CREATED_BY; }
  # The account's own password or UUID sent back is no change, and is not
  # checked: one imported from Potato (more characters allowed there) made
  # the whole PATCH, renewal included, fail. Only a new one must meet the
  # rule.
  if [[ -n "$P_PASS" ]] && [[ "$P_PASS" != "$(v2_cur_secret "$users")" ]]; then
    v2_secret "$P_PASS"; P_PASS="$V2_NEWSEC"
  fi
  # The same rules as the HTTP side.
  if [[ "$P_REPLACE" == true ]] && (( P_IP < 0 || P_QUOTA < 0 )); then
    v2_fail 400 "$(v2_t "with is_replace, limit_ip and quota cannot be negative" "dengan is_replace, limit_ip dan quota tidak boleh negatif")"
  fi
  (( P_BAN != 0 )) && [[ -n "$P_PASS" ]] && v2_fail 400 "$(v2_t "banned cannot be combined with pass_uuid" "banned tidak bisa digabung dengan pass_uuid")"
  (( P_BAN != 0 )) && [[ "$P_UNLOCK" == true ]] && v2_fail 400 "$(v2_t "banned cannot be combined with unlock" "banned tidak bisa digabung dengan unlock")"
  if [[ "$P_RECOVER" == true ]] && { [[ "$P_UNLOCK" == true || "$P_RESET" == true ]] || (( P_BAN != 0 )); }; then
    v2_fail 400 "$(v2_t "recover cannot be combined with unlock, banned or reset_bandwidth_usage" "recover tidak bisa digabung dengan unlock, banned atau reset_bandwidth_usage")"
  fi
  if [[ "$P_RECOVER" == true ]] && (( P_DAYS < 0 || P_DAYS > 365 || P_IP < 0 || P_QUOTA < 0 )); then
    v2_fail 400 "$(v2_t "recover: days 0-365, limit_ip and quota not negative" "recover: days 0-365, limit_ip dan quota tidak boleh negatif")"
  fi
  local list=(); V2_NOCHANGE=""
  if [[ "$users" == 0 ]]; then
    [[ -n "$P_PASS" ]] && v2_fail 400 "$(v2_t "pass_uuid cannot be used for many accounts at once" "pass_uuid tidak bisa untuk banyak akun sekaligus")"
    mapfile -t list < <(db_query "SELECT username FROM accounts WHERE protocol='$(sql_escape "$V2_DB")'
                                   AND status $([[ "$P_RECOVER" == true ]] && echo "IN ('expired','deleted')" || echo "IN ('active','suspended')")
                                   ORDER BY id;")
  else
    IFS=, read -r -a list <<<"$users"
    # A name given twice was changed twice (days, limit_ip and quota added
    # again): each once, in the order given.
    local -A seen=(); local uniq=()
    for u in "${list[@]}"; do [[ -n "${seen[$u]:-}" ]] || { seen[$u]=1; uniq+=("$u"); }; done
    list=("${uniq[@]}")
    (( ${#list[@]} >= 1 && ${#list[@]} <= 500 )) || v2_fail 400 "$(v2_t "Invalid username" "Username tidak valid")"
    for u in "${list[@]}"; do
      [[ "$u" != 0 ]] || v2_fail 400 "$(v2_t "'0' (all accounts) cannot be mixed with usernames" "'0' (semua akun) tidak bisa dicampur dengan username")"
      valid_username "$u" || v2_fail 400 "$(v2_t "Invalid username" "Username tidak valid"): ${u}"
    done
    (( ${#list[@]} > 1 )) && [[ -n "$P_PASS" ]] \
      && v2_fail 400 "$(v2_t "pass_uuid cannot be used for many accounts at once" "pass_uuid tidak bisa untuk banyak akun sekaligus")"
    # One account that does not exist: 404, as Get Account.
    if (( ${#list[@]} == 1 )) && [[ -z "$(v2_row "${list[0]}")" ]]; then
      v2_fail 404 "$(v2_t "Account not found" "Akun tidak ditemukan")"
    fi
  fi
  # One account given more days or recovered: the renewal notice (not for
  # many accounts at once).
  local before="" after="" one=false
  (( ${#list[@]} == 1 )) && [[ "$users" != 0 ]] && { (( P_DAYS > 0 )) || [[ "$P_RECOVER" == true ]]; } \
    && one=true
  out=$(mktemp) || v2_fail 500 "internal error"
  # api-exec is killed at RuntimeMaxSec (110 s): a PATCH of hundreds of
  # accounts was cut halfway with no answer, and a retry added "days" twice
  # to those already done. After 80 s the rest are answered as not done.
  local t0=$SECONDS
  for u in "${list[@]}"; do
    [[ -n "$u" ]] || continue
    if (( SECONDS - t0 >= 80 )); then
      jq -nc --arg u "$u" --arg r "$(v2_t "not done: time limit, send this account again" "belum diproses: batas waktu, kirim ulang akun ini")" \
        '{username: $u, status: false, reason: $r}' >>"$out"
      continue
    fi
    # Each account is read, worked out and written under the account lock:
    # v2_patch_one adds to the values it read (days, limit_ip, quota) and
    # sets the sums, so a second PATCH (a website sending twice) or a menu
    # renewal landing in between was lost. The lock counts depth, so the
    # library calls inside take it again. Busy for 15 s: this account is
    # answered as not done, the others still get their turn.
    if ! acc_lock 2>/dev/null; then
      V2_NOCHANGE=503
      jq -nc --arg u "$u" --arg r "$(v2_t "not done: another account change is still running, send this account again" "belum diproses: perubahan akun lain masih berjalan, kirim ulang akun ini")" \
        '{username: $u, status: false, reason: $r}' >>"$out"
      continue
    fi
    [[ "$one" == true ]] && before=$(v2_state "$u")
    v2_patch_one "$u" >>"$out"
    [[ "$one" == true ]] && after=$(v2_state "$u")
    acc_unlock
  done
  local j; j=$(jq -sc . "$out"); rm -f "$out"
  # One named account left unchanged (refused as it is now, or the lock was
  # busy): an error code, not 200 with status false in data, so a website
  # that checks only the HTTP code or meta does not take (and charge) it as
  # done. 409: its state refused it; 503: send it again. Changed in part
  # (an error after other fields were set) stays 200 with the details: a
  # retry would add days twice.
  if (( ${#list[@]} == 1 )) && [[ "$users" != 0 && -n "$V2_NOCHANGE" ]] \
     && [[ "$(jq -r '.[0].status' <<<"$j" 2>/dev/null)" == false ]]; then
    reply "$V2_NOCHANGE" "$V2_NOCHANGE" "$(jq -r '.[0].reason // "not done" | if type == "array" then join("; ") else . end' <<<"$j")" "$j"
  fi
  if [[ -n "$before" ]]; then
    # Renewed: a later expiry, or back from RECOVERY to a live account.
    if [[ -n "$after" && "$after" != "$before" && "${after%%|*}" =~ ^(active|suspended)$ ]] \
       && { (( ${after#*|} > ${before#*|} )) || [[ ! "${before%%|*}" =~ ^(active|suspended)$ ]]; }; then
      notify renew "$V2_DB" "${list[0]}" "${after#*|}"
    fi
  fi
  v2_ok "${j:-[]}"
}
# v2_cur_secret USER: the account's secret ("" when USER is not one name or
# has no account).
v2_cur_secret() {
  valid_username "$1" || return 0
  db_query "SELECT secret FROM accounts WHERE protocol='$(sql_escape "$V2_DB")'
            AND username='$(sql_escape "$1")' LIMIT 1;"
}
# v2_state USER: "status|expired_at" of the account ("" when there is none).
v2_state() {
  db_query "SELECT status || '|' || expired_at FROM accounts
            WHERE protocol='$(sql_escape "$V2_DB")' AND username='$(sql_escape "$1")';"
}

# ---- bot_config (Telegram) ----
# One bot sends the server report and, unless a backup bot is set, the
# backups (backup.sh uses ${AS_ETC}/bot-backup.key when it is there).
V2_BOTKEY_BACKUP="${AS_ETC}/bot-backup.key"
v2_bot_name() {  # TOKEN -> its @username ("" when Telegram cannot be asked)
  [[ -n "$1" ]] || return 0
  printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${1}/getMe")" \
    | curl -s --max-time 8 --config - 2>/dev/null | jq -r 'if .ok then .result.username // "" else "" end' 2>/dev/null
}
v2_bot_ok() {  # TOKEN: refused only when Telegram itself says it is wrong
  local r
  r=$(printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${1}/getMe")" \
      | curl -s --max-time 8 --config - 2>/dev/null)
  [[ "$r" != *'"ok":false'* ]]
}
v2_bot_get() {
  local tn tb chat notif=off backup=off k v
  tn=$(tr -d '[:space:]' 2>/dev/null <"$AS_BOTKEY")
  tb=$(tr -d '[:space:]' 2>/dev/null <"$V2_BOTKEY_BACKUP"); [[ -n "$tb" ]] || tb="$tn"
  chat=$(tr -d '[:space:]' 2>/dev/null <"$AS_CHATID"); [[ "$chat" =~ ^-?[0-9]{1,20}$ ]] || chat=0
  while IFS='=' read -r k v; do
    case "$k" in NOTIF) notif="$v" ;; BACKUP) backup="$v" ;; esac
  done < <(bot-notify show 2>/dev/null)
  local nn nb
  nn=$(v2_bot_name "$tn")
  if [[ "$tb" == "$tn" ]]; then nb="$nn"; else nb=$(v2_bot_name "$tb"); fi
  v2_ok "$(VPNAUTO_TN="$tn" VPNAUTO_TB="$tb" jq -nc --argjson chat "$chat" --arg nn "$nn" --arg nb "$nb" \
    --argjson sn "$([[ "$notif" == on ]] && echo true || echo false)" \
    --argjson sb "$([[ "$backup" == on ]] && echo true || echo false)" '
    {chat_id: $chat, send_bot_backup: $sb, send_bot_notif: $sn,
     token_bot_backup: $ENV.VPNAUTO_TB, token_bot_notif: $ENV.VPNAUTO_TN,
     username_bot_backup: $nb, username_bot_notif: $nn}')"
}
v2_bot_set() {
  local chat tn tb sn sb rx='^[0-9]{5,12}:[A-Za-z0-9_-]{30,64}$'
  chat=$(v2_get chat_id); tn=$(v2_get bot_notif); tb=$(v2_get bot_backup)
  sn=$(v2_get send_bot_notif); sb=$(v2_get send_bot_backup)
  [[ -z "$chat" || "$chat" =~ ^-?[0-9]{1,20}$ ]] || v2_fail 400 "chat_id: $(v2_t "a number" "harus angka")"
  [[ -n "$chat" || -s "$AS_CHATID" ]] || v2_fail 400 "chat_id: $(v2_t "required (not configured yet)" "wajib (belum diatur)")"
  [[ -z "$tn" || "$tn" =~ $rx ]] || v2_fail 400 "bot_notif: $(v2_t "not a bot token" "bukan token bot")"
  [[ -z "$tb" || "$tb" =~ $rx ]] || v2_fail 400 "bot_backup: $(v2_t "not a bot token" "bukan token bot")"
  [[ -z "$sn" || "$sn" == true || "$sn" == false ]] || v2_fail 400 "send_bot_notif: true / false"
  [[ -z "$sb" || "$sb" == true || "$sb" == false ]] || v2_fail 400 "send_bot_backup: true / false"
  [[ -n "$tn" || -s "$AS_BOTKEY" || ( -z "$sn" && -z "$sb" && -z "$tb" ) ]] \
    || v2_fail 400 "bot_notif: $(v2_t "required (no bot configured yet)" "wajib (belum ada bot)")"
  [[ -z "$tn" ]] || v2_bot_ok "$tn" || v2_fail 400 "bot_notif: $(v2_t "Telegram refused this token" "token ditolak Telegram")"
  [[ -z "$tb" ]] || v2_bot_ok "$tb" || v2_fail 400 "bot_backup: $(v2_t "Telegram refused this token" "token ditolak Telegram")"
  ( umask 077
    [[ -n "$chat" ]] && printf '%s\n' "$chat" >"$AS_CHATID"
    [[ -n "$tn" ]] && printf '%s\n' "$tn" >"$AS_BOTKEY"
    if [[ -n "$tb" ]]; then
      if [[ "$tb" == "$(tr -d '[:space:]' 2>/dev/null <"$AS_BOTKEY")" ]]; then rm -f "$V2_BOTKEY_BACKUP"
      else printf '%s\n' "$tb" >"$V2_BOTKEY_BACKUP"; fi
    fi ) || v2_fail 500 "could not save the bot settings"
  if [[ -n "$sn" ]]; then
    v2_try bot-notify set NOTIF "$([[ "$sn" == true ]] && echo on || echo off)" || v2_fail 500 "$V2_ERR"
  fi
  if [[ -n "$sb" ]]; then
    v2_try bot-notify set BACKUP "$([[ "$sb" == true ]] && echo on || echo off)" || v2_fail 500 "$V2_ERR"
  fi
  db_audit "bot_config" "" "" "api"
  reply 204 204 "No Content" 'null'
}

# ---- entry: api-exec's v2-ACTION ----
v2_main() {
  local act="$1"
  V2_REQ="$2"
  jq -e 'type == "object"' <<<"$V2_REQ" >/dev/null 2>&1 || v2_fail 400 "invalid request"
  [[ "$(v2_get lang)" == id ]] && V2_LANG=id
  case "$act" in
    v2-bot-get) v2_bot_get ;;
    v2-bot-set) v2_bot_set ;;
  esac
  v2_proto "$(v2_get proto)"
  case "$act" in
    v2-list)   v2_list ;;
    v2-get)    v2_get_one ;;
    v2-create) v2_create ;;
    v2-trial)  v2_trial ;;
    v2-delete) v2_delete ;;
    v2-patch)  v2_patch ;;
    *) v2_fail 404 "unknown action" ;;
  esac
}
