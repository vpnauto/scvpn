#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Accounts of the protocol added for Potato's API 2.9: ZiVPN
#              (NoobzVPN, Hysteria2, L2TP/IPsec and WireGuard were taken
#              out again on 2026-12-09, at the owner's request)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# The panel database is the source of truth, as for Xray: an account is a
# row (protocol zivpn) and the protocol's server is made to match the rows by its backend's sync. Every
# change here is one database update followed by that sync; when the sync
# fails the row is put back, so the panel never says "created" (or
# "deleted") for something the server did not take.
#
# Backends (one library each, PREFIX_ functions):
#   zivpn     zv  zivpn.sh
# Each defines:
#   PREFIX_installed            the server is set up here
#   PREFIX_valid_user U         (optional) a stricter name rule
#   PREFIX_sync                 make the server match the active rows, and
#                               end the sessions of accounts that are not
#                               active (expired, locked, deleted)
#   PREFIX_valid_secret S       the secret's format (password)
#   PREFIX_new_secret           a new random secret
#   PREFIX_secret_rule          the format in words (for messages)
#   PREFIX_on_insert USER       extra rows for a new account (may fail)
#   PREFIX_on_purge USER        remove those rows (account gone for good)
#   PREFIX_details USER         "Key|value" lines: what a customer needs
#   PREFIX_online               "USER<TAB>EPOCH<TAB>ADDRESS" per session
#   PREFIX_usage                "USER BYTES" traffic since the last call
#   PREFIX_kick USER            (optional) end USER's sessions now
# The secret is accounts.secret: the password.
#
# Account notes keep the meaning they have for Xray: locked (operator),
# quota (quota used up), iplimit-until:<epoch> (a timed lock: Limit IP or
# the API's "banned"). xp-proto (every minute) expires accounts, lifts
# timed locks, adds the traffic, enforces quota and Limit IP, and syncs.
# ========================================================
[[ -n "${__AS_PROTO_LOADED:-}" ]] && return 0
__AS_PROTO_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

# shellcheck disable=SC2034  # used by xp-proto, the API and the menus
NP_PROTOS="zivpn"
# shellcheck disable=SC2034
NP_PROTOS_SQL="'zivpn'"
NP_GB=1073741824

np_proto_ok() { case "$1" in zivpn) return 0 ;; esac; return 1; }
np_prefix() {
  case "$1" in
    zivpn) echo zv ;;
    *) return 1 ;;
  esac
}
np_label() {
  case "$1" in
    zivpn) echo "ZiVPN" ;; *) echo "$1" ;;
  esac
}
# The setup command of each (install, refresh, status, uninstall).
np_setup_cmd() {
  case "$1" in
    zivpn) echo zivpn-setup ;;
  esac
}

# np_load PROTO: its backend library, once.
np_load() {
  local f
  case "$1" in
    zivpn) f=zivpn ;;
    *) return 1 ;;
  esac
  # shellcheck disable=SC1090
  . "$(dirname "${BASH_SOURCE[0]}")/${f}.sh"
}
# np_call PROTO HOOK ARGS...: the backend's PREFIX_HOOK.
np_call() {
  local p="$1" h="$2" pre; shift 2
  pre=$(np_prefix "$p") || return 1
  np_load "$p" || return 1
  "${pre}_${h}" "$@"
}
np_installed() { np_call "$1" installed; }

# np_sync PROTO: the server made to match the database. Bulk callers set
# NP_DEFER_SYNC=1 and sync once at the end. Not installed: nothing to do.
np_sync() {
  [[ -n "${NP_DEFER_SYNC:-}" ]] && return 0
  np_installed "$1" || return 0
  acc_locked np_call "$1" sync
}

_np_where() { echo "protocol='$(sql_escape "$1")' AND username='$(sql_escape "$2")'"; }
# One account's row as "status<US>note<US>expired_at"; empty if none.
_np_row() {
  db_query "SELECT status, note, expired_at FROM accounts WHERE $(_np_where "$1" "$2")
              AND status!='deleted';" $'\x1f'
}

np_user_taken() {
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$1")'
                  AND lower(username)=lower('$(sql_escape "$2")') AND status!='deleted';")
  [[ "$c" != "0" ]]
}
# ZiVPN logs in with the password alone: two accounts cannot share one.
# A third argument leaves that ZiVPN account's own row out (an expired one
# coming back).
np_secret_taken() {
  local c self=""
  [[ "$1" == zivpn ]] || return 1
  [[ -n "${3:-}" ]] && self=" AND username!='$(sql_escape "$3")'"
  c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='zivpn'
                  AND secret='$(sql_escape "$2")' AND status!='deleted'${self};")
  [[ "$c" != "0" ]] && return 0
  # Include ZIVPN to SSH: the SSH usernames are ZiVPN passwords too.
  if declare -F zv_include_ssh >/dev/null && zv_include_ssh; then
    c=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh'
                    AND lower(username)=lower('$(sql_escape "$2")') AND status!='deleted';")
    [[ "$c" != "0" ]] && return 0
  fi
  return 1
}
np_valid_secret() { np_call "$1" valid_secret "$2"; }
# The name rule: the panel's (3-32 of A-Z a-z 0-9 _), or a backend's own
# (PREFIX_valid_user).
np_valid_user() {
  local pre; pre=$(np_prefix "$1") || return 1
  np_load "$1" || return 1
  if declare -F "${pre}_valid_user" >/dev/null; then "${pre}_valid_user" "$2"; else valid_username "$2"; fi
}
np_new_secret() { np_call "$1" new_secret; }

# np_create_at PROTO USER SECRET LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL] [QUOTA_GB]
np_create_at() { acc_locked _np_create_at "$@"; }
_np_create_at() {
  local proto="$1" user="$2" secret="$3" limit_ip="$4" exp_epoch="$5" detail="${6:-}" quota="${7:-0}"
  # shellcheck disable=SC2034  # read by db_insert_account
  [[ "$detail" == "trial "* ]] && local ACC_KIND=TRIAL
  np_proto_ok "$proto" || { err "unknown protocol" >&2; return 1; }
  np_valid_user "$proto" "$user" || { err "invalid username" >&2; return 1; }
  np_installed "$proto" || { err "$(np_label "$proto") is not installed" >&2; return 1; }
  np_valid_secret "$proto" "$secret" || { err "password must be $(np_call "$proto" secret_rule)" >&2; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  [[ "$exp_epoch" =~ ^[0-9]{1,12}$ ]] || { err "invalid expiry" >&2; return 1; }
  [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  if np_user_taken "$proto" "$user"; then err "username '$user' already exists" >&2; return 9; fi
  if np_secret_taken "$proto" "$secret"; then err "that password is already used by another account" >&2; return 8; fi
  local w keep
  w=$(_np_where "$proto" "$user")
  # A deleted account of the same name makes room, but is put back when the
  # new one cannot be made (Recovery would have lost it).
  keep=$(db_query "SELECT 'INSERT INTO accounts(id,protocol,username,secret,quota_bytes,used_bytes,limit_ip,expired_at,status,created_at,updated_at,note,created_by,kind) VALUES('
                    || quote(id) || ',' || quote(protocol) || ',' || quote(username) || ',' || quote(secret) || ','
                    || quote(quota_bytes) || ',' || quote(used_bytes) || ',' || quote(limit_ip) || ',' || quote(expired_at) || ','
                    || quote(status) || ',' || quote(created_at) || ',' || quote(updated_at) || ',' || quote(note) || ','
                    || quote(created_by) || ',' || quote(kind) || ');'
                   FROM accounts WHERE ${w} AND status='deleted';")
  [[ -n "$keep" ]] && np_call "$proto" on_purge "$user"
  db_purge_deleted "$proto" "$user"
  if ! db_insert_account "$proto" "$user" "$secret" "$(( 10#$quota * NP_GB ))" "$(( 10#$limit_ip ))" "$exp_epoch"; then
    [[ -n "$keep" ]] && db_exec "$keep"
    err "database insert failed; account not created" >&2; return 1
  fi
  if ! np_call "$proto" on_insert "$user" || ! np_sync "$proto"; then
    np_call "$proto" on_purge "$user"
    db_exec "DELETE FROM accounts WHERE ${w} AND status='active';
             ${keep}"
    np_sync "$proto" >/dev/null 2>&1
    err "$(np_label "$proto") did not take the new account; account not created" >&2; return 1
  fi
  db_audit "create" "$proto" "$user" "$detail"
  return 0
}

# np_delete PROTO USER: to RECOVERY (np_purge removes it for good).
np_delete() { acc_locked _np_delete "$@"; }
_np_delete() {
  local proto="$1" user="$2" prev
  np_proto_ok "$proto" || return 1
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  prev=$(db_get_field "$proto" "$user" "status")
  db_set_status "$proto" "$user" "deleted" || { err "database update failed; account not deleted" >&2; return 1; }
  if ! np_sync "$proto"; then
    db_set_status "$proto" "$user" "${prev:-active}"
    err "$(np_label "$proto") did not take the change; account not deleted" >&2; return 1
  fi
  db_audit "delete" "$proto" "$user" ""
}

# np_purge PROTO [USER]: expired and deleted accounts (or only USER) removed
# for good. Prints the number.
np_purge() { acc_locked _np_purge "$@"; }
_np_purge() {
  local proto="$1" only="${2:-}" one="" u n
  np_proto_ok "$proto" || return 1
  if [[ -n "$only" ]]; then
    valid_username "$only" || { err "invalid username" >&2; return 1; }
    one=" AND username='$(sql_escape "$only")'"
  fi
  while IFS= read -r u; do
    [[ -n "$u" ]] && np_call "$proto" on_purge "$u"
  done < <(db_query "SELECT username FROM accounts WHERE protocol='$(sql_escape "$proto")'
                       AND status IN ('expired','deleted')${one};")
  n=$(db_query "DELETE FROM accounts WHERE protocol='$(sql_escape "$proto")'
                  AND status IN ('expired','deleted')${one};
                SELECT changes();") || return 1
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  db_audit "purge" "$proto" "${only:-*}" "recovery: ${n}"
  echo "$n"
}

# np_renew PROTO USER DAYS [QUOTA_GB]: prints the new expiry. A new period:
# traffic at 0, an expired, IP-locked or quota-locked account active again;
# one the operator locked stays locked (as xr_renew).
np_renew() { acc_locked _np_renew "$@"; }
_np_renew() {
  local proto="$1" user="$2" days="$3" quota="${4:-}" cur now base new qsql=""
  np_proto_ok "$proto" || return 1
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
    qsql=", quota_bytes=$(( 10#$quota * NP_GB ))"
  fi
  cur=$(db_get_field "$proto" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  # An expired ZiVPN account back to active: its password must be its own
  # alone (ZiVPN tells customers apart by it).
  if [[ "$(db_get_field "$proto" "$user" "status")" == expired ]] \
     && np_secret_taken "$proto" "$(db_get_field "$proto" "$user" "secret")" "$user"; then
    err "its password is used by another account" >&2; return 8
  fi
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  db_exec "UPDATE accounts SET used_bytes=0${qsql}, expired_at=${new},
             note=CASE WHEN note='locked' THEN note ELSE '' END,
             status=CASE WHEN note='locked' THEN 'suspended' ELSE 'active' END,
             updated_at=strftime('%s','now')
           WHERE $(_np_where "$proto" "$user") AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  np_sync "$proto" >&2 || err "the new expiry is saved, but $(np_label "$proto") did not take it; run: $(np_setup_cmd "$proto") refresh" >&2
  db_audit "renew" "$proto" "$user" "+$((10#$days))d${quota:+ quota=${quota}GB}"
  echo "$new"
}

# np_set_expiry PROTO USER EPOCH (in the future; the API's negative days).
np_set_expiry() { acc_locked _np_set_expiry "$@"; }
_np_set_expiry() {
  local proto="$1" user="$2" new="$3"
  np_proto_ok "$proto" || return 1
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  db_exec "UPDATE accounts SET expired_at=$(( 10#$new )), updated_at=strftime('%s','now')
           WHERE $(_np_where "$proto" "$user") AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "expiry" "$proto" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# np_lock PROTO USER: stops working until np_unlock; its sessions end.
np_lock() { acc_locked _np_lock "$@"; }
_np_lock() {
  local proto="$1" user="$2" row st
  np_proto_ok "$proto" || return 1
  row=$(_np_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ _ <<<"$row"
  [[ "$st" == expired ]] && { err "account has expired" >&2; return 1; }
  db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE $(_np_where "$proto" "$user") AND status IN ('active','suspended');" || return 1
  # Saved: the minute job (xp-proto) syncs again, so the lock holds within a minute.
  np_sync "$proto" >&2 || warn "locked; $(np_label "$proto") takes it at the next sync (within a minute)" >&2
  db_audit "lock" "$proto" "$user" ""
}

# np_unlock PROTO USER: lifts any lock (a quota lock comes back at the next
# check unless the usage is reset).
np_unlock() { acc_locked _np_unlock "$@"; }
_np_unlock() {
  local proto="$1" user="$2" row st exp
  np_proto_ok "$proto" || return 1
  row=$(_np_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st _ exp <<<"$row"
  if [[ "$st" == expired || ! "$exp" =~ ^[0-9]{1,12}$ ]] || (( 10#$exp <= $(date +%s) )); then
    err "account has expired; renew it instead" >&2; return 1
  fi
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE $(_np_where "$proto" "$user") AND status='suspended';" || return 1
  np_sync "$proto" >&2 || warn "unlocked; $(np_label "$proto") takes it at the next sync (within a minute)" >&2
  db_audit "unlock" "$proto" "$user" ""
}

# np_ban PROTO USER UNTIL: a timed lock (note iplimit-until:<epoch>), as
# xr_ban: an account already banned gets the new time; one locked otherwise
# or expired is left alone (return 3).
np_ban() { acc_locked _np_ban "$@"; }
_np_ban() {
  local proto="$1" user="$2" until="$3" row st note w
  np_proto_ok "$proto" || return 1
  [[ "$until" =~ ^[0-9]{1,12}$ ]] || { err "invalid ban time" >&2; return 1; }
  w=$(_np_where "$proto" "$user")
  row=$(_np_row "$proto" "$user"); [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st note _ <<<"$row"
  if [[ "$st" == suspended && "$note" == iplimit-until:* ]]; then
    db_exec "UPDATE accounts SET note='iplimit-until:$(( 10#$until ))', updated_at=strftime('%s','now')
             WHERE ${w} AND status='suspended' AND note LIKE 'iplimit-until:%';" || return 1
  else
    [[ "$st" == active ]] || { err "account is locked or expired" >&2; return 3; }
    db_exec "UPDATE accounts SET status='suspended', note='iplimit-until:$(( 10#$until ))',
               updated_at=strftime('%s','now') WHERE ${w} AND status='active';" || return 1
    if ! np_sync "$proto"; then
      db_exec "UPDATE accounts SET status='active', note='' WHERE ${w} AND note LIKE 'iplimit-until:%';"
      err "$(np_label "$proto") did not take the change; not banned" >&2; return 1
    fi
  fi
  db_audit "ban" "$proto" "$user" "until=$(date -d "@$until" '+%Y-%m-%d %H:%M')"
}

# np_recover PROTO USER EPOCH: an expired or deleted account active again
# until EPOCH, traffic at 0, any lock lifted (a deleted one only if its
# name, and for ZiVPN its password, are still free).
np_recover() { acc_locked _np_recover "$@"; }
_np_recover() {
  local proto="$1" user="$2" new="$3" w st sec
  np_proto_ok "$proto" || return 1
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  w=$(_np_where "$proto" "$user")
  st=$(db_query "SELECT status FROM accounts WHERE ${w};")
  case "$st" in
    expired)
      np_secret_taken "$proto" "$(db_query "SELECT secret FROM accounts WHERE ${w};")" "$user" \
        && { err "its password is used by another account" >&2; return 8; } ;;
    deleted)
      np_user_taken "$proto" "$user" && { err "username ${user} is used by another account" >&2; return 9; }
      sec=$(db_query "SELECT secret FROM accounts WHERE ${w};")
      np_secret_taken "$proto" "$sec" && { err "its password is used by another account" >&2; return 8; } ;;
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
  if ! np_call "$proto" on_insert "$user" || ! np_sync "$proto"; then
    db_exec "UPDATE accounts SET status='${st}', expired_at=${o_exp}, used_bytes=${o_used}, note=${o_note} WHERE ${w};"
    np_sync "$proto" >/dev/null 2>&1
    err "$(np_label "$proto") did not take the account; not recovered" >&2; return 1
  fi
  db_audit "recover" "$proto" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# np_set_secret PROTO USER SECRET: a new password.
np_set_secret() { acc_locked _np_set_secret "$@"; }
_np_set_secret() {
  local proto="$1" user="$2" secret="$3" old w
  np_proto_ok "$proto" || return 1
  w=$(_np_where "$proto" "$user")
  old=$(db_get_field "$proto" "$user" "secret")
  [[ -n "$old" ]] && db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
  # The current password sent again is no change (it may predate the rule).
  [[ "$old" == "$secret" ]] && return 0
  np_valid_secret "$proto" "$secret" || { err "password must be $(np_call "$proto" secret_rule)" >&2; return 8; }
  np_secret_taken "$proto" "$secret" && { err "that password is already used by another account" >&2; return 8; }
  db_exec "UPDATE accounts SET secret='$(sql_escape "$secret")', updated_at=strftime('%s','now')
           WHERE ${w} AND status!='deleted';" || return 1
  if ! np_sync "$proto"; then
    db_exec "UPDATE accounts SET secret='$(sql_escape "$old")' WHERE ${w} AND status!='deleted';"
    np_sync "$proto" >/dev/null 2>&1
    err "$(np_label "$proto") did not take the new password; nothing changed" >&2; return 1
  fi
  # Sessions opened with the old password end (where the backend can).
  local pre; pre=$(np_prefix "$proto")
  declare -F "${pre}_kick" >/dev/null && "${pre}_kick" "$user" >/dev/null 2>&1
  db_audit "modify" "$proto" "$user" "password"
}

# np_set_limitip PROTO USER|"*" N
np_set_limitip() { acc_locked _np_set_limitip "$@"; }
_np_set_limitip() {
  local proto="$1" user="$2" n="$3" where
  np_proto_ok "$proto" || return 1
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_audit "limitip" "$proto" "$user" "ip=$(( 10#$n ))"
}

# np_set_quota PROTO USER|"*" GB RESET(yes|no): 0 GB = unlimited.
np_set_quota() { acc_locked _np_set_quota "$@"; }
_np_set_quota() {
  local proto="$1" user="$2" gb="$3" reset="${4:-no}" where n
  np_proto_ok "$proto" || return 1
  [[ "$gb" =~ ^[0-9]{1,6}$ ]] || { err "invalid quota (GB)" >&2; return 1; }
  [[ "$reset" == yes || "$reset" == no ]] || { err "reset_bw must be yes or no" >&2; return 1; }
  where="protocol='$(sql_escape "$proto")' AND status!='deleted'"
  if [[ "$user" != "*" ]]; then
    db_account_exists "$proto" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  n=$(db_query "BEGIN IMMEDIATE;
                UPDATE accounts SET quota_bytes=$(( 10#$gb * NP_GB ))$([[ "$reset" == yes ]] && echo ", used_bytes=0"),
                  updated_at=strftime('%s','now') WHERE ${where};
                UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
                WHERE ${where} AND status='suspended' AND note='quota'
                  AND (quota_bytes=0 OR used_bytes < quota_bytes) AND expired_at > strftime('%s','now');
                SELECT changes();
                COMMIT;") || { err "database update failed" >&2; return 1; }
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
    np_sync "$proto" >&2 || warn "quota saved; $(np_label "$proto") takes it at the next sync (within a minute)" >&2
  fi
  db_audit "quota" "$proto" "$user" "${gb}GB reset=${reset}"
}

# np_online PROTO: {"user": [{connected_since, pid_ip, protocol}]} as JSON.
np_online() {
  np_installed "$1" || { echo '{}'; return 0; }
  np_call "$1" online 2>/dev/null | jq -Rnc --arg p "$1" '
    [inputs | split("\t") | select(length >= 3 and (.[1] | test("^[0-9]+$")))
     | {u: .[0], s: {connected_since: (.[1] | tonumber | strflocaltime("%d-%m-%Y %H:%M:%S")),
                     pid_ip: .[2], protocol: $p}}]
    | group_by(.u) | map({(.[0].u): map(.s)}) | add // {}'
}

# np_port_free udp|tcp PORT: nothing else listens there. Prints why not.
np_port_free() {
  local t="$1" p="$2" owner r
  # ZiVPN's range (when ZiVPN is installed) is redirected to ZiVPN.
  if [[ "$t" == udp && -f /etc/systemd/system/zivpn.service ]]; then
    r=$(sed -n 's/^RANGE=//p' "${AS_ETC}/zivpn.conf" 2>/dev/null | tail -1)
    [[ -z "$r" ]] && r="6000-19999"
    if [[ "$r" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] && (( p >= BASH_REMATCH[1] && p <= BASH_REMATCH[2] )); then
      echo "udp/${p} is inside ZiVPN's range ${r}"; return 1
    fi
  fi
  owner=$(ss -"${t:0:1}"lnpH "sport = :${p}" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2)
  [[ -z "$owner" ]] || { echo "${t}/${p} is used by ${owner}"; return 1; }
}

# np_write_unit FILE TEXT: written (and systemd reloaded) only when it
# changed. Returns 0 when it changed.
np_write_unit() {
  local f="$1" text="$2"
  cmp -s <(printf '%s\n' "$text") "$f" 2>/dev/null && return 1
  mkdir -p "${f%/*}"
  printf '%s\n' "$text" >"${f}.tmp" && mv -f "${f}.tmp" "$f"
  systemctl daemon-reload
  return 0
}

# np_uninstall_rows PROTO: every account of PROTO deleted for good (the
# uninstall's --purge).
np_uninstall_rows() {
  np_call "$1" on_purge_all 2>/dev/null
  db_exec "DELETE FROM accounts WHERE protocol='$(sql_escape "$1")';"
  db_audit "uninstall" "$1" "*" "purge"
}

# ---- ZiVPN: the login list of vpnauto-udpauth ----
NP_UA_DIR="/var/lib/vpnauto-udpauth"

# np_ua_write PROTO OWNER-GROUP: PROTO.users made from the active accounts
# (AUTH<TAB>USERNAME). Returns 0 when it changed.
np_ua_write() {
  local p="$1" grp="$2" f rows
  f="${NP_UA_DIR}/${p}.users"
  rows=$(db_query "SELECT secret, username FROM accounts
                   WHERE protocol='${p}' AND status='active' ORDER BY id;" $'\t') || return 2
  install -d -m 0755 "$NP_UA_DIR" || return 2
  cmp -s <(printf '%s' "${rows:+${rows}$'\n'}") "$f" 2>/dev/null && return 1
  ( umask 027; printf '%s' "${rows:+${rows}$'\n'}" >"${f}.tmp" ) || return 2
  chgrp "$grp" "${f}.tmp" 2>/dev/null; chmod 0640 "${f}.tmp"
  mv -f "${f}.tmp" "$f" || return 2
  return 0
}

# np_ua_seen PROTO MINUTES: "USER<TAB>EPOCH<TAB>IP" logins of the last
# MINUTES, the newest per user and address. Older lines are dropped from
# the file.
np_ua_seen() {
  local f="${NP_UA_DIR}/${1}.seen" since
  [[ -s "$f" ]] || return 0
  since=$(( $(date +%s) - ${2:-10} * 60 ))
  awk -F'\t' -v s="$since" 'NF == 3 && $2 >= s {k = $1 "\t" $3; if ($2 > t[k]) t[k] = $2}
       END {for (k in t) {split(k, a, "\t"); print a[1] "\t" t[k] "\t" a[2]}}' "$f"
  # Kept small: only the last day.
  if (( $(stat -c %s "$f" 2>/dev/null || echo 0) > 1048576 )); then
    awk -F'\t' -v s="$(( $(date +%s) - 86400 ))" '$2 >= s' "$f" >"${f}.tmp" \
      && cat "${f}.tmp" >"$f"; rm -f "${f}.tmp"
  fi
}

# ---- setup helpers ----
# np_arch: amd64 or arm64 (anything else: fails).
np_arch() {
  case "$(uname -m)" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; *) return 1 ;; esac
}

# np_fetch_bin URL SHA256 DEST: downloaded, checked and installed (0755)
# unless DEST already has that checksum. Returns 0 when DEST changed, 1
# when it was already right, 2 on failure (nothing installed).
np_fetch_bin() {
  local url="$1" sum="$2" dest="$3" tmp got
  [[ -x "$dest" && "$(sha256sum "$dest" 2>/dev/null | cut -d' ' -f1)" == "$sum" ]] && return 1
  tmp=$(mktemp -d) || return 2
  if ! curl -fsSL --max-time 300 -o "${tmp}/bin" "$url"; then
    rm -rf "$tmp"; err "Download failed: ${url}"; return 2
  fi
  got=$(sha256sum "${tmp}/bin" | cut -d' ' -f1)
  if [[ "$got" != "$sum" ]]; then
    rm -rf "$tmp"; err "Checksum mismatch for ${url##*/} (got ${got}); nothing installed."; return 2
  fi
  install -m 0755 "${tmp}/bin" "${dest}.new" && mv -f "${dest}.new" "$dest"
  rm -rf "$tmp"
  return 0
}

# np_sys_user NAME: an unprivileged system user (and group) of that name.
# A customer's user of that name (made before the add-on was installed) is
# never adopted: the service would run as the customer, and expiring or
# locking the customer would kill and delete the service's user.
np_sys_user() {
  if getent passwd "$1" >/dev/null; then
    acc_is_customer_user "$1" && { err "'$1' is a customer's account: rename or delete it first." >&2; return 1; }
    return 0
  fi
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --user-group "$1"
}

# np_copy_cert DIR GROUP: the panel's certificate as DIR/cert.pem and
# DIR/key.pem (root:GROUP 0640); a self-signed one, once, when the panel
# has none that matches its key. Returns 0 when a file changed.
np_copy_cert() {
  local dir="$1" grp="$2" crt="${AS_ETC}/cert/cert.crt" key="${AS_ETC}/cert/cert.key" t1 t2 changed=1 f
  t1=$(mktemp "${dir}/.c.XXXXXX") && t2=$(mktemp "${dir}/.k.XXXXXX") || return 2
  if [[ -s "$crt" && -s "$key" ]] && \
     [[ "$(openssl x509 -noout -pubkey -in "$crt" 2>/dev/null | openssl sha256)" == \
        "$(openssl pkey -pubout -in "$key" 2>/dev/null | openssl sha256)" ]]; then
    cat "$crt" >"$t1"; cat "$key" >"$t2"
  elif [[ -s "${dir}/cert.pem" && -s "${dir}/key.pem" ]]; then
    rm -f "$t1" "$t2"; return 1
  else
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$(get_domain)" \
      -keyout "$t2" -out "$t1" >/dev/null 2>&1 || { rm -f "$t1" "$t2"; return 2; }
  fi
  for f in "${t1}:cert.pem" "${t2}:key.pem"; do
    if cmp -s "${f%%:*}" "${dir}/${f#*:}"; then rm -f "${f%%:*}"; continue; fi
    chgrp "$grp" "${f%%:*}"; chmod 0640 "${f%%:*}"
    mv -f "${f%%:*}" "${dir}/${f#*:}"; changed=0
  done
  return $changed
}

# np_ua_prepare PROTO USER: the login list's directory and PROTO's files
# (the server writes PROTO.seen as USER).
np_ua_prepare() {
  install -d -m 0755 "$NP_UA_DIR" || return 1
  [[ -f "${NP_UA_DIR}/${1}.users" ]] || install -m 0640 -g "$2" /dev/null "${NP_UA_DIR}/${1}.users"
  [[ -f "${NP_UA_DIR}/${1}.seen" ]] || install -m 0600 -o "$2" -g "$2" /dev/null "${NP_UA_DIR}/${1}.seen"
  chown "$2:$2" "${NP_UA_DIR}/${1}.seen"; chgrp "$2" "${NP_UA_DIR}/${1}.users"
}

# Private and local networks a tunnel may not reach, and every address of
# this server, IPv4 and IPv6 (the panel's services listen there too: a
# connection to one arrives on lo, which the guard firewall accepts).
# Addresses inside the ranges above (OpenVPN's tun, a provider's private
# network) are left out: they add nothing, and they come and go with those
# interfaces, so the list (ZiVPN's IPAddressDeny) changed between two runs and the update
# restarted those services, dropping their users. Sorted, so only a real
# change of public address changes it.
np_blocked_nets() {
  local a
  echo -n "0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3"
  echo -n " ::/128 ::1/128 fc00::/7 fe80::/10 ff00::/8"
  for a in $( { get_ip; ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'; } | LC_ALL=C sort -u); do
    if [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
      [[ "$a" =~ ^(0|10|127)\. || "$a" =~ ^169\.254\. || "$a" =~ ^192\.168\. \
         || "$a" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. || "$a" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] && continue
    elif [[ "$a" =~ ^[0-9A-Fa-f:]+$ ]]; then
      [[ "${a,,}" =~ ^(f[cd]|fe[89ab]) ]] && continue
    else
      continue
    fi
    echo -n " ${a}"
  done
  echo
}

np_udp_sysctl() {
  # rmem_max alone does not help a server that never asks for more: a socket
  # starts with rmem_default, 208 KB, and only grows when the program calls
  # setsockopt(SO_RCVBUF). SlowDNS's server does not, so on 2026-12-11 it
  # overflowed at about 6,000 queries a second and the kernel threw away
  # 893,969 packets (UDP RcvbufErrors) - the tunnels that were up broke with
  # it. Raising the default gives every UDP server here the room without
  # patching any of them; it is allocated on demand, not reserved.
  cat >/etc/sysctl.d/90-vpnauto-udp.conf <<'EOF'
# vpnauto (proto): room for the UDP servers (SlowDNS, UDPGW) under load.
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
  sysctl -q -p /etc/sysctl.d/90-vpnauto-udp.conf >/dev/null 2>&1
  return 0
}

# ---- what a customer is given ----
np_exp_disp() {
  [[ "$1" =~ ^[0-9]+$ ]] || { echo "-"; return; }
  if [[ "${2:-}" == trial ]]; then date -d "@${1}" '+%Y-%m-%d %H:%M'; else date -d "@${1}" +%Y-%m-%d; fi
}

# np_print_cli PROTO USER [trial]: the account's screen.
np_print_cli() {
  local p="$1" user="$2" kind="${3:-}" row secret q lim exp k v nc
  row=$(db_query "SELECT secret, quota_bytes, limit_ip, expired_at FROM accounts
                  WHERE $(_np_where "$p" "$user") AND status!='deleted';" $'\x1f')
  [[ -n "$row" ]] || { err "account not found"; return 1; }
  IFS=$'\x1f' read -r secret q lim exp <<<"$row"
  nc=$(pt_esc "$NC")
  acc_cbrand
  acc_ctitle "$(np_label "$p" | tr '[:lower:]' '[:upper:]')" "$nc"
  acc_cline
  echo ""
  pt_kv "Remarks" "$user"
  pt_kv "CITY" "$(server_city)"
  pt_kv "ISP" "$(server_isp)"
  pt_kv "Domain" "$(get_domain)"
  while IFS='|' read -r k v; do
    [[ -n "$k" ]] && pt_kv "$k" "$v"
  done < <(np_call "$p" details "$user" 2>/dev/null)
  pt_kv "Password" "$secret"
  pt_kv "Limit IP" "$([[ "$lim" == 0 ]] && echo "No Limit" || echo "$lim")"
  pt_kv "Quota" "$(acc_quota_disp "$q")"
  pt_kv "Expired" "$(np_exp_disp "$exp" "$kind")"
  acc_cline
}

# np_tg_text PROTO USER TITLE: the same for Telegram (HTML).
np_tg_text() {
  local p="$1" user="$2" title="$3" row secret exp k v
  row=$(db_query "SELECT secret, expired_at FROM accounts WHERE $(_np_where "$p" "$user") AND status!='deleted';" $'\x1f')
  [[ -n "$row" ]] || return 1
  IFS=$'\x1f' read -r secret exp <<<"$row"
  echo "<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>"
  echo "<b>      ⊹ $(html_escape "$title") ⊹</b>"
  echo "<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>"
  echo "<b>Username :</b> <code>$(html_escape "$user")</code>"
  echo "<b>Password :</b> <code>$(html_escape "$secret")</code>"
  echo "<b>Domain   :</b> <code>$(html_escape "$(get_domain)")</code>"
  while IFS='|' read -r k v; do
    [[ -n "$k" ]] && echo "<b>$(html_escape "$k") :</b> <code>$(html_escape "$v")</code>"
  done < <(np_call "$p" details "$user" 2>/dev/null)
  echo "<b>Expired  :</b> <code>$(np_exp_disp "$exp" trial)</code>"
  echo "<b>━━━━━━━━━━━━━━━━━━━━━━━━━━━</b>"
}
