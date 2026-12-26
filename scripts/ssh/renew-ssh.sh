#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Renew SSH account
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
db_init
pt_locale

# Potato Tunneling's screen (the title over a "=" rule here). Live accounts
# only: an expired one comes back through Recovery.
top() { acc_screen; acc_title "SSH-Dropbear-OpenVPN"; pt_eq; echo ""; }
acc_pick ssh live status top
case $? in 0) ;; 1) exit 0 ;; *) pt_enter; exit 0 ;; esac
user="$PICK_USER"
acc_choose "$user" renew
while true; do
  pt_ask " Day   Extend     :  " days
  valid_days "$days" && break
  acc_bad "Day Extend: 1-3650"
done
days=$(( 10#$days ))

if new_epoch=$(acc_ssh_renew "$user" "$days") && [[ "$new_epoch" =~ ^[0-9]+$ ]]; then
  new_disp=$(acc_exp_disp "$new_epoch" trial)
  tg_send "<b>[ SSH RENEWED ]</b>%0AUsername: <code>${user}</code>%0ANew expiry: <code>${new_disp}</code>"
  acc_say "User ${PT_HDR}${user}${NC} Renewed ${ACC_GRN}${days}${NC} Days"
  echo -e " Expired  :  ${new_disp}"
else
  acc_say "${ACC_RED}Renew failed${NC}"
fi
pt_enter
exit 0
