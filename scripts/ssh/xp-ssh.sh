#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Auto-expire SSH accounts (DB-driven)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

db_init
now=$(date +%s)

# Read the list first so no read transaction is open while rows are updated.
# Locked accounts ('suspended') expire too: their Unix user goes away.
mapfile -t due < <(db_query "SELECT username FROM accounts
                             WHERE protocol='ssh' AND status IN ('active','suspended')
                               AND expired_at < ${now};")

expired=0; gone=()
for user in "${due[@]}"; do
  [[ -z "$user" ]] && continue
  valid_username "$user" || continue
  # Claim, kick and remove under the account lock, so a renewal cannot land
  # between the claim and userdel (it would re-activate a row whose Unix
  # user is about to disappear). A renewal that ran first has moved
  # expired_at forward, and then the claim changes nothing.
  acc_lock || continue
  # An operator's lock (note 'locked') outlives the expiry: a renewal must
  # not reopen an account that was locked on purpose (db_set_expired).
  claimed=$(db_query "UPDATE accounts SET status='expired',
                        note=CASE WHEN note='locked' THEN 'locked' ELSE '' END,
                        updated_at=strftime('%s','now')
                      WHERE protocol='ssh' AND username='$(sql_escape "$user")'
                        AND status IN ('active','suspended') AND expired_at < ${now};
                      SELECT changes();")
  if [[ "$claimed" != "1" ]]; then acc_unlock; continue; fi
  # Password locked first, so a reconnect between the kick and userdel
  # fails. Kick only this customer: restarting Dropbear here dropped every
  # WS/SSL customer each time any single account expired.
  acc_is_customer_user "$user" && usermod -L "$user" >/dev/null 2>&1
  acc_ssh_kick "$user"
  acc_is_customer_user "$user" && userdel --force "$user" >/dev/null 2>&1
  db_audit "expire" "ssh" "$user" ""
  acc_unlock
  expired=$((expired+1))
  gone+=("$user")
done
# One Telegram message for all of them, after every expiry is enforced:
# sent one by one between expiries, a rate-limited bot (about 20 messages a
# minute in a group; each 429 waits up to 30 s) held back the next
# customers' cut-off, and Xray's and ZiVPN's expiry after this job, for
# many minutes. (tg_send splits a long text itself.)
tg_all=""
for user in "${gone[@]}"; do tg_all+="${tg_all:+%0A%0A}<b>[ SSH EXPIRED ]</b>%0AUsername: <code>${user}</code>"; done
# An expired or deleted account whose Unix user is still here (userdel
# failed: a locked /etc/passwd, a full disk; a dropped session half-way
# through Delete) would keep working over Dropbear, which does not read the
# shadow expiry. Try again each run. (db_get_field skips deleted rows, so
# the status is read here directly.)
mapfile -t stale < <(grep -xF -f <(db_query "SELECT username FROM accounts WHERE protocol='ssh' AND status IN ('expired','deleted');") \
                       <(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 ~ /(nologin|false)$/ {print $1}'))
for user in "${stale[@]}"; do
  valid_username "$user" || continue
  acc_lock || continue
  st=$(db_query "SELECT status FROM accounts WHERE protocol='ssh' AND username='$(sql_escape "$user")' LIMIT 1;")
  if [[ "$st" == expired || "$st" == deleted ]] && acc_is_customer_user "$user"; then
    acc_ssh_kick "$user"
    userdel --force "$user" >/dev/null 2>&1 && db_audit "expire" "ssh" "$user" "unix user removed on retry"
  fi
  acc_unlock
done
# Limit IP locks (limit-ip-ssh) end when their time is up (main menu ->
# SET REDUCE/TIME). A renewal in the meantime made the row active again but
# left the password locked: that is lifted here as well.
mapfile -t banned < <(db_query "SELECT username, note FROM accounts WHERE protocol='ssh'
                                AND status IN ('active','suspended') AND note LIKE 'iplimit-until:%';")
for row in "${banned[@]}"; do
  user="${row%%|*}"; until="${row#*|iplimit-until:}"
  valid_username "$user" || continue
  [[ "$until" =~ ^[0-9]{1,12}$ ]] || until=0
  (( 10#$until <= now )) || continue
  acc_lock || continue
  lifted=$(db_query "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
                     WHERE protocol='ssh' AND username='$(sql_escape "$user")'
                       AND status IN ('active','suspended') AND note LIKE 'iplimit-until:%'
                       AND expired_at >= ${now};
                     SELECT changes();")
  if [[ "$lifted" == "1" ]]; then
    if id "$user" &>/dev/null; then
      acc_is_customer_user "$user" && usermod -U "$user" >/dev/null 2>&1
    else
      # No Unix user (a restore before 2026-12-07 made none for suspended
      # accounts): made again from the row, as Unlock does, or the account
      # would be "active" with no way to log in.
      exp=$(db_get_field "ssh" "$user" "expired_at")
      nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
      if shadow=$(acc_shadow_date "$exp") \
         && useradd -e "$shadow" -M -N -s "$nologin" "$user" >/dev/null 2>&1; then
        acc_set_password "$user" "$(db_get_field "ssh" "$user" "secret")" >/dev/null 2>&1 \
          || userdel --force "$user" >/dev/null 2>&1
      fi
    fi
    db_audit "iplimit_unlock" "ssh" "$user" ""
  fi
  acc_unlock
done
[[ -n "$tg_all" ]] && tg_send "$tg_all"
exit 0
