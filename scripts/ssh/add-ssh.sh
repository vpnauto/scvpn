#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Create SSH account (SQLite-backed)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

require_root
db_init
pt_locale

# Potato Tunneling's screen: its hints, then Username, Password, Limit (IP)
# and the expiry (labels padded alike).
acc_screen
echo -e " Just input a number for ${ACC_GRN}Limit IP${NC}"
echo ""
echo -e " ${PT_HDR}0${NC} for No Limit"
echo ""
echo " Press CTRL+C for CANCEL"
pt_line
echo ""

# Every prompt ends the script on end-of-file (pt_ask): an empty answer
# must not loop.
while true; do
  pt_ask " Username      : " user
  if ! valid_username "$user"; then acc_bad "Username: 3-32 letters, numbers or _"; continue; fi
  if [[ "$user" =~ ^[0-9]+$ ]]; then acc_bad "Username: not digits only (add a letter or _)"; continue; fi
  if acc_reserved_name "$user"; then acc_bad "User ${user} is reserved for the system"; continue; fi
  if db_account_exists "ssh" "$user" || id "$user" &>/dev/null; then acc_bad "User ${user} Already Exist"; continue; fi
  break
done

while true; do
  pt_ask " Password      : " pass
  valid_password "$pass" && break
  acc_bad "Password: ${PASSWORD_RULE}"
done

while true; do
  pt_ask " Limit (IP)    : " limit_ip
  [[ "$limit_ip" =~ ^[0-9]{1,6}$ ]] && break
  acc_bad "Limit (IP): a number, 0 for No Limit"
done

while true; do
  pt_ask " Expired (days): " days
  valid_days "$days" && break
  acc_bad "Expired: 1-3650 days"
done

if ! acc_ssh_create "$user" "$pass" "$limit_ip" "$days"; then
  acc_say "${ACC_RED}Failed to create the account${NC}"; pt_enter; exit 1
fi

exp_epoch=$(db_get_field "ssh" "$user" "expired_at")
tg_send "$(ssh_tg_text "$user" "$pass" "$exp_epoch")"
ssh_print_cli "$user" "$pass" "$exp_epoch"
pt_enter
exit 0
