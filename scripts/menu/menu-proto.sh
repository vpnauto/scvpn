#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Account menu of ZiVPN (menu-proto zivpn), laid out as the
#              Xray menus
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/proto.sh

require_root
db_init
pt_locale
PROTO="${1:-}"
np_proto_ok "$PROTO" || { echo "Usage: menu-proto zivpn"; exit 2; }
np_load "$PROTO"
NAME=$(np_label "$PROTO" | tr '[:lower:]' '[:upper:]')
SETUP=$(np_setup_cmd "$PROTO")

need_it() {
  np_installed "$PROTO" && return 0
  acc_screen
  acc_bad "$(np_label "$PROTO") is not installed yet (menu option 18, or: ${SETUP} install)"
  pt_enter; return 1
}

top() { acc_screen; acc_title "$NAME"; pt_line; echo ""; }
picked() { case "$1" in 0) return 0 ;; 1) return 1 ;; *) pt_enter; return 1 ;; esac; }

ask_user() {
  local u
  while true; do
    pt_ask " Username         : " u
    if ! np_valid_user "$PROTO" "$u"; then
      acc_bad "Username: 3-32 letters, numbers or _"; continue
    fi
    if np_user_taken "$PROTO" "$u"; then acc_bad "User ${u} Already Exist"; continue; fi
    break
  done
  REPLY_USER="$u"
}

# ask_secret PROMPT [CURRENT]
ask_secret() {
  local s
  while true; do
    pt_ask "$1" s
    if ! np_valid_secret "$PROTO" "$s"; then acc_bad "Password: $(np_call "$PROTO" secret_rule)"; continue; fi
    if [[ "$s" != "${2:-}" ]] && np_secret_taken "$PROTO" "$s"; then acc_bad "That password is already used"; continue; fi
    break
  done
  REPLY_SECRET="$s"
}

ask_num() {
  while true; do
    pt_ask "$1" REPLY_NUM
    [[ "$REPLY_NUM" =~ ^[0-9]{1,6}$ ]] && { REPLY_NUM=$(( 10#$REPLY_NUM )); return 0; }
    acc_bad "${2}: a number, 0 for No Limit"
  done
}
ask_days() {
  while true; do
    pt_ask "$1" REPLY_DAYS
    valid_days "$REPLY_DAYS" && { REPLY_DAYS=$(( 10#$REPLY_DAYS )); return 0; }
    acc_bad "Days: 1-3650"
  done
}

# A new password: random, never one another account has (ZiVPN).
new_secret() {
  local s
  for _ in 1 2 3 4 5; do s=$(np_new_secret "$PROTO"); np_secret_taken "$PROTO" "$s" || break; done
  echo "$s"
}

form_top() { acc_screen; pt_line; acc_title "$NAME"; pt_line; echo ""; }

do_create() {
  local custom="${1:-}" exp quota limit
  need_it || return
  form_top
  echo " Don't use special characters and uppercase!"
  echo ""
  echo " Just input a number for-"
  echo -e "  ${ACC_GRN}Quota Limit${NC}"
  echo -e "  ${ACC_GRN}Limit IP${NC}"
  echo " Format GB"
  echo ""
  echo -e " ${PT_HDR}0${NC} for Unlimited"
  echo -e " ${PT_HDR}0${NC} for No Limit"
  echo ""
  echo " Press CTRL+C for CANCEL"
  pt_line
  echo ""
  ask_user
  if [[ -n "$custom" ]]; then ask_secret " Password         : "; else REPLY_SECRET=$(new_secret); fi
  ask_num " Quota Limit (GB) : " "Quota Limit"; quota="$REPLY_NUM"
  ask_num " Limit (IP)       : " "Limit (IP)"; limit="$REPLY_NUM"
  ask_days " Expired (days)   : "
  exp=$(( $(date +%s) + REPLY_DAYS * 86400 ))
  if ! np_create_at "$PROTO" "$REPLY_USER" "$REPLY_SECRET" "$limit" "$exp" \
         "ip=${limit} days=${REPLY_DAYS} quota=${quota}GB" "$quota"; then
    acc_say "${ACC_RED}Account not created${NC}"; pt_enter; return
  fi
  tg_send "$(np_tg_text "$PROTO" "$REPLY_USER" "${NAME} ACCOUNT")"
  np_print_cli "$PROTO" "$REPLY_USER"
  pt_enter
}

do_trial() {
  local duration exp u s
  need_it || return
  form_top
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
  while true; do
    pt_ask " Trial Time       : " duration
    duration="${duration//[[:space:]]/}"; duration="${duration,,}"
    valid_duration "$duration" && break
    acc_bad "Format : 60m, 2h or 1d"
  done
  ask_num " Limit (IP)       : " "Limit (IP)"
  for _ in 1 2 3 4 5; do u=$(trial_user); { np_valid_user "$PROTO" "$u" && ! np_user_taken "$PROTO" "$u"; } && break; done
  s=$(new_secret)
  exp=$(( $(date +%s) + $(duration_to_seconds "$duration") ))
  if ! np_create_at "$PROTO" "$u" "$s" "$REPLY_NUM" "$exp" "trial ${duration}"; then
    acc_say "${ACC_RED}Trial not created${NC}"; pt_enter; return
  fi
  tg_send "$(np_tg_text "$PROTO" "$u" "${NAME} TRIAL")"
  np_print_cli "$PROTO" "$u" trial
  pt_enter
}

do_delete() {
  acc_pick "$PROTO" live status top; picked $? || return
  acc_choose "$PICK_USER" delete
  if ! pt_yes " Delete this account? (y/N) : "; then acc_say "Cancelled"; pt_enter; return; fi
  if np_delete "$PROTO" "$PICK_USER"; then
    tg_send "<b>[ ${NAME} DELETED ]</b>%0AUsername: <code>${PICK_USER}</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Deleted (kept in Recovery)"
  else
    acc_say "${ACC_RED}Delete failed${NC}"
  fi
  pt_enter
}

do_renew() {
  local new
  acc_pick "$PROTO" live status top; picked $? || return
  acc_choose "$PICK_USER" renew
  ask_days " Day   Extend     :  "
  if new=$(np_renew "$PROTO" "$PICK_USER" "$REPLY_DAYS") && [[ "$new" =~ ^[0-9]+$ ]]; then
    tg_send "<b>[ ${NAME} RENEWED ]</b>%0AUsername: <code>${PICK_USER}</code>%0ANew expiry: <code>$(np_exp_disp "$new" trial)</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Renewed ${ACC_GRN}${REPLY_DAYS}${NC} Days"
    echo -e " Expired  :  $(np_exp_disp "$new" trial)"
  else
    acc_say "${ACC_RED}Renew failed${NC}"
  fi
  pt_enter
}

# 6. A new password.
do_modify() {
  local cur
  acc_pick "$PROTO" live secret top; picked $? || return
  acc_choose "$PICK_USER"
  cur=$(db_get_field "$PROTO" "$PICK_USER" secret)
  ask_secret " Password : " "$cur"
  if np_set_secret "$PROTO" "$PICK_USER" "$REPLY_SECRET"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Password Changed"
    pt_kv "Password" "$REPLY_SECRET"
  else
    acc_say "${ACC_RED}Password not changed${NC}"
  fi
  pt_enter
}

do_logins() {
  local n=0 u cnt
  acc_screen
  printf '%13s%s%s\n' "" "$(pt_esc "$ACC_BLU")" "${NAME} USER LOGIN"
  pt_line
  printf '  %s%s\n' "$(pt_esc "$PT_HDR")" "USER          USAGE   TOTAL"
  pt_line
  while read -r cnt u; do
    [[ -n "$u" ]] || continue
    printf '  %-14s%-8s%s\n' "$u" "$(acc_size "$(db_get_field "$PROTO" "$u" used_bytes)")" "${cnt} IP"
    n=$(( n + 1 ))
  done < <(np_call "$PROTO" online 2>/dev/null | awk -F'\t' '{print $1 "\t" $3}' | sort -u | cut -f1 | sort | uniq -c)
  pt_line
  echo -e "      ${PT_HDR}Total Account: ${GREEN}${n} ${PT_HDR}users login${NC}"
  pt_line
  pt_enter
}

do_list() {
  local i n=0
  acc_screen
  pt_eq
  echo ""
  printf '%19s%s%s\n' "" "$(pt_esc "$ACC_BLU")" "ACCOUNTS ${NAME}"
  pt_eq
  printf '  %s%s\n' "$(pt_esc "$PT_HDR")" "USERNAME           EXP DATE    QUOTA   LIMIT  STATUS"
  pt_eq
  if acc_rows "$PROTO" live; then
    for i in "${!ACC_U[@]}"; do
      printf '  %-18s%-13s%-8s' "${ACC_U[i]}" "$(pt_date "${ACC_E[i]}")" "$(acc_size "${ACC_T[i]}")"
      if [[ "${ACC_S[i]}" == suspended ]]; then printf '%-7s%s\n' "$(acc_quota_disp "${ACC_Q[i]}")" "LOCKED"
      else printf '%-10s\n' "$(acc_quota_disp "${ACC_Q[i]}")"; fi
      n=$(( n + 1 ))
    done
  else
    err "Could not read the account database."
  fi
  pt_eq
  pt_total "$n"
  pt_eq
  echo ""
  pt_enter
}

do_lock() {
  acc_pick "$PROTO" live status top; picked $? || return
  if [[ "$(db_get_field "$PROTO" "$PICK_USER" note)" == locked ]]; then acc_say "User ${PT_HDR}${PICK_USER}${NC} is Locked already"
  elif np_lock "$PROTO" "$PICK_USER"; then acc_say "User ${PT_HDR}${PICK_USER}${NC} Locked"
  else acc_say "${ACC_RED}Lock failed${NC}"; fi
  pt_enter
}

do_unlock() {
  local note
  acc_pick "$PROTO" locked status top; picked $? || return
  note=$(db_get_field "$PROTO" "$PICK_USER" note)
  if np_unlock "$PROTO" "$PICK_USER"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Unlocked"
    [[ "$note" == quota ]] && acc_bad "Its quota is used up: it locks again unless the quota is raised (15)"
  else
    acc_say "${ACC_RED}Unlock failed${NC}"
  fi
  pt_enter
}

do_config() {
  local e
  acc_pick "$PROTO" live status top config; picked $? || return
  e=$(db_get_field "$PROTO" "$PICK_USER" expired_at)
  if [[ "$e" =~ ^[0-9]{1,12}$ ]] && (( 10#$e - $(date +%s) < 86400 )); then np_print_cli "$PROTO" "$PICK_USER" trial
  else np_print_cli "$PROTO" "$PICK_USER"; fi
  pt_enter
}

do_recovery() {
  local rc n cur now exp
  acc_pick "$PROTO" recover recover top; rc=$?
  if (( rc == 2 )); then
    n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$PROTO")' AND status IN ('expired','deleted');")
    echo ""
    if pt_yes " Delete all ${n:-0} RECOVERY accounts for good? (y/N) : "; then
      if n=$(np_purge "$PROTO"); then acc_say "All Users RECOVERY Deleted (${n})"
      else acc_say "${ACC_RED}Could not delete them${NC}"; fi
    else
      acc_say "Cancelled"
    fi
    pt_enter; return
  fi
  picked "$rc" || return
  acc_choose "$PICK_USER" recovery
  ask_days " Day   Extend     :  "
  cur=$(db_query "SELECT expired_at FROM accounts WHERE protocol='$(sql_escape "$PROTO")' AND username='$(sql_escape "$PICK_USER")';")
  now=$(date +%s)
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] && (( 10#$cur > now )) || cur=$now
  exp=$(( 10#$cur + REPLY_DAYS * 86400 ))
  if np_recover "$PROTO" "$PICK_USER" "$exp"; then
    tg_send "<b>[ ${NAME} RECOVERED ]</b>%0AUsername: <code>${PICK_USER}</code>%0ANew expiry: <code>$(np_exp_disp "$exp")</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Recovered ${ACC_GRN}${REPLY_DAYS}${NC} Days"
    echo -e " Expired  :  $(np_exp_disp "$exp")"
  else
    acc_say "${ACC_RED}Recovery of ${PICK_USER} failed${NC}"
  fi
  pt_enter
}

do_limitip() {
  local all="${1:-}" who
  if [[ -n "$all" ]]; then all_top ip || return; who="*"
  else acc_pick "$PROTO" live ip top; picked $? || return; who="$PICK_USER"; acc_screen; acc_hand "$PICK_USER"; echo ""; pt_line; echo ""; fi
  ask_num " Limit (IP) : " "Limit (IP)"
  if np_set_limitip "$PROTO" "$who" "$REPLY_NUM"; then
    acc_say "$([[ "$who" == "*" ]] && echo "All Users" || echo "User ${PT_HDR}${who}${NC}") Limit (IP) : ${ACC_GRN}${REPLY_NUM}${NC}"
  else
    acc_say "${ACC_RED}Limit IP not changed${NC}"
  fi
  pt_enter
}

all_top() {
  top
  acc_rows "$PROTO" live || { err "Could not read the account database."; pt_enter; return 1; }
  (( ${#ACC_U[@]} > 0 )) || { acc_none; return 1; }
  acc_table "$1"
  echo ""
  echo "   Press CTRL+C for CANCEL"
  echo ""
}

do_quota() {
  local all="${1:-}" who
  if [[ -n "$all" ]]; then all_top quota || return; who="*"
  else acc_pick "$PROTO" live quota top; picked $? || return; who="$PICK_USER"; acc_screen; acc_hand "$PICK_USER"; echo ""; pt_line; echo ""; fi
  [[ "$PROTO" == zivpn ]] && acc_bad "ZiVPN reports no traffic: the quota is kept but not enforced"
  ask_num " Quota Limit (GB)            : " "Quota Limit"
  if np_set_quota "$PROTO" "$who" "$REPLY_NUM" no; then
    acc_say "$([[ "$who" == "*" ]] && echo "All Users" || echo "User ${PT_HDR}${who}${NC}") Quota Limit : ${ACC_GRN}$(acc_quota_disp $(( REPLY_NUM * NP_GB )))${NC}"
  else
    acc_say "${ACC_RED}Quota not changed${NC}"
  fi
  pt_enter
}

# 18. Install / repair, status, port, uninstall of the server itself.
do_server() {
  local a
  acc_screen
  acc_title "${NAME} SERVER"
  pt_line
  "$SETUP" status
  echo ""
  echo "  1) Install / Repair"
  case "$PROTO" in
    zivpn) echo "  2) Include ZIVPN to SSH : $(zv_include_ssh && echo ON || echo OFF)" ;;
  esac
  echo "  3) Uninstall (accounts kept)"
  echo "  0) Back"
  pt_line
  pt_ask " Select : " a
  case "$a" in
    1) "$SETUP" install ;;
    2) case "$PROTO" in
         zivpn)
           if zv_include_ssh; then
             pt_yes " Turn OFF Include ZIVPN to SSH? (y/N) : " && "$SETUP" include-ssh off
           else
             echo " Each SSH account's USERNAME becomes a ZiVPN password, as on Potato (quota"
             echo " and Limit IP of SSH do not apply there; ZiVPN restarts when SSH accounts change)."
             pt_yes " Turn ON Include ZIVPN to SSH? (y/N) : " && "$SETUP" include-ssh on
           fi ;;
         *) return ;;
       esac ;;
    3) pt_yes " Uninstall $(np_label "$PROTO")? (y/N) : " && "$SETUP" uninstall ;;
    *) return ;;
  esac
  pt_enter
}

proto_menu() {
  while true; do
    clear
    pt_mscreen "$NAME"
    pt_btop
    pt_bopt 1 "Create"
    pt_bopt 2 "Create [Custom Password]"
    pt_bopt 3 "Trial"
    pt_bopt 4 "Delete"
    pt_bopt 5 "Renew/Extend"
    pt_bopt 6 "Modify Password"
    pt_bopt 7 "Check Users Login"
    pt_bopt 8 "List Users"
    pt_bsep "LOCK & UNLOCK" 14
    pt_bopt 9 "Lock"
    pt_bopt 10 "Unlock"
    pt_bsep "UTILITIES"
    pt_bopt 11 "Check Config"
    pt_bopt 12 "Recovery"
    pt_bopt 13 "Edit Limit IP"
    pt_bopt 14 "Edit Limit IP All"
    pt_bopt 15 "Edit Limit Bandwidth"
    pt_bopt 16 "Edit Limit All Bandwidth"
    pt_bopt 17 "Back to Menu"
    pt_bopt 18 "Server: Install/Status/Port"
    pt_bopt x "Exit"
    pt_line
    pt_line
    echo ""
    pt_choice 18
    case "$REPLY_OPT" in
      1) do_create ;;
      2) do_create custom ;;
      3) do_trial ;;
      4) do_delete ;;
      5) do_renew ;;
      6) do_modify ;;
      7) do_logins ;;
      8) do_list ;;
      9) do_lock ;;
      10) do_unlock ;;
      11) do_config ;;
      12) do_recovery ;;
      13) do_limitip ;;
      14) do_limitip all ;;
      15) do_quota ;;
      16) do_quota all ;;
      17) pt_back ;;
      18) do_server ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

menu_depth_guard || exit 0
pt_menu_start
proto_menu
