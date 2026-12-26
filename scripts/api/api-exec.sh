#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Root side of the HTTP API (see api-setup)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# The HTTP server (vpnauto-api) runs as an unprivileged user. For each account
# change it connects to /run/vpnauto-api-exec.sock (group vpnauto-api only);
# systemd starts this script as root for that one connection, with the
# socket as stdin and stdout.
#
# Request : ACTION and its arguments, each ending in a NUL byte.
# Response: one JSON object {"http": HTTP status, "code": meta.code,
#           "message": "...", "data": {...}}; the server sends it on as
#           {"meta": {"code", "status", "ip_address", "message"}, "data"}.
#
# The data, messages and codes are those of the API websites are written
# for (Potato Tunneling's "API 2.0"), so one website drives both panels:
# field names, key order, ints vs strings, and HTTP 400 with meta.code 401
# for a username that does not exist (or is taken).
#
# Every argument is checked again here: this script trusts nothing the HTTP
# side sends. Accounts are changed through the same library functions as
# the menu (locking, rollback, Xray sync).
. "${VPNAUTO_LIB:-/usr/sbin/vpnauto/lib}/xray.sh"
require_root >/dev/null || exit 1
export AS_ACTOR="api"
# err/ok/warn print colours; the messages go into JSON here.
# shellcheck disable=SC2034
RED="" GREEN="" YELLOW="" CYAN="" WHITE="" NC=""
db_init >/dev/null 2>&1

TRIAL_MAX_SECS=$(( 7 * 86400 ))

# reply HTTP CODE MESSAGE [DATA_JSON]: answers and exits. CODE is meta.code.
# A Telegram notice set by notify goes out after a 2xx answer, once the
# socket is closed: the website does not wait for Telegram.
# DATA reaches jq on stdin, not as an argument: one argument is at most
# 128 KiB (a list of 100 Xray accounts, or a PATCH of hundreds, is more, and
# jq never ran: a 500 after the change was made), and /proc/PID/cmdline,
# which every local user can read, would show the passwords and keys in it.
reply() {
  jq -c --argjson http "$1" --argjson code "$2" --arg msg "$3" \
    '{http: $http, code: $code, message: $msg, data: .}' <<<"${4:-"{}"}"
  if (( ${#NOTIFY[@]} )) && [[ "$1" == 2?? ]]; then
    exec 0</dev/null 1>/dev/null
    notify_send "${NOTIFY[@]}" 2>/dev/null
  fi
  exit 0
}

# ---- Telegram notices (the ones the menus send) ----
# notify EVENT PROTO USER [NEW_EXPIRY]: EVENT create (trial or not, as the
# account's kind says), renew or delete; sent by reply.
NOTIFY=()
notify() { NOTIFY=("$@"); }
notify_send() {
  local ev="$1" p="$2" u="$3" new="${4:-}" name row sec exp kind="" by="" text
  tg_is_configured || return 0
  case "$p" in
    ssh) name="SSH" ;; vmess|vless|trojan) name=$(label "$p") ;;
    *) declare -F np_label >/dev/null || return 0; name=$(np_label "$p"); name=${name^^} ;;
  esac
  row=$(db_query "SELECT secret, expired_at, kind, created_by FROM accounts
                  WHERE protocol='$(sql_escape "$p")' AND username='$(sql_escape "$u")';" $'\x1f')
  IFS=$'\x1f' read -r sec exp kind by <<<"$row"
  [[ "$kind" == TRIAL ]] && kind=trial || kind=""
  case "$ev" in
    create)
      [[ -n "$row" ]] || return 0
      case "$p" in
        ssh) text=$(ssh_tg_text "$u" "$sec" "$exp" "$kind") ;;
        vmess|vless|trojan) text=$(xr_tg_text "$p" "$u" "$sec" "$exp" "$kind") ;;
        *) text=$(np_tg_text "$p" "$u" "${name} $([[ "$kind" == trial ]] && echo TRIAL || echo ACCOUNT)") ;;
      esac
      [[ -n "$text" ]] || return 0
      text+=$'\n'"<b>Via :</b> API${by:+ ($(html_escape "$by"))}"
      ;;
    renew)
      [[ "${new:-$exp}" =~ ^[0-9]+$ ]] || return 0
      text="<b>[ ${name} RENEWED ]</b>%0AUsername: <code>$(html_escape "$u")</code>%0ANew expiry: <code>$(acc_exp_disp "${new:-$exp}" trial)</code>%0AVia: API"
      ;;
    delete)
      text="<b>[ ${name} DELETED ]</b>%0AUsername: <code>$(html_escape "$u")</code>%0AVia: API"
      ;;
    *) return 0 ;;
  esac
  tg_send "$text" >/dev/null
}
fail() { reply "$1" "$1" "$2"; }
success() { reply 200 200 "$1" "$2"; }
# The reference API's answer for a username that does not exist; a taken
# one is answered the same way.
no_client()    { reply 400 401 "Client ${1} not exists, Try another name"; }
client_taken() { reply 400 401 "Client ${1} already exists, Try another name"; }

# Runs a library function; on failure answers with its last error line.
# Return codes used by the libraries: 4 not found, 8 bad or taken secret,
# 9 name taken; anything else is a refusal or an internal failure. CLIENT is
# the username the request is about (for the not found / taken answers).
OUT="" CLIENT=""
run_lib() {
  local tmp rc msg code
  tmp=$(mktemp) || fail 500 "internal error"
  "$@" >"$tmp" 2>&1; rc=$?
  OUT=$(cat "$tmp"); rm -f "$tmp"
  (( rc == 0 )) && return 0
  msg=$(grep -a '\[ERROR\]' <<<"$OUT" | tail -1 | sed 's/^.*\[ERROR\] *//')
  # The codes the libraries mean are kept as they are. Anything else is told
  # apart by its message; with no [ERROR] line at all (a database or sync
  # step failed) it is a server fault, so a website may retry it.
  case "$rc" in
    4) [[ -n "$CLIENT" ]] && no_client "$CLIENT"; fail 400 "${msg:-account not found}" ;;
    9) [[ -n "$CLIENT" ]] && client_taken "$CLIENT"; fail 400 "${msg:-username already exists}" ;;
    8) fail 400 "${msg:-invalid password}" ;;
  esac
  [[ -n "$msg" ]] || fail 500 "request failed on the server"
  code=400
  [[ "$msg" == *"failed"* || "$msg" == *"did not"* || "$msg" == *"cannot"* || "$msg" == *"could not"* \
     || "$msg" == *"no free address"* ]] && code=500
  [[ "$msg" == *"still running"* ]] && code=503
  fail "$code" "$msg"
}

# ---- input checks (the HTTP side checks the same) ----
need_user()  { valid_username "$1" || fail 400 "invalid username (3-32 characters: letters, numbers, _)"; }
need_days()  { valid_days "$1" || fail 400 "expired must be a number of days, 1-3650"; }
need_ip()    { [[ "$1" =~ ^[0-9]{1,4}$ ]] || fail 400 "limitip must be a number, 0-9999 (0 = unlimited)"; }
need_gb()    { [[ "$1" =~ ^[0-9]{1,6}$ ]] || fail 400 "kuota must be a number of GB, 0-999999 (0 = unlimited)"; }
need_proto() { xr_proto_ok "$1" || fail 400 "unknown protocol"; }
need_xray()  { xr_installed || fail 503 "Xray is not installed on this server"; }
# Trial length ("30m", "2h", "1d") -> SECS. Sets a variable instead of
# printing: fail() must run in this shell, not in a $( ) subshell.
need_trial() {
  valid_duration "$1" || fail 400 "timelimit must look like 30m, 2h or 1d"
  SECS=$(duration_to_seconds "$1")
  (( SECS > 0 && SECS <= TRIAL_MAX_SECS )) || fail 400 "timelimit must be at most 7d"
}

# ---- accounts ----
# One account's row into R_SECRET R_EXP R_STATUS R_QUOTA; fails when there
# is none. Run it in this shell (it sets variables).
acc_row() {
  local row
  row=$(db_query "SELECT secret, expired_at, status, quota_bytes
                  FROM accounts WHERE protocol='$(sql_escape "$1")'
                    AND username='$(sql_escape "$2")' AND status!='deleted' LIMIT 1;" $'\x1f')
  [[ -n "$row" ]] || return 1
  IFS=$'\x1f' read -r R_SECRET R_EXP R_STATUS R_QUOTA <<<"$row"
  [[ "$R_EXP" =~ ^[0-9]{1,12}$ ]] || R_EXP=0
  [[ "$R_QUOTA" =~ ^[0-9]{1,18}$ ]] || R_QUOTA=0
  return 0
}
# need_client PROTO USER: the account must exist (else the not found answer).
need_client() { CLIENT="$2"; acc_row "$1" "$2" || no_client "$2"; }


# ---- answers (data objects) ----
# These print JSON and run inside $( ): they never call fail.
day() { date -d "@$1" +%Y-%m-%d; }
# A quota as the reference API shows it: "UL" (unlimited) or "100GB".
quota_hum() {
  if [[ "$1" =~ ^[0-9]{1,18}$ ]] && (( 10#$1 > 0 )); then echo "$(( 10#$1 / XR_GB ))GB"; else echo "UL"; fi
}

# Create, trial and check of VMess, VLESS, Trojan (model Create_xray).
# TIME is "" except for a new trial (its timelimit). Port, path and link keys
# this server has no value for stay, as "" (Trojan: none, upntls).
# servername and pubkey: SlowDNS's NS and public key, as in SSH answers (the
# links work inside SlowDNS too); "" while SlowDNS is not set up or does
# not carry Xray (xr_sd_on).
xr_data() {
  local proto="$1" user="$2" time="${3:-}" links
  links=$(xr_links "$proto" "$user" "$R_SECRET" \
    | jq -Rnc '[inputs | capture("^(?<k>[a-z]+)\\|(?<v>.*)$")? | {(.k): .v}] | add // {}') || return 1
  # The UUID/password reaches jq in its environment (VPNAUTO_SECRET), and the
  # links (which hold it too) on stdin, not on its command line:
  # /proc/PID/cmdline is readable by every local user (xray, haproxy,
  # customers' shells), environ only by root.
  VPNAUTO_SECRET="$R_SECRET" jq -c --arg host "$(get_domain)" --arg isp "$(server_isp)" --arg city "$(server_city)" \
    --arg user "$user" --arg exp "$(day "$R_EXP")" --arg time "$time" \
    --arg ns "$(xr_sd_on && sd_nsdomain)" --arg pub "$(xr_sd_on && sd_pubkey)" \
    --arg tls "$(xr_ports_tls "$proto")" --arg none "$(xr_ports_none "$proto")" \
    --arg any "$(xr_ports_any "$proto")" \
    --arg stn "$(xr_ws_path "$proto")" --arg multi "$(xr_multi_path "$proto")" \
    --arg grpc "$(xr_grpc_service "$proto")" --arg up "$(xr_hu_path "$proto")" '
    . as $l | $ENV.VPNAUTO_SECRET as $id |
    {hostname: $host, ISP: $isp, CITY: $city, username: $user, expired: $exp, uuid: $id, time: $time,
     servername: (if $pub == "" then "" else $ns end), pubkey: $pub,
     port: {tls: $tls, none: $none, any: $any},
     path: {stn: $stn, multi: $multi, grpc: $grpc, up: $up},
     link: ({tls: "", none: "", grpc: "", uptls: "", upntls: ""}
            | with_entries(.value = (($l[.key] // "") | tostring)))}' <<<"$links"
}

# Create, trial and check of SSH (model SshVpnStyle). The ports come from
# acc_ports; the keys typed integer in the reference API are numbers when
# they hold one port, and "" when this server does not offer them.
ssh_data() {
  local user="$1" time="${2:-}"
  VPNAUTO_SECRET="$R_SECRET" jq -nc --arg host "$(get_domain)" --arg isp "$(server_isp)" --arg city "$(server_city)" \
    --arg user "$user" --arg ns "$(sd_nsdomain)" --arg pub "$(sd_pubkey)" \
    --arg exp "$(day "$R_EXP")" --arg time "$time" \
    --arg tls "$(acc_ports tls)" --arg none "$(acc_ports none)" --arg any "$(acc_ports any)" \
    --arg ovpntcp "$(acc_ports ovpntcp)" --arg ovpnudp "$(acc_ports ovpnudp)" \
    --arg slowdns "$(acc_ports slowdns)" --arg sshohp "$(acc_ports sshohp)" \
    --arg ovpnohp "$(acc_ports ovpnohp)" --arg squid "$(acc_ports squid)" \
    --arg udpcustom "$(acc_ports udpcustom)" --arg udpgw "$(acc_ports udpgw)" '
    def int: if test("^[0-9]{1,5}$") then tonumber else . end;
    $ENV.VPNAUTO_SECRET as $pass |
    {hostname: $host, ISP: $isp, CITY: $city, username: $user, servername: $ns, pubkey: $pub,
     password: $pass, exp: $exp, time: $time,
     port: {tls: $tls, none: $none, any: $any, ovpntcp: ($ovpntcp | int), ovpnudp: ($ovpnudp | int),
            slowdns: $slowdns, sshohp: ($sshohp | int), ovpnohp: ($ovpnohp | int),
            squid: ($squid | int), udpcustom: $udpcustom, udpgw: $udpgw},
     payloadws: {
       payloadcdn: "GET / HTTP/1.1[crlf]Host: [host_port][crlf]User-Agent: [ua][crlf]Upgrade: websocket[crlf][crlf]",
       payloadwithpath: "GET /worryfree/ssh HTTP/1.1[crlf]Host: BUG[crlf]User-Agent: [ua][crlf]Upgrade: websocket[crlf][crlf]"}}'
}

# Renew (RenewAccountStyle): the quota, and the period added, from - to.
renew_data() {  # USER DAYS NEW_EXPIRY_EPOCH
  local from=$(( 10#$3 - 10#$2 * 86400 ))
  jq -nc --arg u "$1" --arg q "$(quota_hum "$R_QUOTA")" --arg f "$(day "$from")" --arg t "$(day "$3")" \
    '{username: $u, quota: $q, from: $f, to: $t}'
}

# Lock and unlock (LockandUnlocked).
lock_data() {
  VPNAUTO_SECRET="$R_SECRET" jq -nc --arg u "$1" --arg st "$R_STATUS" --arg e "$(day "$R_EXP")" \
    '$ENV.VPNAUTO_SECRET as $p | {username: $u, pass_uuid: $p,
      status_lock: (if $st == "suspended" then "LOCKED" else "UNLOCKED" end), expired: $e}'
}

# Modify (ModifyAccountStyle): the new password or UUID.
modify_data() { VPNAUTO_SECRET="$R_SECRET" jq -nc --arg u "$1" '{username: $u, pass_uuid: $ENV.VPNAUTO_SECRET}'; }

# Delete (DeleteAccount).
delete_data() { jq -nc --arg u "$1" '{username: $u}'; }

# Limit IP and quota changes (FeaturesChangeStyle); USER "*" is "all".
feature_data() {
  jq -nc --arg u "$1" --arg m "$2" '{username: (if $u == "*" then "all" else $u end), message: $m}'
}

# answer MESSAGE FUNCTION ARGS...: success with the function's JSON.
answer() {
  local msg="$1" j; shift
  j=$("$@") && [[ -n "$j" ]] || fail 500 "internal error"
  success "$msg" "$j"
}

label() {
  case "$1" in
    ssh) echo "SSH" ;; vmess) echo "VMESS" ;; vless) echo "VLESS" ;; trojan) echo "TROJAN" ;;
    *) echo "${1^^}" ;;
  esac
}

# The new expiry (epoch) a renewal printed last.
renewed_to() {
  local new
  new=$(grep -E '^[0-9]{1,12}$' <<<"$OUT" | tail -1)
  [[ -n "$new" ]] || fail 500 "renewal result unknown"
  NEW="$new"
}

# Limit IP message: USER|* N LABEL.
limitip_msg() {
  local n=$(( 10#$2 )) what="Limit IP"
  [[ "$1" == "*" ]] && what="Limit IP of every $3 account"
  if (( n == 0 )); then echo "${what} set to unlimited"; else echo "${what} set to ${n}"; fi
}
# Quota message: USER|* GB yes|no LABEL.
quota_msg() {
  local gb=$(( 10#$2 )) what="Limit Quota" q
  [[ "$1" == "*" ]] && what="Limit Quota of every $4 account"
  if (( gb == 0 )); then q="UL"; else q="${gb}GB"; fi
  echo "${what} set to ${q}$([[ "$3" == yes ]] && echo ", usage reset")"
}

# ---- read the request ----
mapfile -d '' -n 12 -t A < <(head -c 65536)
(( ${#A[@]} >= 1 )) || fail 400 "empty request"
act="${A[0]}"
for v in "${A[@]}"; do
  [[ "$v" != *[[:cntrl:]]* ]] || fail 400 "invalid characters in the request"
done

case "$act" in
  # ---------------- SSH ----------------
  ssh-create)   # USER PASS LIMITIP DAYS
    need_user "${A[1]}"; need_ip "${A[3]:-}"; need_days "${A[4]:-}"
    valid_password "${A[2]:-}" || fail 400 "password must be ${PASSWORD_RULE}"
    CLIENT="${A[1]}"
    run_lib acc_ssh_create "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]}"
    acc_row ssh "${A[1]}" || fail 500 "internal error"
    notify create ssh "${A[1]}"
    answer "Create SSH Success" ssh_data "${A[1]}" ""
    ;;
  ssh-trial)    # DURATION LIMITIP
    need_trial "${A[1]:-}"; need_ip "${A[2]:-}"
    for _ in 1 2 3 4 5; do
      user=$(trial_user)
      db_account_exists ssh "$user" || id "$user" &>/dev/null || break
    done
    pass=$(trial_pass)
    run_lib acc_ssh_create_at "$user" "$pass" "${A[2]}" "$(( $(date +%s) + SECS ))" "trial ${A[1]}"
    acc_row ssh "$user" || fail 500 "internal error"
    notify create ssh "$user"
    answer "Create SSH Success" ssh_data "$user" "${A[1]}"
    ;;
  ssh-get)      # USER
    need_user "${A[1]:-}"; need_client ssh "${A[1]}"
    answer "Create SSH Success" ssh_data "${A[1]}" ""
    ;;
  ssh-delete)   # USER
    need_user "${A[1]:-}"; need_client ssh "${A[1]}"
    run_lib acc_ssh_delete "${A[1]}"
    notify delete ssh "${A[1]}"
    answer "Delete SSH Success" delete_data "${A[1]}"
    ;;
  ssh-renew)    # USER DAYS
    need_user "${A[1]:-}"; need_days "${A[2]:-}"; need_client ssh "${A[1]}"
    run_lib acc_ssh_renew "${A[1]}" "${A[2]}"
    renewed_to
    R_QUOTA=0   # SSH traffic is not counted: unlimited
    notify renew ssh "${A[1]}" "$NEW"
    answer "Renew SSH Success" renew_data "${A[1]}" "${A[2]}" "$NEW"
    ;;
  ssh-lock)     # USER
    need_user "${A[1]:-}"; need_client ssh "${A[1]}"
    run_lib acc_ssh_lock "${A[1]}"
    acc_row ssh "${A[1]}" || fail 500 "internal error"
    answer "Lock SSH Success" lock_data "${A[1]}"
    ;;
  ssh-unlock)   # USER [PASS]
    need_user "${A[1]:-}"
    need_client ssh "${A[1]}"
    # The account's own password sent back is no change: an imported one
    # (Potato allows more characters) is kept, not refused by the rule
    # below, which only a new password has to meet.
    pass="${A[2]:-}"
    [[ "$pass" == "$R_SECRET" ]] && pass=""
    [[ -z "$pass" ]] || valid_password "$pass" || fail 400 "password must be ${PASSWORD_RULE}"
    run_lib acc_ssh_unlock "${A[1]}" "$pass"
    acc_row ssh "${A[1]}" || fail 500 "internal error"
    answer "Unlock SSH Success" lock_data "${A[1]}"
    ;;
  ssh-modify)   # USER PASS
    need_user "${A[1]:-}"
    valid_password "${A[2]:-}" || fail 400 "pass_uuid must be ${PASSWORD_RULE}"
    need_client ssh "${A[1]}"
    run_lib acc_ssh_set_password "${A[1]}" "${A[2]}"
    acc_row ssh "${A[1]}" || fail 500 "internal error"
    answer "Modify SSH Success" modify_data "${A[1]}"
    ;;
  ssh-limitip)  # USER|* N
    [[ "${A[1]:-}" == "*" ]] || { need_user "${A[1]:-}"; need_client ssh "${A[1]}"; }
    need_ip "${A[2]:-}"
    run_lib acc_ssh_set_limitip "${A[1]}" "${A[2]}"
    answer "Change Limit IP SSH Success" feature_data "${A[1]}" "$(limitip_msg "${A[1]}" "${A[2]}" SSH)"
    ;;

  # ---------------- XRAY ----------------
  xr-create)    # PROTO USER LIMITIP DAYS GB [SECRET]
    need_proto "${A[1]:-}"; need_xray; need_user "${A[2]:-}"; need_ip "${A[3]:-}"; need_days "${A[4]:-}"
    need_gb "${A[5]:-}"
    secret="${A[6]:-}"
    if [[ -n "$secret" ]]; then
      [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && secret="${secret,,}"
      xr_valid_secret "${A[1]}" "$secret" || {
        [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && fail 400 "uuidv2 must be a UUID"
        fail 400 "uuidv2 (password) must be ${PASSWORD_RULE}"; }
    else
      secret=$(xr_new_secret "${A[1]}")
    fi
    days=$(( 10#${A[4]} ))
    CLIENT="${A[2]}"
    run_lib xr_create_at "${A[1]}" "${A[2]}" "$secret" "${A[3]}" "$(( $(date +%s) + days * 86400 ))" \
      "ip=$(( 10#${A[3]} )) days=${days} quota=$(( 10#${A[5]} ))GB" "${A[5]}"
    acc_row "${A[1]}" "${A[2]}" || fail 500 "internal error"
    notify create "${A[1]}" "${A[2]}"
    answer "Create $(label "${A[1]}") Success" xr_data "${A[1]}" "${A[2]}" ""
    ;;
  xr-trial)     # PROTO DURATION LIMITIP GB
    need_proto "${A[1]:-}"; need_xray
    need_trial "${A[2]:-}"; need_ip "${A[3]:-}"; need_gb "${A[4]:-}"
    for _ in 1 2 3 4 5; do
      user=$(trial_user)
      xr_user_taken "${A[1]}" "$user" || break
    done
    for _ in 1 2 3 4 5; do
      sec=$(xr_new_secret "${A[1]}")
      xr_secret_taken "${A[1]}" "$sec" || break
    done
    run_lib xr_create_at "${A[1]}" "$user" "$sec" "${A[3]}" \
      "$(( $(date +%s) + SECS ))" "trial ${A[2]}" "${A[4]}"
    acc_row "${A[1]}" "$user" || fail 500 "internal error"
    notify create "${A[1]}" "$user"
    answer "Create $(label "${A[1]}") Success" xr_data "${A[1]}" "$user" "${A[2]}"
    ;;
  xr-get)       # PROTO USER
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"
    answer "Create $(label "${A[1]}") Success" xr_data "${A[1]}" "${A[2]}" ""
    ;;
  xr-delete)    # PROTO USER
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"
    run_lib xr_delete "${A[1]}" "${A[2]}"
    notify delete "${A[1]}" "${A[2]}"
    answer "Delete $(label "${A[1]}") Success" delete_data "${A[2]}"
    ;;
  xr-renew)     # PROTO USER DAYS [GB]
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"; need_days "${A[3]:-}"
    [[ -z "${A[4]:-}" ]] || need_gb "${A[4]}"
    need_client "${A[1]}" "${A[2]}"
    run_lib xr_renew "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]:-}"
    renewed_to
    acc_row "${A[1]}" "${A[2]}" || fail 500 "internal error"
    notify renew "${A[1]}" "${A[2]}" "$NEW"
    answer "Renew $(label "${A[1]}") Success" renew_data "${A[2]}" "${A[3]}" "$NEW"
    ;;
  xr-lock)      # PROTO USER
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"
    run_lib xr_lock "${A[1]}" "${A[2]}"
    acc_row "${A[1]}" "${A[2]}" || fail 500 "internal error"
    answer "Lock $(label "${A[1]}") Success" lock_data "${A[2]}"
    ;;
  xr-unlock)    # PROTO USER
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"
    run_lib xr_unlock "${A[1]}" "${A[2]}"
    acc_row "${A[1]}" "${A[2]}" || fail 500 "internal error"
    answer "Unlock $(label "${A[1]}") Success" lock_data "${A[2]}"
    ;;
  xr-modify)    # PROTO USER SECRET
    need_proto "${A[1]:-}"; need_user "${A[2]:-}"
    secret="${A[3]:-}"
    [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && secret="${secret,,}"
    xr_valid_secret "${A[1]}" "$secret" || {
      [[ "${A[1]}" == vmess || "${A[1]}" == vless ]] && fail 400 "pass_uuid must be a UUID"
      fail 400 "pass_uuid must be ${PASSWORD_RULE}"; }
    need_client "${A[1]}" "${A[2]}"
    run_lib xr_set_secret "${A[1]}" "${A[2]}" "$secret"
    acc_row "${A[1]}" "${A[2]}" || fail 500 "internal error"
    answer "Modify $(label "${A[1]}") Success" modify_data "${A[2]}"
    ;;
  xr-limitip)   # PROTO USER|* N
    need_proto "${A[1]:-}"
    [[ "${A[2]:-}" == "*" ]] || { need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"; }
    need_ip "${A[3]:-}"
    run_lib xr_set_limitip "${A[1]}" "${A[2]}" "${A[3]}"
    answer "Change Limit IP $(label "${A[1]}") Success" feature_data "${A[2]}" \
      "$(limitip_msg "${A[2]}" "${A[3]}" "$(label "${A[1]}")")"
    ;;
  xr-quota)     # PROTO USER|* GB yes|no
    need_proto "${A[1]:-}"
    [[ "${A[2]:-}" == "*" ]] || { need_user "${A[2]:-}"; need_client "${A[1]}" "${A[2]}"; }
    need_gb "${A[3]:-}"
    [[ "${A[4]:-}" == yes || "${A[4]:-}" == no ]] || fail 400 "reset_bw must be \"yes\" or \"no\""
    run_lib xr_set_quota "${A[1]}" "${A[2]}" "${A[3]}" "${A[4]}"
    answer "Change Limit Quota $(label "${A[1]}") Success" feature_data "${A[2]}" \
      "$(quota_msg "${A[2]}" "${A[3]}" "${A[4]}" "$(label "${A[1]}")")"
    ;;

  # ---------------- /vps/new/ (API 2.9) ----------------
  v2-*)         # JSON (api-v2.sh)
    . "${VPNAUTO_LIB:-/usr/sbin/vpnauto/lib}/api-v2.sh" || fail 500 "internal error"
    v2_main "$act" "${A[1]:-}"
    fail 500 "internal error"
    ;;

  # ---------------- SERVER ----------------
  facts)        # for the server itself: meta.ip_address and the brand
    j=$(jq -nc --arg ip "$(get_ip)" --arg brand "$(get_brand)" '{ip: $ip, brand: $brand}') \
      || fail 500 "internal error"
    success "ok" "$j"
    ;;
  *)
    fail 404 "unknown action"
    ;;
esac
