#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: List SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

db_init
pt_locale

# Potato Tunneling's list: SSH has no quota, so QUOTA and LIMIT are 0;
# STATUS is empty for an open account and LOCKED for a locked one.
acc_screen
pt_eq
printf '  %s%s\n' "$(pt_esc "$PT_HDR")" "USERNAME           EXP DATE    QUOTA   LIMIT  STATUS"
pt_eq
total=0
if acc_rows ssh live; then
  for i in "${!ACC_U[@]}"; do
    st=""; [[ "${ACC_S[i]}" == suspended ]] && st="LOCKED"
    printf '  %-18s%-13s%-8s' "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "0"
    if [[ -n "$st" ]]; then printf '%-7s%s\n' "0" "$st"; else printf '%-10s\n' "0"; fi
    total=$((total + 1))
  done
else
  err "Could not read the account database."
fi
pt_eq
pt_total "$total"
pt_eq
echo ""
pt_enter
exit 0
