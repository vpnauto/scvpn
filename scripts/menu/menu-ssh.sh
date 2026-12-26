#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SSH account menu (SSH, WS/TLS, SlowDNS, OpenVPN, UDP Custom),
#              laid out as Potato Tunneling's "SSH-Dropbear-OpenVPN"
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
db_init
pt_locale
pt_menu_start

# 5. Modify Password: Potato Tunneling's screen. Its rule for the new one
# (at most 36, none blank) and this panel's (lib/common.sh PASSWORD_RULE).
pw_top() { acc_screen; echo ""; }
do_password() {
  local u p
  acc_pick ssh live secret pw_top
  case $? in 0) ;; 1) return ;; *) pt_enter; return ;; esac
  u="$PICK_USER"
  acc_choose "$u"
  echo " Maximum PASSWORD/UUID 36"
  echo " and"
  echo " PASSWORD/UUID No Blank"
  pt_line
  echo ""
  while true; do
    pt_ask " PASSWORD/UUID : " p
    (( ${#p} <= 36 )) && valid_password "$p" && break
    acc_bad "Password: ${PASSWORD_RULE%%-*}-36 characters: ${PASSWORD_RULE#*: }"
  done
  if acc_ssh_set_password "$u" "$p"; then
    acc_say "User ${PT_HDR}${u}${NC} Password Changed"
    pt_kv "Username" "$u"
    pt_kv "Password" "$p"
  else
    acc_say "${ACC_RED}Password not changed${NC}"
  fi
  pt_enter
}

# 8 / 9. Lock and Unlock, Potato Tunneling's way: the list, then
# "Username :". A locked account stops working (SSH, OpenVPN, UDP Custom)
# and its sessions end, until it is unlocked.
do_lock() {
  acc_pick_name ssh live acc_screen
  case $? in 0) ;; 1) return ;; *) pt_enter; return ;; esac
  if [[ "$(db_get_field ssh "$PICK_USER" note)" == locked ]]; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} is Locked already"
  elif acc_ssh_lock "$PICK_USER"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Locked"
  else
    acc_say "${ACC_RED}Lock failed${NC}"
  fi
  pt_enter
}

do_unlock() {
  local n
  n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='ssh' AND status='suspended';")
  if [[ "$n" == 0 ]]; then
    acc_screen
    echo -e " ${ACC_RED}You don't have an locked accounts${NC}"
    sleep 2
    return
  fi
  acc_pick_name ssh locked acc_screen
  case $? in 0) ;; 1) return ;; *) pt_enter; return ;; esac
  if acc_ssh_unlock "$PICK_USER"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Unlocked"
  else
    acc_say "${ACC_RED}Unlock failed${NC}"
  fi
  pt_enter
}

# 12 / 13. Limit IP (limit-ip-ssh reads it on every run); 0 is no limit.
ask_limit() {
  while true; do
    pt_ask " Limit (IP) : " REPLY_LIMIT
    [[ "$REPLY_LIMIT" =~ ^[0-9]{1,6}$ ]] && { REPLY_LIMIT=$(( 10#$REPLY_LIMIT )); return 0; }
    acc_bad "Limit (IP): a number, 0 for No Limit"
  done
}

lim_top() { acc_screen; echo ""; }
do_limitip() {
  acc_pick ssh live ip lim_top
  case $? in 0) ;; 1) return ;; *) pt_enter; return ;; esac
  acc_screen
  acc_hand "$PICK_USER"
  echo ""
  pt_line
  echo ""
  ask_limit
  if acc_ssh_set_limitip "$PICK_USER" "$REPLY_LIMIT"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Limit (IP) : ${ACC_GRN}${REPLY_LIMIT}${NC}"
  else
    acc_say "${ACC_RED}Limit IP not changed${NC}"
  fi
  pt_enter
}

do_limitip_all() {
  lim_top
  acc_rows ssh live || { err "Could not read the account database."; pt_enter; return; }
  (( ${#ACC_U[@]} > 0 )) || { acc_none; return; }
  acc_table ip
  echo ""
  echo "   Press CTRL+C for CANCEL"
  echo ""
  ask_limit
  if acc_ssh_set_limitip "*" "$REPLY_LIMIT"; then
    acc_say "All Users Limit (IP) : ${ACC_GRN}${REPLY_LIMIT}${NC}"
  else
    acc_say "${ACC_RED}Limit IP not changed${NC}"
  fi
  pt_enter
}

while true; do
  # Cleared twice, as Potato does.
  clear
  pt_mscreen "SSH-Dropbear-OpenVPN"
  pt_btop
  pt_bopt 1 "Create"
  pt_bopt 2 "Trial"
  pt_bopt 3 "Delete"
  pt_bopt 4 "Renew/Extend"
  pt_bopt 5 "Modify Password"
  pt_bopt 6 "Check Users Login"
  pt_bopt 7 "List Users"
  pt_bsep "LOCK & UNLOCK" 14
  pt_bopt 8 "Lock"
  pt_bopt 9 "Unlock"
  pt_bsep "UTILITIES"
  pt_bopt 10 "Check Config"
  pt_bopt 11 "Recovery"
  pt_bopt 12 "Edit Limit IP"
  pt_bopt 13 "Edit Limit IP All"
  pt_bsep
  pt_bopt 14 "Back to Menu"
  pt_bopt x "Exit"
  pt_line
  pt_line
  echo ""
  pt_choice 14
  case "$REPLY_OPT" in
    1) pt_run add-ssh ;;
    2) pt_run trial-ssh ;;
    3) pt_run delete-ssh ;;
    4) pt_run renew-ssh ;;
    5) do_password ;;
    6) pt_run cek-ssh ;;
    7) pt_run list-ssh ;;
    8) do_lock ;;
    9) do_unlock ;;
    10) pt_run config-ssh ;;
    11) pt_run recovery-ssh ;;
    12) do_limitip ;;
    13) do_limitip_all ;;
    14) pt_back ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
