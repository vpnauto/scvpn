#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Recover (restore) deleted/expired SSH account
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
db_init
pt_locale

# Potato Tunneling's Recovery: the expired and deleted accounts, "RECOVERY";
# one comes back with a new expiry, "deleteallusers" removes them all.
acc_pick ssh recover recover acc_screen
rc=$?
if (( rc == 2 )); then
  n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND status IN ('expired','deleted');")
  echo ""
  if pt_yes " Delete all ${n:-0} RECOVERY accounts for good? (y/N) : "; then
    if n=$(acc_purge_recovery ssh); then acc_say "All Users RECOVERY Deleted (${n})"
    else acc_say "${ACC_RED}Could not delete them${NC}"; fi
  else
    acc_say "Cancelled"
  fi
  pt_enter; exit 0
fi
case $rc in 0) ;; 1) exit 0 ;; *) pt_enter; exit 0 ;; esac
user="$PICK_USER"
acc_choose "$user" recovery
while true; do
  pt_ask " Day   Extend     :  " days
  valid_days "$days" && break
  acc_bad "Day Extend: 1-3650"
done

days=$(( 10#$days ))

# Under the account lock, like every other account change (acc_ssh_recover
# does the work, for the API too); any step that fails is reported instead
# of "Recovered" with a half-made account.
recover() {
  local base now
  new_epoch=""   # shown after the run
  # The days count from the old expiry when time was left (a deleted
  # account keeps it), as for Xray. Not db_get_field: it skips deleted rows.
  now=$(date +%s)
  base=$(db_query "SELECT expired_at FROM accounts WHERE protocol='ssh' AND username='$(sql_escape "$user")' ORDER BY updated_at DESC LIMIT 1;")
  [[ "$base" =~ ^[0-9]{1,12}$ ]] && (( 10#$base > now )) && base=$(( 10#$base )) || base=$now
  new_epoch=$(( base + days * 86400 ))
  _acc_ssh_recover "$user" "$new_epoch"
}

if acc_locked recover; then
  tg_send "<b>[ SSH RECOVERED ]</b>%0AUsername: <code>$(html_escape "$user")</code>%0ANew expiry: <code>$(acc_exp_disp "$new_epoch")</code>"
  acc_say "User ${PT_HDR}${user}${NC} Recovered ${ACC_GRN}${days}${NC} Days"
  echo -e " Expired  :  $(acc_exp_disp "$new_epoch")"
else
  acc_say "${ACC_RED}Recovery of ${user} failed${NC}"
fi
pt_enter
exit 0
