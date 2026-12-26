#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: High-level account service for SSH
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
[[ -n "${__AS_ACCOUNT_LOADED:-}" ]] && return 0
__AS_ACCOUNT_LOADED=1

LIBD="$(dirname "${BASH_SOURCE[0]}")"
. "$LIBD/common.sh"
. "$LIBD/db.sh"

# ---- ACCOUNT LOCK ----
# One lock for every change to accounts: create, trial, renew, delete,
# recover, restore and the per-minute expiry (xp-ssh). Without it a renewal
# could land between xp-ssh claiming a row and removing the Unix user,
# leaving a "renewed" customer with no login.
# Nested calls in one process only count depth, so a function that holds the
# lock can call another that takes it. Callers release it before waiting on
# the operator or starting another menu, which would inherit the fd.
ACC_LOCK_FILE="${ACC_LOCK_FILE:-/run/vpnauto-accounts.lock}"

# Written by limit-ip-ssh every minute (root only, gone at a reboot like the
# sessions themselves):
#   ACC_SESS_LOGINS  "PID START PID|A|P USER": the login of each live
#                    Dropbear/OpenSSH session, kept after the logs lose it
#                    (the journal keeps days at most on a busy server,
#                    auth.log hours; a tunnel can stay up longer). START is
#                    the process's start time: a PID used again by a later
#                    session never inherits the old login.
#   ACC_SESS_LIST    "USER ADDRESS PEERPORT PIDS" of every customer session
#                    (Check Users Login).
ACC_RUN_DIR=/run/vpnauto
ACC_SESS_LOGINS="${ACC_RUN_DIR}/ssh-logins"
# shellcheck disable=SC2034  # read by limit-ip-ssh and cek-ssh
ACC_SESS_LIST="${ACC_RUN_DIR}/ssh-sessions"
# acc_proc_start PID: its start time (clock ticks since boot, /proc/PID/stat
# field 22); fails when the process is gone.
acc_proc_start() {
  local s f
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  read -r -a f <<<"${s##*) }"
  [[ "${f[19]:-}" =~ ^[0-9]+$ ]] && echo "${f[19]}"
}
__ACC_LOCK_DEPTH=0
acc_lock() {
  if (( __ACC_LOCK_DEPTH > 0 )); then __ACC_LOCK_DEPTH=$(( __ACC_LOCK_DEPTH + 1 )); return 0; fi
  exec {__ACC_LOCK_FD}>>"$ACC_LOCK_FILE" || { err "cannot open ${ACC_LOCK_FILE}" >&2; return 1; }
  if ! flock -w 15 "$__ACC_LOCK_FD"; then
    exec {__ACC_LOCK_FD}>&-
    err "another account change is still running; try again in a moment" >&2
    return 1
  fi
  __ACC_LOCK_DEPTH=1
}
acc_unlock() {
  (( __ACC_LOCK_DEPTH > 0 )) || return 0
  __ACC_LOCK_DEPTH=$(( __ACC_LOCK_DEPTH - 1 ))
  if (( __ACC_LOCK_DEPTH == 0 )); then
    flock -u "$__ACC_LOCK_FD" 2>/dev/null
    exec {__ACC_LOCK_FD}>&-
  fi
  return 0
}
# Run a function under the lock and return its status.
acc_locked() { acc_lock || return 1; "$@"; local rc=$?; acc_unlock; return $rc; }

# acc_hold_signals CMD...: INT, HUP and TERM are ignored until CMD returns.
# A Ctrl-C or a dropped SSH session between useradd and the INSERT left a
# Unix user the database did not know about, and it never expired. Ignored,
# not caught and replayed: a caught signal is reset in every subshell and
# program CMD starts, so "$(sql_escape ...)" or the printf feeding sqlite3
# still died, and the INSERT ran with an empty name or not at all while CMD
# reported success. An ignored one is inherited by them. A Ctrl-C in that
# second is lost; a dropped session ends the menu at its next read.
acc_hold_signals() {
  local _saved rc
  _saved=$(trap -p INT HUP TERM)
  trap '' INT HUP TERM
  "$@"; rc=$?
  trap - INT HUP TERM
  [[ -n "$_saved" ]] && eval "$_saved"
  return "$rc"
}

# acc_ovpn_kick USER: end the user's OpenVPN clients (TCP, UDP, and OHP 9088
# behind TCP) through each server's management socket (ovpn-net adds it,
# root only). OpenVPN logs customers in with PAM once and asked again only
# at the hourly renegotiation: a locked, deleted, expired or IP-limited
# account stayed connected for up to an hour. The common name is the
# username (username-as-common-name). No socket (an older config not
# restarted yet): nothing to do.
acc_ovpn_kick() {
  local s
  valid_username "$1" || return 1
  command -v python3 >/dev/null 2>&1 || return 0
  for s in /run/openvpn-server/*.sock; do
    [[ -S "$s" ]] || continue
    timeout 8 python3 -I -c '
import socket, sys
c = socket.socket(socket.AF_UNIX)
c.settimeout(5)
c.connect(sys.argv[1])
f = c.makefile("rb")
f.readline()
c.sendall(b"kill " + sys.argv[2].encode() + b"\n")
for line in f:
    if line.startswith((b"SUCCESS", b"ERROR")):
        break
c.sendall(b"quit\n")
' "$s" "$1" >/dev/null 2>&1
  done
  return 0
}

# ---- UDP CUSTOM ----
# udp-custom (udp-custom-setup) logs customers in with their SSH account
# itself, so nothing has to be synced when an account changes. It cannot
# end one user's session, though: acc_ssh_kick notes the account in
# UDPC_REAUTH ("<epoch> <user>"), and once a day "udp-custom-setup reauth"
# restarts udp-custom when that list holds an account ended since its last
# start (every app reconnects, and that account no longer gets in).
UDPC_REAUTH=/run/vpnauto/udp-reauth
udpc_installed() { [[ -x /usr/sbin/vpnauto/udp/udp-server && -f /etc/systemd/system/udp-custom.service ]]; }
udpc_mark() {
  udpc_installed || return 0
  ( umask 077
    [[ -d "${UDPC_REAUTH%/*}" ]] || mkdir -m 0700 "${UDPC_REAUTH%/*}"
    printf '%s %s\n' "$(date +%s)" "$1" >>"$UDPC_REAUTH" ) 2>/dev/null
  return 0
}

# ---- SSH ACCOUNTS ----
# The expiry to give useradd/chage -E, as a day number (days since
# 1970-01-01 UTC; both take one). PAM treats an account as expired from 00:00
# UTC on that day, so the real date cut customers off early and made a
# 60m/2h trial dead on arrival over OpenSSH and OpenVPN. Use the UTC day after
# the expiry: a date in the server's time zone was still early west of UTC.
# xp-ssh removes the account at the exact time.
# Prints nothing and fails for anything but a plain epoch: values come from
# the database, and bash would run a command hidden in one ("a[$(cmd)]")
# during the arithmetic.
acc_shadow_date() {
  [[ "$1" =~ ^[0-9]{1,12}$ ]] || return 1
  echo $(( 10#$1 / 86400 + 1 ))
}

# Names a customer may not have: root and the service users this project
# creates (one made before its service was installed would be adopted as
# the service's user, then killed and deleted when the customer expires).
# slowdns: SlowDNS runs with DynamicUser= under the unit's name, and systemd
# uses a static user of that name instead when one exists (vpnauto-ohp too).
# zivpn, vpnauto-api: the add-on's and the API's users; hysteria, noobzvpns:
# those of add-ons taken out 2026-12-09 (a server may still have them).
AS_RESERVED_USERS="root xray badvpn haproxy dropbear nobody slowdns zivpn hysteria noobzvpns vpnauto-api vpnauto-ohp"
acc_reserved_name() { [[ " ${AS_RESERVED_USERS} " == *" ${1,,} "* ]]; }

# True for a local user that is a customer's: uid 1000-59999 and a nologin
# shell, as useradd makes them here. Everything that kills, locks, changes or
# deletes a Unix user checks this first, so a database row named after a
# system user (root, xray, haproxy) never reaches pkill -u, chpasswd or
# userdel.
acc_is_customer_user() {
  local ent uid shell
  ent=$(getent passwd "$1") || return 1
  uid=$(cut -d: -f3 <<<"$ent"); shell=$(cut -d: -f7 <<<"$ent")
  [[ "$uid" =~ ^[0-9]{1,9}$ ]] && (( uid >= 1000 && uid < 60000 )) || return 1
  [[ "$shell" == */nologin || "$shell" == */false ]]
}

# Set a Unix password. A stored secret with a control character (a newline
# would add a second "user:password" line, e.g. for root) is refused, and so
# is any user that is not a customer's.
acc_set_password() {
  local user="$1" pass="$2"
  valid_username "$user" || return 1
  acc_is_customer_user "$user" || { err "'${user}' is not a customer account" >&2; return 1; }
  [[ -n "$pass" && "$pass" != *[[:cntrl:]]* ]] || { err "unusable password stored for '${user}'" >&2; return 1; }
  printf '%s:%s\n' "$user" "$pass" | chpasswd
}

# Disconnect one customer without restarting Dropbear for everyone.
# OpenSSH sessions run under the customer's uid, so pkill -u reaches them.
# Dropbear 2019.78 keeps tunnel-only sessions as root: find those by the PID
# that logged "Password auth succeeded for '<user>'". The journal is read
# (8 days) as well as auth.log, which fixlog trims to 2000 lines every day.
# A PID is killed only when its latest successful login is this user's, it
# is still a child of the running Dropbear listener, and the process started
# before that login was logged: a PID reused by another customer's session
# fails the last test.
acc_ssh_kick() {
  local user="$1" main
  valid_username "$user" || return 1
  # A system user (a row named root or xray) is never touched.
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || return 1
    pkill -KILL -u "$user" 2>/dev/null
  fi
  acc_ovpn_kick "$user"
  udpc_mark "$user"
  main=$(systemctl show -p MainPID --value dropbear 2>/dev/null)
  [[ "$main" =~ ^[1-9][0-9]*$ ]] || return 0
  local -A live last_ts last_user
  local ts pid u line now start et
  # Only the listener's children can be sessions: the logs are read for
  # those PIDs alone (a busy auth.log has thousands of logins, and each one
  # took a date process, under the account lock).
  while read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ ]] && live[$pid]=1
  done < <(ps -o pid= --ppid "$main" 2>/dev/null)
  (( ${#live[@]} > 0 )) || return 0
  # "<epoch> <pid> <user>" for every Dropbear password login.
  while read -r ts pid u; do
    [[ "$ts" =~ ^[0-9]+$ && "$pid" =~ ^[0-9]+$ && -n "$u" ]] || continue
    [[ -n "${live[$pid]:-}" ]] || continue
    if [[ -z "${last_ts[$pid]:-}" ]] || (( ts >= ${last_ts[$pid]} )); then
      last_ts[$pid]=$ts; last_user[$pid]=$u
    fi
  done < <(
    { journalctl -q -t dropbear --since "-8 days" -o short-unix --no-pager \
        --grep "^Password auth succeeded for '" 2>/dev/null \
        | sed -nE "s/^([0-9]+)[.0-9]* [^ ]+ dropbear\[([0-9]+)\]: Password auth succeeded for '([A-Za-z0-9_]+)' from .*/\1 \2 \3/p"
      re="^[^]]* dropbear\\[([0-9]+)\\]: Password auth succeeded for '([A-Za-z0-9_]+)' from "
      grep -hsF "Password auth succeeded for '" /var/log/auth.log /var/log/auth.log.1 \
        | while IFS= read -r line; do
            # Anchored on the first "IDENT[PID]:" of the line: Dropbear logs a
            # client's version string verbatim ("Incompatible remote version
            # '...'"), which could otherwise carry a forged login line.
            [[ "$line" =~ $re ]] || continue
            pid=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}
            [[ -n "${live[$pid]:-}" ]] || continue
            # RFC 3339 ("2026-12-06T05:59:39.49+07:00 host ...") or classic
            # syslog ("Dec  6 05:59:39 host ...") timestamps.
            if [[ "$line" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[^ ]+) ]]; then
              ts=$(date -d "${BASH_REMATCH[1]}" +%s 2>/dev/null)
            else
              ts=$(date -d "${line:0:15}" +%s 2>/dev/null)
            fi
            [[ -n "$ts" ]] && echo "$ts $pid $u"
          done
    } )
  now=$(date +%s)
  for pid in "${!last_user[@]}"; do
    [[ "${last_user[$pid]}" == "$user" ]] || continue
    [[ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" == "$main" ]] || continue
    et=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ "$et" =~ ^[0-9]+$ ]] || continue
    start=$(( now - et ))
    # 2 s of slack for clock rounding between ps and the log timestamp.
    (( start <= ${last_ts[$pid]} + 2 )) || continue
    kill -KILL "$pid" 2>/dev/null
  done
  # Sessions older than what the logs still hold: limit-ip-ssh's record of
  # their logins, each checked against the process's start time.
  local st k
  [[ -f "$ACC_SESS_LOGINS" ]] || return 0
  while read -r pid st k u; do
    [[ "$u" == "$user" && "$pid" =~ ^[0-9]+$ && -n "${live[$pid]:-}" && -z "${last_user[$pid]:-}" ]] || continue
    [[ "$k" == "${pid}|"* && "$(acc_proc_start "$pid")" == "$st" ]] || continue
    [[ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" == "$main" ]] || continue
    kill -KILL "$pid" 2>/dev/null
  done <"$ACC_SESS_LOGINS"
  return 0
}

# acc_ssh_create USER PASS LIMIT_IP DAYS
acc_ssh_create() {
  local days="$4"
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days"; return 1; }
  acc_ssh_create_at "$1" "$2" "$3" "$(( $(date +%s) + 10#$days * 86400 ))" "ip=${3} days=$((10#$days))"
}

# acc_ssh_create_at USER PASS LIMIT_IP EXPIRY_EPOCH [AUDIT_DETAIL]
# Used directly by trial accounts, which expire in minutes or hours.
acc_ssh_create_at() { acc_locked acc_hold_signals _acc_ssh_create_at "$@"; }
# Include ZIVPN to SSH (INCLUDE_SSH=on in zivpn.conf): an SSH username is a
# ZiVPN password too, so it may not be a ZiVPN account's password.
acc_zivpn_clash() {
  grep -qx 'INCLUDE_SSH=on' "${AS_ETC}/zivpn.conf" 2>/dev/null || return 1
  [[ "$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='zivpn' AND status!='deleted'
                    AND lower(secret)=lower('$(sql_escape "$1")');")" != "0" ]]
}

_acc_ssh_create_at() {
  local user="$1" pass="$2" limit_ip="$3" exp_epoch="$4" detail="${5:-}"
  local exp_system
  # A trial (menu and API trials say so in DETAIL) is kind TRIAL.
  # shellcheck disable=SC2034  # read by db_insert_account
  [[ "$detail" == "trial "* ]] && local ACC_KIND=TRIAL
  valid_username "$user" || { err "invalid username"; return 1; }
  [[ "$user" =~ ^[0-9]+$ ]] && { err "username must contain a letter or _ (digits only are refused by the system)"; return 1; }
  acc_reserved_name "$user" && { err "username '$user' is reserved for the system"; return 9; }
  valid_password "$pass" || { err "password must be ${PASSWORD_RULE}"; return 8; }
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit"; return 1; }
  limit_ip=$(( 10#$limit_ip ))
  exp_system=$(acc_shadow_date "$exp_epoch") || { err "invalid expiry"; return 1; }

  if db_account_exists "ssh" "$user" || id "$user" &>/dev/null; then
    err "username '$user' already exists"; return 9
  fi
  acc_zivpn_clash "$user" && { err "username '$user' is a ZiVPN password (Include ZIVPN to SSH is on)"; return 9; }
  local nologin
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  useradd -e "$exp_system" -M -N -s "$nologin" "$user" || { err "useradd failed"; return 1; }
  acc_set_password "$user" "$pass" || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed"; return 1; }
  # A row left behind by a deleted account with the same name makes the
  # INSERT fail on UNIQUE(protocol, username). Unchecked, that left a Unix
  # user the database did not know about, so it never expired. The deleted
  # row is put back as it was when the insert fails (as Xray's create does):
  # Recovery would have lost it.
  local keep
  keep=$(db_query "SELECT 'INSERT INTO accounts(id,protocol,username,secret,quota_bytes,used_bytes,limit_ip,expired_at,status,created_at,updated_at,note,created_by,kind) VALUES('
                    || quote(id) || ',' || quote(protocol) || ',' || quote(username) || ',' || quote(secret) || ','
                    || quote(quota_bytes) || ',' || quote(used_bytes) || ',' || quote(limit_ip) || ',' || quote(expired_at) || ','
                    || quote(status) || ',' || quote(created_at) || ',' || quote(updated_at) || ',' || quote(note) || ','
                    || quote(created_by) || ',' || quote(kind) || ');'
                   FROM accounts WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status='deleted';")
  db_purge_deleted "ssh" "$user"
  if ! db_insert_account "ssh" "$user" "$pass" 0 "$limit_ip" "$exp_epoch"; then
    userdel --force "$user" >/dev/null 2>&1
    [[ -n "$keep" ]] && db_exec "$keep"
    err "database insert failed; account not created"; return 1
  fi
  db_audit "create" "ssh" "$user" "$detail"
  return 0
}

acc_ssh_delete() { acc_locked _acc_ssh_delete "$@"; }
_acc_ssh_delete() {
  local user="$1" prev
  db_account_exists "ssh" "$user" || { err "account not found"; return 4; }
  prev=$(db_get_field "ssh" "$user" "status")
  # Mark it deleted first: if the database cannot be written, nothing else
  # is touched and the caller is told so.
  db_set_status "ssh" "$user" "deleted" || { err "database update failed; account not deleted"; return 1; }
  # A system user with this name (root, xray) is never deleted.
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    db_set_status "ssh" "$user" "${prev:-active}"
    err "'$user' is a system user, not a customer account; nothing deleted"; return 1
  fi
  # Password locked first: an app that reconnects at once must not log in
  # again between the kick and userdel (Dropbear never checks again).
  id "$user" &>/dev/null && usermod -L "$user" >/dev/null 2>&1
  # Kick only this customer; restarting Dropbear dropped every customer.
  acc_ssh_kick "$user"
  if id "$user" &>/dev/null && ! userdel --force "$user" >/dev/null 2>&1; then
    # Unlocked again only if it was open: a locked account stays locked.
    [[ "${prev:-active}" == "active" ]] && usermod -U "$user" >/dev/null 2>&1
    db_set_status "ssh" "$user" "${prev:-active}"
    err "userdel failed for '$user'; account not deleted"; return 1
  fi
  db_audit "delete" "ssh" "$user" ""
  return 0
}

# Prints the new expiry (epoch) on success. Errors go to stderr so a caller
# that captures the output never mistakes a message for a date.
acc_ssh_renew() { acc_locked _acc_ssh_renew "$@"; }
_acc_ssh_renew() {
  local user="$1" days="$2"
  local cur now base new exp_system
  [[ "$days" =~ ^[0-9]{1,5}$ ]] || { err "invalid number of days" >&2; return 1; }
  cur=$(db_get_field "ssh" "$user" "expired_at")
  [[ -z "$cur" ]] && { err "account not found" >&2; return 4; }
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] || { err "stored expiry for '$user' is not a date" >&2; return 1; }
  now=$(date +%s)
  base=$(( 10#$cur )); (( base < now )) && base=$now
  new=$(( base + 10#$days * 86400 ))
  exp_system=$(acc_shadow_date "$new")
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || { err "'$user' is a system user, not a customer account" >&2; return 1; }
    chage -E "$exp_system" "$user" 2>/dev/null || { err "chage failed for '$user'" >&2; return 1; }
    # An expired account whose userdel failed still has the "!" xp-ssh put
    # on its password, and a Limit IP (or restored quota) lock has one too:
    # lifted, unless the operator locked the account. The same rule as
    # db_set_expired below, which makes every other suspended row active:
    # a row it makes active must not keep a locked password.
    if [[ "$(db_get_field "ssh" "$user" "note")" != locked ]]; then
      usermod -U "$user" >/dev/null 2>&1
    fi
  else
    # xp-ssh removed the Unix user when the account expired. Put it back
    # with the stored password, or the customer is told "renewed" and still
    # cannot log in.
    local pass nologin
    pass=$(db_get_field "ssh" "$user" "secret")
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$exp_system" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    acc_set_password "$user" "$pass" >&2 || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed" >&2; return 1; }
    # A locked account stays locked (db_set_expired keeps it suspended).
    [[ "$(db_get_field "ssh" "$user" "note")" == "locked" ]] && usermod -L "$user" >/dev/null 2>&1
  fi
  db_set_expired "ssh" "$user" "$new" || { err "database update failed" >&2; return 1; }
  db_audit "renew" "ssh" "$user" "+$((10#$days))d"
  echo "$new"
  return 0
}

# acc_ssh_lock USER: the account stops working (SSH, OpenVPN, UDP Custom) until
# acc_ssh_unlock; its sessions are dropped. Status 'suspended', note 'locked'.
acc_ssh_lock() { acc_locked _acc_ssh_lock "$@"; }
_acc_ssh_lock() {
  local user="$1" st
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  st=$(db_get_field "ssh" "$user" "status")
  case "$st" in
    active|suspended) ;;
    expired) err "account has expired" >&2; return 1 ;;
    *) err "account not found" >&2; return 4 ;;
  esac
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    err "'$user' is a system user, not a customer account" >&2; return 1
  fi
  # The Unix lock first: the database saying "locked" while the login still
  # worked (usermod failed, unchecked) was worse than no lock at all.
  local was_locked=0
  if id "$user" &>/dev/null; then
    [[ "$(passwd -S "$user" 2>/dev/null | awk '{print $2}')" == L ]] && was_locked=1
    usermod -L "$user" >/dev/null 2>&1 || { err "could not lock the Unix user '$user'" >&2; return 1; }
  fi
  if ! db_exec "UPDATE accounts SET status='suspended', note='locked', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status IN ('active','suspended');"; then
    (( was_locked )) || usermod -U "$user" >/dev/null 2>&1
    err "database update failed" >&2; return 1
  fi
  acc_ssh_kick "$user"
  db_audit "lock" "ssh" "$user" ""
  return 0
}

# acc_ssh_unlock USER [NEW_PASSWORD]
acc_ssh_unlock() { acc_locked acc_hold_signals _acc_ssh_unlock "$@"; }
_acc_ssh_unlock() {
  local user="$1" pass="${2:-}" st exp
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  st=$(db_get_field "ssh" "$user" "status"); exp=$(db_get_field "ssh" "$user" "expired_at")
  case "$st" in
    active|suspended) ;;
    expired) err "account has expired; renew it instead" >&2; return 1 ;;
    *) err "account not found" >&2; return 4 ;;
  esac
  [[ "$exp" =~ ^[0-9]{1,12}$ ]] && (( 10#$exp > $(date +%s) )) \
    || { err "account has expired; renew it instead" >&2; return 1; }
  if [[ -n "$pass" ]]; then
    _acc_ssh_set_password "$user" "$pass" || return $?
  fi
  if id "$user" &>/dev/null && ! acc_is_customer_user "$user"; then
    err "'$user' is a system user, not a customer account" >&2; return 1
  fi
  if ! id "$user" &>/dev/null; then
    # Gone (a restore rebuilds only active accounts): put it back.
    local nologin
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$(acc_shadow_date "$exp")" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    acc_set_password "$user" "$(db_get_field "ssh" "$user" "secret")" >&2 \
      || { userdel --force "$user" >/dev/null 2>&1; err "chpasswd failed" >&2; return 1; }
  fi
  usermod -U "$user" >/dev/null 2>&1
  # The login is locked again if the database still says suspended.
  db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status='suspended';" \
    || { [[ "$st" == suspended ]] && usermod -L "$user" >/dev/null 2>&1; err "database update failed" >&2; return 1; }
  db_audit "unlock" "ssh" "$user" ""
  return 0
}

# acc_ssh_set_password USER PASSWORD (same rules as a new account)
acc_ssh_set_password() { acc_locked _acc_ssh_set_password "$@"; }
_acc_ssh_set_password() {
  local user="$1" pass="$2" old
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  valid_password "$pass" || { err "password must be ${PASSWORD_RULE}" >&2; return 8; }
  db_account_exists "ssh" "$user" || { err "account not found" >&2; return 4; }
  old=$(db_get_field "ssh" "$user" "secret")
  [[ "$old" == "$pass" ]] && return 0
  if id "$user" &>/dev/null; then
    acc_set_password "$user" "$pass" || { err "chpasswd failed" >&2; return 1; }
    # chpasswd drops the "!" of a lock: keep a locked account locked.
    [[ "$(db_get_field "ssh" "$user" "status")" == "suspended" ]] && usermod -L "$user" >/dev/null 2>&1
  fi
  db_exec "UPDATE accounts SET secret='$(sql_escape "$pass")', updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "modify" "ssh" "$user" "password"
  return 0
}

# acc_ssh_set_limitip USER|"*" N (limit-ip-ssh reads it from the database)
acc_ssh_set_limitip() {
  local user="$1" n="$2" where="protocol='ssh' AND status!='deleted'"
  [[ "$n" =~ ^[0-9]{1,6}$ ]] || { err "invalid IP limit" >&2; return 1; }
  if [[ "$user" != "*" ]]; then
    db_account_exists "ssh" "$user" || { err "account not found" >&2; return 4; }
    where+=" AND username='$(sql_escape "$user")'"
  fi
  db_exec "UPDATE accounts SET limit_ip=$(( 10#$n )), updated_at=strftime('%s','now') WHERE ${where};" || return 1
  db_audit "limitip" "ssh" "$user" "ip=$(( 10#$n ))"
}

# acc_ssh_set_expiry USER EPOCH: the expiry set to EPOCH (the API's
# negative days; a renewal is acc_ssh_renew). EPOCH is in the future.
acc_ssh_set_expiry() { acc_locked _acc_ssh_set_expiry "$@"; }
_acc_ssh_set_expiry() {
  local user="$1" new="$2"
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  db_account_exists "ssh" "$user" || { err "account not found" >&2; return 4; }
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || { err "'$user' is a system user, not a customer account" >&2; return 1; }
    chage -E "$(acc_shadow_date "$new")" "$user" 2>/dev/null || { err "chage failed for '$user'" >&2; return 1; }
  fi
  db_exec "UPDATE accounts SET expired_at=$(( 10#$new )), updated_at=strftime('%s','now')
           WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status!='deleted';" \
    || { err "database update failed" >&2; return 1; }
  db_audit "expiry" "ssh" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# acc_ssh_ban USER UNTIL: locked until the epoch UNTIL, as a Limit IP lock
# (note iplimit-until:<epoch>; xp-ssh lifts it then). An account already
# banned gets the new time; one locked by the operator or expired is left
# alone (return 3).
acc_ssh_ban() { acc_locked _acc_ssh_ban "$@"; }
_acc_ssh_ban() {
  local user="$1" until="$2" row st note w
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  [[ "$until" =~ ^[0-9]{1,12}$ ]] || { err "invalid ban time" >&2; return 1; }
  w="protocol='ssh' AND username='$(sql_escape "$user")'"
  row=$(db_query "SELECT status, note FROM accounts WHERE ${w} AND status!='deleted';" $'\x1f')
  [[ -n "$row" ]] || { err "account not found" >&2; return 4; }
  IFS=$'\x1f' read -r st note <<<"$row"
  if [[ "$st" == suspended && "$note" == iplimit-until:* ]]; then
    db_exec "UPDATE accounts SET note='iplimit-until:$(( 10#$until ))', updated_at=strftime('%s','now')
             WHERE ${w} AND status='suspended' AND note LIKE 'iplimit-until:%';" || return 1
    db_audit "ban" "ssh" "$user" "until=$(date -d "@$until" '+%Y-%m-%d %H:%M')"
    return 0
  fi
  [[ "$st" == active ]] || { err "account is locked or expired" >&2; return 3; }
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || { err "'$user' is a system user, not a customer account" >&2; return 1; }
    usermod -L "$user" >/dev/null 2>&1 || { err "could not lock the Unix user '$user'" >&2; return 1; }
  fi
  if ! db_exec "UPDATE accounts SET status='suspended', note='iplimit-until:$(( 10#$until ))',
                  updated_at=strftime('%s','now') WHERE ${w} AND status='active';"; then
    id "$user" &>/dev/null && usermod -U "$user" >/dev/null 2>&1
    err "database update failed" >&2; return 1
  fi
  acc_ssh_kick "$user"
  db_audit "ban" "ssh" "$user" "until=$(date -d "@$until" '+%Y-%m-%d %H:%M')"
}

# acc_ssh_recover USER EPOCH: an expired or deleted account ("RECOVERY")
# active again until EPOCH, with its stored password and any lock lifted
# (recovering is the operator's decision). Recovery (menu) and the API.
acc_ssh_recover() { acc_locked _acc_ssh_recover "$@"; }
_acc_ssh_recover() {
  local user="$1" new="$2" w pass nologin created=0 exp_system
  valid_username "$user" || { err "invalid username" >&2; return 1; }
  [[ "$new" =~ ^[0-9]{1,12}$ ]] && (( 10#$new > $(date +%s) )) || { err "invalid expiry" >&2; return 1; }
  w="protocol='ssh' AND username='$(sql_escape "$user")'"
  [[ "$(db_query "SELECT status FROM accounts WHERE ${w};")" =~ ^(deleted|expired)$ ]] \
    || { err "${user} is not expired or deleted" >&2; return 3; }
  acc_zivpn_clash "$user" && { err "username '${user}' is a ZiVPN password (Include ZIVPN to SSH is on)" >&2; return 9; }
  pass=$(db_query "SELECT secret FROM accounts WHERE ${w} ORDER BY updated_at DESC LIMIT 1;")
  [[ -n "$pass" ]] || { err "no stored password for ${user}" >&2; return 1; }
  exp_system=$(acc_shadow_date "$new")
  if id "$user" &>/dev/null; then
    acc_is_customer_user "$user" || { err "${user} is a system user, not a customer account" >&2; return 1; }
    chage -E "$exp_system" "$user" 2>/dev/null || { err "chage failed for ${user}" >&2; return 1; }
    usermod -U "$user" >/dev/null 2>&1
  else
    nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
    useradd -e "$exp_system" -M -N -s "$nologin" "$user" >&2 || { err "useradd failed" >&2; return 1; }
    created=1
    acc_set_password "$user" "$pass" >&2 \
      || { userdel --force "$user" >/dev/null 2>&1; err "could not set the password" >&2; return 1; }
  fi
  db_exec "UPDATE accounts SET note='' WHERE ${w};"
  if ! db_set_expired "ssh" "$user" "$(( 10#$new ))"; then
    # No Unix user left behind for a row the database does not count.
    (( created )) && userdel --force "$user" >/dev/null 2>&1
    err "database update failed; account not recovered" >&2; return 1
  fi
  db_audit "recover" "ssh" "$user" "to=$(date -d "@$new" '+%Y-%m-%d %H:%M')"
}

# ---- SLOWDNS HELPERS ----
# Read the public key / NS zone written by the SlowDNS module (if installed).
sd_pubkey()   { cat /usr/sbin/vpnauto/slowdns/server.pub 2>/dev/null; }
sd_nsdomain() { grep -E '^NSDOMAIN=' /usr/sbin/vpnauto/slowdns/slowdns.conf 2>/dev/null | cut -d= -f2-; }

# ---- DISPLAY HELPERS ----
# The ports an SSH account is offered on, by KEY, as "443, 8443" (the API
# sends these strings; the menus drop the spaces). Empty: not on this server.
#   tls none any      HAProxy (SSH WebSocket/SSL; 2082/2083 carry SSH alone)
#   openssh dropbear  direct SSH
#   slowdns udpcustom squid udpgw
#   ovpntcp ovpnudp ovpnssl ovpndns sshohp ovpnohp
# OpenVPN TCP on HAProxy's ports too (haproxy-cfg routes it there once the
# TCP server exists), and OHP (ohp-setup) on 9080 and 9088.
ovpn_via_haproxy() {
  [[ -f /etc/openvpn/server/server-tcp-1194.conf ]] && grep -qs '^backend ovpn_tcp' /etc/haproxy/haproxy.cfg
}
ohp_installed() { [[ -f /etc/systemd/system/vpnauto-ohp.service ]]; }
acc_ports() {
  case "$1" in
    tls)       echo "443, 8443" ;;
    none)      echo "80, 8080" ;;
    any)       echo "2082, 2083, 8880" ;;
    openssh)   echo "22, 2222, 444" ;;
    dropbear)  echo "90, 143, 69, 109" ;;
    slowdns)   [[ -f /usr/sbin/vpnauto/slowdns/server.pub ]] && echo "53, 5300" ;;
    udpcustom) udpc_installed && echo "1-65535" ;;
    squid)     echo "3128" ;;
    udpgw)     echo "7100-7600" ;;
    ovpntcp)   echo "1194" ;;
    ovpnudp)   echo "25000" ;;
    ovpnssl)   ovpn_via_haproxy && echo "443" ;;
    sshohp)    ohp_installed && echo "9080" ;;
    ovpnohp)   ohp_installed && [[ -f /etc/openvpn/server/server-tcp-1194.conf ]] && echo "9088" ;;
    # SlowDNS carries OpenVPN too (FEATURES -> SlowDNS -> Change SSH to OpenVPN).
    ovpndns)   [[ -f /usr/sbin/vpnauto/slowdns/server.pub && -f /etc/openvpn/server/server-tcp-1194.conf ]] && echo "53" ;;
    *)         echo "" ;;
  esac
}

# "Label|ports" for every port line of an SSH account this server has, in
# Potato Tunneling's order and wording, the ports without spaces
# ("443,8443"). Keys acc_ports leaves empty are not on this server.
ACC_PORT_ROWS=("tls|TLS" "none|None TLS" "any|Any" "openssh|OpenSSH" "dropbear|Dropbear"
  "slowdns|SlowDNS" "udpcustom|UDP-Custom" "sshohp|OHP + SSH" "squid|Squid Proxy"
  "udpgw|BadVPN UDPGW" "ovpntcp|OpenVPN TCP" "ovpnssl|OpenVPN SSL" "ovpnudp|OpenVPN UDP"
  "ovpndns|OpenVPN DNS" "ovpnohp|OHP + OVPN")
acc_port_rows() {
  local r v
  for r in "${ACC_PORT_ROWS[@]}"; do
    v=$(acc_ports "${r%%|*}")
    # The API's ovpntcp is the server's own port; customers see 80 too.
    [[ "${r%%|*}" == ovpntcp && -n "$v" ]] && ovpn_via_haproxy && v="80, ${v}"
    [[ -n "$v" ]] && printf '%s|%s\n' "${r#*|}" "${v// /}"
  done
  return 0
}

# The expiry as accounts show it: the date, and the time too for a trial.
acc_exp_disp() {
  [[ "$1" =~ ^[0-9]{1,12}$ ]] || { echo "-"; return; }
  if [[ "${2:-}" == trial ]]; then date -d "@$1" '+%Y-%m-%d %H:%M'; else date -d "@$1" +%Y-%m-%d; fi
}

# The state the account pickers show: UNLOCKED, LOCKED (by the operator,
# Limit IP or quota), EXPIRED or DELETED.
acc_state_word() {
  case "$1" in
    active) echo "UNLOCKED" ;; suspended) echo "LOCKED" ;;
    expired) echo "EXPIRED" ;; deleted) echo "DELETED" ;; *) echo "${1^^}" ;;
  esac
}

# ---- ACCOUNT SCREENS, laid out as Potato Tunneling's ----
# The colours those screens use besides lib/common.sh's PT_* (the copied
# panel prints them as these codes; ACC_BLU: menu-xray's titles).
# shellcheck disable=SC2034
ACC_BLU='\033[0;34m'
ACC_GRN='\033[32m'
ACC_RED='\033[31m'
ACC_CYN='\033[0;36m'

# Traffic as Potato shows it: one decimal under 10 ("4.4GB",
# "1.8MB"), whole numbers above ("39GB", "620MB"), "0B" for nothing.
acc_size() {
  local b="$1"
  [[ "$b" =~ ^[0-9]{1,20}$ ]] || b=0
  numfmt --to=iec --suffix=B "$b" 2>/dev/null || pt_size "$b"
}
# A quota: "UL" (unlimited) for 0, whole GB as "10GB".
acc_quota_disp() {
  [[ "$1" =~ ^[1-9][0-9]{0,17}$ ]] || { echo "UL"; return; }
  if (( $1 % 1073741824 == 0 )); then echo "$(( $1 / 1073741824 ))GB"; else acc_size "$1"; fi
}

# The top of every account screen: cleared, a blank line, the brand box and
# a blank line.
acc_screen() { clear; echo; pt_brand; echo; }
# acc_title TEXT [LEFT]: a magenta title with no rule (the protocol over an
# Xray screen's list); LEFT columns before it, centred over the rule when
# not given.
acc_title() {
  local l="${2:-}"
  [[ "$l" =~ ^[0-9]+$ ]] || l=$(( 1 + (40 - ${#1}) / 2 ))
  printf '%*s%s%s\n' "$l" "" "$(pt_esc "$PT_TTL")" "$1"
}
# " You Choose ☞ USER [TAG]" between blank lines.
acc_choose() {
  echo
  echo -e " You Choose ${PT_HDR}☞${NC} ${ACC_GRN}${1}${NC}${2:+ [${2}]}"
  echo
}
# " ☞ USER" (the Limit IP and quota screens).
acc_hand() { echo -e " ${PT_HDR}☞${NC} ${ACC_GRN}${1}${NC}"; }
# A message after an action: " TEXT" after a blank line (colour codes in
# TEXT are made real).
acc_say() { echo; echo -e " ${1}"; }
# A wrong answer to a prompt, in red.
acc_bad() { echo -e " ${ACC_RED}${1}${NC}"; }

# acc_rows PROTO MODE: the accounts a screen lists, by name, into the arrays
# ACC_U (name), ACC_E (expiry), ACC_S (status), ACC_I (Limit IP), ACC_Q
# (quota, bytes), ACC_T (traffic used, bytes) and ACC_K (password or UUID).
# MODE: live (active and locked: what Potato lists), locked, or
# recover (expired and deleted: its "RECOVERY" accounts). Fails when the
# database cannot be read.
# shellcheck disable=SC2034 # the arrays are read by the callers
acc_rows() {
  local where rows u e s i q t k
  ACC_U=(); ACC_E=(); ACC_S=(); ACC_I=(); ACC_Q=(); ACC_T=(); ACC_K=()
  case "$2" in
    live)    where="status IN ('active','suspended')" ;;
    locked)  where="status='suspended'" ;;
    recover) where="status IN ('expired','deleted')" ;;
    *) return 1 ;;
  esac
  rows=$(db_query "SELECT username, expired_at, status, limit_ip, quota_bytes, used_bytes, secret
                   FROM accounts WHERE protocol='$(sql_escape "$1")' AND ${where}
                   ORDER BY username;" $'\x1f') || return 1
  while IFS=$'\x1f' read -r u e s i q t k; do
    [[ -n "$u" ]] || continue
    ACC_U+=("$u"); ACC_E+=("$e"); ACC_S+=("$s"); ACC_I+=("$i"); ACC_Q+=("$q"); ACC_T+=("$t"); ACC_K+=("$k")
  done <<<"$rows"
  return 0
}

# acc_table KIND [nototal]: the accounts of acc_rows as Potato's
# pickers list them, numbered. KIND is the last column: status
# (UNLOCKED/LOCKED), recover (RECOVERY), ip (LIMIT IP), quota (LIMIT QUOTA)
# or secret (PASSWORD/UUID; a long one is "Long Pass/Uuid").
acc_table() {
  local kind="$1" i n=${#ACC_U[@]} head
  case "$kind" in
    secret) head="USERNAME              PASSWORD/UUID" ;;
    ip)     head="USERNAME          EXP DATE          LIMIT IP" ;;
    quota)  head="USERNAME          EXP DATE          LIMIT QUOTA" ;;
    *)      head="USERNAME          EXP DATE          STATUS" ;;
  esac
  pt_eq
  printf '     %s%s\n' "$(pt_esc "$PT_HDR")" "$head"
  pt_eq
  for (( i = 0; i < n; i++ )); do
    case "$kind" in
      secret)
        if (( ${#ACC_K[i]} > 16 )); then
          printf '  %s) %-22s%s\n' "$(( i + 1 ))" "${ACC_U[i]}" "$(pt_esc "${ACC_RED}Long Pass/Uuid${NC}")"
        else
          printf '  %s) %-22s%s\n' "$(( i + 1 ))" "${ACC_U[i]}" "${ACC_K[i]}"
        fi ;;
      ip)      printf '  %s) %-18s%-18s %s\n' "$(( i + 1 ))" "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "${ACC_I[i]}" ;;
      quota)   printf '  %s) %-18s%-18s%s\n' "$(( i + 1 ))" "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "$(acc_quota_disp "${ACC_Q[i]}")" ;;
      recover) printf '  %s) %-18s%-18s%s\n' "$(( i + 1 ))" "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "RECOVERY" ;;
      *)       printf '  %s) %-18s%-18s%s\n' "$(( i + 1 ))" "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "$(acc_state_word "${ACC_S[i]}")" ;;
    esac
  done
  pt_eq
  [[ "${2:-}" == nototal ]] && return 0
  pt_total "$n"
  pt_eq
}

# The answer to a picker as one of acc_rows' accounts: its number in the
# list or its name. Sets PICK_USER.
acc_match() {
  local i n=${#ACC_U[@]}
  if [[ "$1" =~ ^[0-9]{1,6}$ ]] && (( 10#$1 >= 1 && 10#$1 <= n )); then
    PICK_USER="${ACC_U[10#$1 - 1]}"; return 0
  fi
  for (( i = 0; i < n; i++ )); do
    [[ -n "$1" && "${ACC_U[i]}" == "$1" ]] && { PICK_USER="${ACC_U[i]}"; return 0; }
  done
  return 1
}

# Nothing to list: the table's head and " You don't have a clients!", then
# back to the menu.
acc_none() {
  pt_eq
  printf '     %s%s\n' "$(pt_esc "$PT_HDR")" "USERNAME          EXP DATE          STATUS"
  pt_eq
  echo
  echo " You don't have a clients!"
  echo
  sleep 2
}

# acc_pick PROTO MODE KIND TOP [config]: Potato's account picker.
# TOP is the function that draws the screen above the list (again after a
# wrong answer); MODE as acc_rows, KIND as acc_table. The list, then
# "Select one client [1-N] or [user] :", answered with a number or a name.
# Any other answer: "User X Not Found", and the screen again 2 s later,
# until a valid one (Ctrl+C cancels; end-of-file ends the script, pt_ask).
# "config" (Check Config) puts a blank line after the answer. MODE recover
# also takes "deleteallusers". The account chosen is left in PICK_USER.
# Returns 0 (chosen), 2 ("deleteallusers"), 1 (none to list: "You don't
# have a clients!" was shown) or 3 (the database could not be read).
# shellcheck disable=SC2034 # PICK_USER: the result, read by the caller
acc_pick() {
  local proto="$1" mode="$2" kind="$3" top="$4" opt="${5:-}" ans range n
  PICK_USER=""
  while true; do
    "$top"
    acc_rows "$proto" "$mode" || { err "Could not read the account database."; return 3; }
    n=${#ACC_U[@]}
    (( n > 0 )) || { acc_none; return 1; }
    acc_table "$kind"
    echo
    if [[ "$mode" == recover ]]; then
      echo -e " Input type : ${PT_HDR}deleteallusers${NC}"
      echo "              for Delete All Users RECOVERY"
      echo
      pt_eq
      echo
    fi
    echo "   Press CTRL+C for CANCEL"
    echo
    range=1; (( n > 1 )) && range="1-${n}"
    pt_ask " Select one client [${range}] or [user] : " ans
    [[ "$opt" == config ]] && echo
    acc_match "$ans" && return 0
    [[ "$mode" == recover && "$ans" == deleteallusers ]] && return 2
    echo
    # The answer as typed (printf: a backslash in it is not interpreted).
    printf ' User %s%s%s Not Found\n' "$(pt_esc "$PT_HDR")" "$ans" "$(pt_esc "$NC")"
    echo
    echo " Try again in 2 second"
    sleep 2
  done
}

# acc_pick_name PROTO MODE TOP: Potato's SSH Lock and Unlock: the
# list with no total, then "Username :". A name not listed: "X Account Not
# Found, Check Again." and the screen again. Returns as acc_pick (0, 1, 3).
# shellcheck disable=SC2034 # PICK_USER: the result, read by the caller
acc_pick_name() {
  local proto="$1" mode="$2" top="$3" ans
  PICK_USER=""
  while true; do
    "$top"
    acc_rows "$proto" "$mode" || { err "Could not read the account database."; return 3; }
    (( ${#ACC_U[@]} > 0 )) || { acc_none; return 1; }
    acc_table status nototal
    echo
    pt_ask "          Username : " ans
    acc_match "$ans" && return 0
    echo
    printf ' %s%s%s Account Not Found, Check Again.\n' "$(pt_esc "$ACC_RED")" "$ans" "$(pt_esc "$NC")"
    echo
    sleep 2
  done
}

# acc_purge_recovery PROTO [USER]: "deleteallusers": every expired and
# deleted account of PROTO (or only USER, the API's DELETE of a RECOVERY
# account) is removed for good (a Unix user an expired SSH account still
# has, which xp-ssh failed to remove, goes too). Prints the number.
acc_purge_recovery() { acc_locked _acc_purge_recovery "$@"; }
_acc_purge_recovery() {
  local proto="$1" only="${2:-}" u n one=""
  if [[ -n "$only" ]]; then
    valid_username "$only" || { err "invalid username" >&2; return 1; }
    one=" AND username='$(sql_escape "$only")'"
  fi
  # A row whose Unix user could not be removed is kept (xp-ssh retries it):
  # without its row, the user would stay behind for good and its name could
  # never be used again.
  local keep=""
  if [[ "$proto" == ssh ]]; then
    while IFS= read -r u; do
      valid_username "$u" || continue
      id "$u" &>/dev/null && acc_is_customer_user "$u" || continue
      acc_ssh_kick "$u"
      userdel --force "$u" >/dev/null 2>&1 || keep+=",'$(sql_escape "$u")'"
    done < <(db_query "SELECT username FROM accounts WHERE protocol='ssh' AND status IN ('expired','deleted')${one};")
  fi
  n=$(db_query "DELETE FROM accounts WHERE protocol='$(sql_escape "$proto")'
                  AND status IN ('expired','deleted') AND username NOT IN (''${keep})${one};
                SELECT changes();") || return 1
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  db_audit "purge" "$proto" "${only:-*}" "recovery: ${n}"
  echo "$n"
}

# ---- CHECK CONFIG ----
# The rule and centred titles of the account details (plain cyan rule,
# magenta titles), as Potato prints them.
acc_cline() { printf '%s %s%s\n' "$(pt_esc "$ACC_CYN")" "$PT_RULE" "$(pt_esc "$NC")"; }
# acc_ctitle TEXT [TAIL]: TEXT centred over the rule; TAIL follows it (the
# Potato leaves 12 spaces after most of them).
acc_ctitle() {
  printf '%s%*s%s%s\n' "$(pt_esc "$PT_TTL")" $(( 1 + (40 - ${#1}) / 2 )) "" "$1" "${2-            }"
}
# The top of the account details: cleared, the brand between rules.
acc_cbrand() { clear 2>/dev/null; echo; acc_cline; acc_ctitle "$(get_brand)"; acc_cline; echo; }

# One SSH account as Potato Tunneling prints it ("Check Config", and after
# Create or Trial), with only the ports and services this server has.
# ssh_print_cli USER PASS EXPIRY_EPOCH [trial]
ssh_print_cli() {
  local user="$1" pass="$2" exp="$3" kind="${4:-}" d key ns="" label ports
  d=$(get_domain); key=$(sd_pubkey)
  [[ -n "$key" ]] && ns=$(sd_nsdomain)
  acc_cbrand
  acc_ctitle "SSH/Dropbear"
  acc_cline
  pt_kv "HOST" "$d" 17
  [[ -n "$key" ]] && pt_kv "NameServer" "${ns:-not set}" 17
  pt_kv "Username" "$user" 17
  pt_kv "Password" "$pass" 17
  [[ -n "$key" ]] && pt_kv "PUB Key" "$key" 17
  acc_cline
  while IFS='|' read -r label ports; do
    pt_kv "$label" "$ports" 17
  done < <(acc_port_rows)
  acc_cline
  if [[ -n "$(acc_ports ovpntcp)$(acc_ports ovpnudp)" ]]; then
    acc_ctitle "OpenVPN"
    acc_cline
    if [[ -s /var/www/html/vpnauto/openvpn/config.zip ]]; then
      echo " https://${d}/vpnauto/openvpn/config.zip"
    else
      [[ -n "$(acc_ports ovpntcp)" ]] && echo " https://${d}/vpnauto/openvpn/tcp.ovpn"
      [[ -n "$(acc_ports ovpnudp)" ]] && echo " https://${d}/vpnauto/openvpn/udp.ovpn"
    fi
    acc_cline
  fi
  printf '%s         Expired  :  %s\n' "$(pt_esc "$PT_HDR")" "$(acc_exp_disp "$exp" "$kind")"
  acc_cline
  echo
}

# The same for Telegram (HTML).
# ssh_tg_text USER PASS EXPIRY_EPOCH [trial]
ssh_tg_text() {
  local user="$1" pass="$2" exp="$3" kind="${4:-}" d key ns="" title="SSH/Dropbear" label ports
  d=$(get_domain); key=$(sd_pubkey)
  [[ -n "$key" ]] && ns=$(sd_nsdomain)
  [[ "$kind" == trial ]] && title="SSH/Dropbear TRIAL"
  # parse_mode=HTML: "<" or "&" in a stored password broke the message, and
  # the plain-text retry then cut the password short.
  user=$(html_escape "$user"); pass=$(html_escape "$pass"); d=$(html_escape "$d")
  cat <<EOF
<b>————————————————————</b>
<b>$(html_escape "$(get_brand)")</b>
<b>${title}</b>
<b>————————————————————</b>
<b>HOST       :</b> <code>${d}</code>
EOF
  [[ -n "$key" ]] && echo "<b>NameServer :</b> <code>$(html_escape "${ns:-not set}")</code>"
  echo "<b>Username   :</b> <code>${user}</code>"
  echo "<b>Password   :</b> <code>${pass}</code>"
  [[ -n "$key" ]] && echo "<b>PUB Key    :</b> <code>$(html_escape "$key")</code>"
  echo "<b>————————————————————</b>"
  while IFS='|' read -r label ports; do
    echo "<b>$(html_escape "$label") :</b> ${ports}"
  done < <(acc_port_rows)
  echo "<b>————————————————————</b>"
  if [[ -n "$(acc_ports ovpntcp)$(acc_ports ovpnudp)" ]]; then
    echo "<b>OpenVPN :</b>"
    [[ -s /var/www/html/vpnauto/openvpn/config.zip ]] && echo "https://${d}/vpnauto/openvpn/config.zip"
    [[ -n "$(acc_ports ovpntcp)" ]] && echo "https://${d}/vpnauto/openvpn/tcp.ovpn"
    [[ -n "$(acc_ports ovpnudp)" ]] && echo "https://${d}/vpnauto/openvpn/udp.ovpn"
    echo "<b>————————————————————</b>"
  fi
  echo "<b>HTTP Custom :</b>"
  echo "<code>${d}:1-65535@${user}:${pass}</code>"
  echo "<b>Payload WS :</b>"
  echo "<code>GET /ssh HTTP/1.1[crlf]Host: ${d}[crlf]Upgrade: websocket[crlf][crlf]</code>"
  echo "<b>————————————————————</b>"
  echo "<b>Expired :</b> $(acc_exp_disp "$exp" "$kind")"
}
