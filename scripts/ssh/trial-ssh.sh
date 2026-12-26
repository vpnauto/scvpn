#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Create trial SSH account
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
db_init
pt_locale

# Potato Tunneling makes a trial at once; here the operator gives its time
# and Limit IP, on a screen in that panel's style (its time hints are the
# ones of main menu -> SET REDUCE/TIME). The result is Check Config's.
acc_screen
echo " Time Format :"
echo ""
echo -e "   ${ACC_GRN}m - M (Minutes)${NC}"
echo -e "   ${ACC_GRN}h - H (Hours)${NC}"
echo -e "   ${ACC_GRN}d - D (Days)${NC}"
echo ""
echo -e " Example : ${PT_HDR}1h${NC} for 1 hours"
echo -e " ${PT_HDR}0${NC} for No Limit IP"
echo ""
echo " Press CTRL+C for CANCEL"
pt_line
echo ""
duration="" limit_ip=""
while true; do
  pt_ask " Trial Time    : " duration
  duration="${duration//[[:space:]]/}"; duration="${duration,,}"
  valid_duration "$duration" && break
  acc_bad "Format : 60m, 2h or 1d"
done
while true; do
  pt_ask " Limit (IP)    : " limit_ip
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] && break
  acc_bad "Limit (IP): a number, 0 for No Limit"
done

# "trial" + 5 letters/digits and an 8-character password (main menu 8 can
# put the brand in either); a name already taken is drawn again.
for _ in 1 2 3 4 5; do
  user=$(trial_user)
  db_account_exists ssh "$user" || id "$user" &>/dev/null || break
done
pass=$(trial_pass)
secs=$(duration_to_seconds "$duration")
exp_epoch=$(( $(date +%s) + secs ))

# Same path as a normal account (lock, checks, rollback).
if ! acc_ssh_create_at "$user" "$pass" "$limit_ip" "$exp_epoch" "trial ${duration}"; then
  acc_say "${ACC_RED}Trial not created${NC}"; pt_enter; exit 1
fi

tg_send "$(ssh_tg_text "$user" "$pass" "$exp_epoch" trial)"
ssh_print_cli "$user" "$pass" "$exp_epoch" trial
pt_enter
exit 0
