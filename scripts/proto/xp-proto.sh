#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Minute job of ZiVPN accounts (run by expire-all): traffic, expiry, timed locks,
#              quota, Limit IP, then each server synced
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# The traffic and online lists are read from the servers first, outside
# the account lock (a slow server must not hold up the website's account
# changes); the traffic goes to a spool file first, so a run that cannot
# take the lock leaves it to the next one. Then for each protocol, under
# the lock:
#   1. the traffic since the last run is added to used_bytes;
#   2. accounts past their expiry become 'expired' (RECOVERY);
#   3. timed locks (iplimit-until:<epoch>) whose time is up are lifted;
#   4. an account over its quota is locked (note 'quota');
#   5. an account seen from more addresses than its Limit IP is locked for
#      the ban time of the main menu (SET REDUCE/TIME), as for Xray;
#   6. the server is synced: every run, so a sync that failed before is
#      retried; a backend changes nothing when it already matches. Each
#      sync takes the lock on its own after steps 1-5 of every protocol,
#      with short timeouts (NP_CALL_TIMEOUT), so a hung server holds up the
#      other account changes for seconds, not a minute.
# ========================================================
. /usr/sbin/vpnauto/lib/proto.sh

db_init
now=$(date +%s)
BAN_MIN=$(pt_ban_min)
export NP_CALL_TIMEOUT=8
SPOOL="${AS_ETC}/xp-proto-usage"   # "PROTO USER BYTES" not yet added

declare -A ONLINE=()
gather() {
  local p u n
  for p in $NP_PROTOS; do
    np_installed "$p" || continue
    while read -r u n; do
      [[ -n "$u" && "$n" =~ ^[0-9]{1,18}$ ]] && echo "${p} ${u} ${n}"
    done < <(np_call "$p" usage 2>/dev/null) | ( umask 077; cat >>"$SPOOL" )
    ONLINE[$p]=$(np_call "$p" online 2>/dev/null)
  done
  [[ -s "$SPOOL" ]] || rm -f "$SPOOL"
  return 0
}

# 1. traffic, under the lock: the spool (this run's and any a failed run
# left) taken whole, so a run that starts meanwhile writes a new one, and
# added in one transaction; it is removed only once that committed.
add_traffic() {
  local p u n sql="" w="${SPOOL}.work"
  if [[ -f "$SPOOL" ]]; then
    if [[ -f "$w" ]]; then cat "$SPOOL" >>"$w" && rm -f "$SPOOL"; else mv -f "$SPOOL" "$w"; fi
  fi
  [[ -f "$w" ]] || return 0
  while read -r p u n; do
    [[ " $NP_PROTOS " == *" ${p} "* ]] && valid_username "$u" && [[ "$n" =~ ^[0-9]{1,18}$ ]] && (( n > 0 )) || continue
    sql+="UPDATE accounts SET used_bytes=used_bytes+${n} WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status!='deleted';"$'\n'
  done <"$w"
  if [[ -z "$sql" ]] || db_exec "BEGIN IMMEDIATE;
${sql}COMMIT;"; then rm -f "$w"; fi
}

one() {
  local p="$1" rows u n w
  np_installed "$p" || return 0
  # 2. expiry
  rows=$(db_query "SELECT username FROM accounts WHERE protocol='${p}'
                   AND status IN ('active','suspended') AND expired_at < ${now};") || return 1
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    [[ "$(db_query "UPDATE accounts SET status='expired', note=CASE WHEN note='locked' THEN 'locked' ELSE '' END,
                      updated_at=strftime('%s','now')
                    WHERE protocol='${p}' AND username='$(sql_escape "$u")'
                      AND status IN ('active','suspended') AND expired_at < ${now};
                    SELECT changes();")" == 1 ]] && db_audit "expire" "$p" "$u" ""
  done <<<"$rows"
  # 3. timed locks
  rows=$(db_query "SELECT username FROM accounts WHERE protocol='${p}' AND status='suspended'
                   AND note LIKE 'iplimit-until:%' AND CAST(substr(note, 15) AS INTEGER) <= ${now};")
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
             WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status='suspended'
               AND note LIKE 'iplimit-until:%';" && db_audit "iplimit_unlock" "$p" "$u" ""
  done <<<"$rows"
  # 4. quota
  rows=$(db_query "SELECT username FROM accounts WHERE protocol='${p}' AND status='active'
                   AND quota_bytes > 0 AND used_bytes >= quota_bytes;")
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    db_exec "UPDATE accounts SET status='suspended', note='quota', updated_at=strftime('%s','now')
             WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status='active';" \
      && db_audit "quota_lock" "$p" "$u" ""
  done <<<"$rows"
  # 5. Limit IP
  local -A seen=()
  while IFS=$'\t' read -r u _ n; do
    valid_username "$u" && [[ -n "$n" ]] || continue
    seen["$u"]+="${n} "
  done <<<"${ONLINE[$p]:-}"
  local lim cnt
  for u in "${!seen[@]}"; do
    cnt=$(tr ' ' '\n' <<<"${seen[$u]}" | grep -v '^$' | sort -u | wc -l)
    lim=$(db_query "SELECT limit_ip FROM accounts WHERE protocol='${p}' AND username='$(sql_escape "$u")' AND status='active';")
    [[ "$lim" =~ ^[0-9]+$ ]] && (( lim > 0 && cnt > lim )) || continue
    w="protocol='${p}' AND username='$(sql_escape "$u")'"
    db_exec "UPDATE accounts SET status='suspended', note='iplimit-until:$(( now + BAN_MIN * 60 ))',
               updated_at=strftime('%s','now') WHERE ${w} AND status='active';" \
      && db_audit "iplimit_lock" "$p" "$u" "ips=${cnt} lock=${BAN_MIN}m"
  done
  return 0
}

run() {
  local p
  add_traffic
  for p in $NP_PROTOS; do one "$p"; done
}
gather
acc_locked run || exit 1
# 6. sync (each under the lock on its own)
for p in $NP_PROTOS; do
  np_installed "$p" || continue
  np_sync "$p" >/dev/null 2>&1 || echo "xp-proto: $(np_label "$p") sync failed" >&2
done
