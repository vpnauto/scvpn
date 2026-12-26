#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Check Config: one SSH account's details
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

db_init
pt_locale

acc_pick ssh live status acc_screen config
case $? in 0) ;; 1) exit 0 ;; *) pt_enter; exit 0 ;; esac
echo ""
pass=$(db_get_field "ssh" "$PICK_USER" "secret")
exp=$(db_get_field "ssh" "$PICK_USER" "expired_at")
# The time too when less than a day is left (a trial).
kind=""
[[ "$exp" =~ ^[0-9]{1,12}$ ]] && (( 10#$exp - $(date +%s) < 86400 )) && kind=trial
ssh_print_cli "$PICK_USER" "$pass" "$exp" "$kind"
pt_enter
exit 0
