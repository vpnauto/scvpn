#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Delete SSH account (soft-delete, recoverable)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
db_init
pt_locale

# Potato Tunneling's screen: the menu's title over the live accounts. An
# expired account is not here: Recovery holds it.
top() { acc_screen; acc_title "SSH-Dropbear-OpenVPN"; pt_line; echo ""; }
acc_pick ssh live status top
case $? in 0) ;; 1) exit 0 ;; *) pt_enter; exit 0 ;; esac
user="$PICK_USER"
acc_choose "$user" delete
if ! pt_yes " Delete this account? (y/N) : "; then acc_say "Cancelled"; pt_enter; exit 0; fi

if acc_ssh_delete "$user"; then
  tg_send "<b>[ SSH DELETED ]</b>%0AUsername: <code>${user}</code>"
  acc_say "User ${PT_HDR}${user}${NC} Deleted (kept in Recovery)"
else
  acc_say "${ACC_RED}Failed to delete ${user}${NC}"
fi
pt_enter
exit 0
