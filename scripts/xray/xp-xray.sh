#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Expire Xray accounts (VMess, VLESS, Trojan) and
#              lift Limit-IP locks whose time is up; run every minute by
#              expire-all
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/xray.sh

db_init
xr_installed || exit 0
now=$(date +%s)
expired=()

run() {
  # Claimed in one UPDATE each, under the account lock: a renewal that ran
  # first moved expired_at forward, and then nothing matches.
  local rows p u
  rows=$(db_query "SELECT protocol, username FROM accounts
                   WHERE protocol IN (${XR_PROTOS_SQL})
                     AND status IN ('active','suspended') AND expired_at < ${now};" $'\x1f') || return 1
  while IFS=$'\x1f' read -r p u; do
    [[ -n "$u" ]] || continue
    xr_proto_ok "$p" && valid_username "$u" || continue
    [[ "$(db_query "UPDATE accounts SET status='expired', note=CASE WHEN note='locked' THEN 'locked' ELSE '' END, updated_at=strftime('%s','now')
                    WHERE protocol='${p}' AND username='$(sql_escape "$u")'
                      AND status IN ('active','suspended') AND expired_at < ${now};
                    SELECT changes();")" == "1" ]] || continue
    db_audit "expire" "$p" "$u" ""
    expired+=("${p}|${u}")
  done <<<"$rows"

  # Limit IP locks (limit-ip-xray) end on their own after their time.
  rows=$(db_query "SELECT protocol, username, note FROM accounts
                   WHERE protocol IN (${XR_PROTOS_SQL}) AND status='suspended'
                     AND note LIKE 'iplimit-until:%';" $'\x1f') || return 1
  local note until
  while IFS=$'\x1f' read -r p u note; do
    [[ -n "$u" ]] || continue
    until=${note#iplimit-until:}
    [[ "$until" =~ ^[0-9]{1,12}$ ]] || until=0
    (( 10#$until <= now )) || continue
    db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
             WHERE protocol='$(sql_escape "$p")' AND username='$(sql_escape "$u")' AND status='suspended';"
    db_audit "iplimit_unlock" "$p" "$u" ""
  done <<<"$rows"

  # Every run, not only after a change: a sync that failed before (Xray
  # down, disk full) is retried, so an expiry is never left unenforced.
  # Nothing happens when the config already matches the database.
  _xr_sync
  return 0
}
acc_locked run

# One message for all (see xp-ssh): one by one, a rate-limited bot held
# back the IP-limit, quota and ZiVPN jobs after this one.
tg_all=""
for e in "${expired[@]}"; do
  tg_all+="${tg_all:+%0A%0A}<b>[ $(xr_label "${e%%|*}") EXPIRED ]</b>%0AUsername: <code>${e#*|}</code>"
done
[[ -n "$tg_all" ]] && tg_send "$tg_all"
exit 0
