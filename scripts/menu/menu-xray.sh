#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Xray account menu, one per protocol
#              (menu-xray vmess|vless|trojan), laid out as Potato
#              Tunneling's
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/xray.sh

require_root
db_init
pt_locale
PROTO="${1:-}"
case "$PROTO" in
  vmess|vless|trojan) ;;
  *) echo "Usage: menu-xray vmess|vless|trojan"; exit 2 ;;
esac
# The menu's and the screens' title: VMESS, VLESS, TROJAN.
NAME="${PROTO^^}"

need_xray() {
  xr_installed && return 0
  acc_screen
  acc_bad "Xray is not installed yet (run: xray-setup install)"
  pt_enter; return 1
}

# The top of this protocol's screens, as Potato Tunneling's: the brand, then
# the protocol over the rule.
top() { acc_screen; acc_title "$NAME"; pt_line; echo ""; }

# ---- account prompts (Potato Tunneling's labels, padded alike) ----
ask_user() {
  local u
  while true; do
    pt_ask " Username         : " u
    if ! valid_username "$u"; then acc_bad "Username: 3-32 letters, numbers or _"; continue; fi
    # Case-insensitive, as Xray compares them ("Alice" and "alice" clash).
    if xr_user_taken "$PROTO" "$u"; then acc_bad "User ${u} Already Exist"; continue; fi
    break
  done
  REPLY_USER="$u"
}

# ask_secret PROMPT [CURRENT]: a UUID (VMess, VLESS) or password (Trojan),
# at most 36 characters, none blank; CURRENT (the account's own) is allowed.
ask_secret() {
  local s
  while true; do
    pt_ask "$1" s
    if (( ${#s} > 36 )) || ! xr_valid_secret "$PROTO" "$s"; then
      if [[ "$PROTO" == trojan ]]; then acc_bad "Password: ${PASSWORD_RULE%%-*}-36 characters: ${PASSWORD_RULE#*: }"
      else acc_bad "UUID: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (lowercase)"; fi
      continue
    fi
    if [[ "$s" != "${2:-}" ]] && xr_secret_taken "$PROTO" "$s"; then acc_bad "That UUID/password is already used"; continue; fi
    break
  done
  REPLY_SECRET="$s"
}

# ask_num PROMPT WHAT: a whole number into REPLY_NUM (0: no limit).
ask_num() {
  while true; do
    pt_ask "$1" REPLY_NUM
    [[ "$REPLY_NUM" =~ ^[0-9]{1,6}$ ]] && { REPLY_NUM=$(( 10#$REPLY_NUM )); return 0; }
    acc_bad "${2}: a number, 0 for No Limit"
  done
}
# ask_days PROMPT: 1-3650 days into REPLY_DAYS.
ask_days() {
  while true; do
    pt_ask "$1" REPLY_DAYS
    valid_days "$REPLY_DAYS" && { REPLY_DAYS=$(( 10#$REPLY_DAYS )); return 0; }
    acc_bad "Days: 1-3650"
  done
}

show_config() {  # USER [trial]
  local s e
  s=$(db_get_field "$PROTO" "$1" secret); e=$(db_get_field "$PROTO" "$1" expired_at)
  xr_print_cli "$PROTO" "$1" "$s" "$e" "${2:-}"
}

# The head of Create and Trial: the protocol between rules (TROJAN one
# column left of the centre there, as on Potato).
form_top() {
  acc_screen
  pt_line
  if [[ "$PROTO" == trojan ]]; then acc_title "$NAME" 17; else acc_title "$NAME"; fi
  pt_line
  echo ""
}

# ---- 1 / 2. Create (2: the operator types the UUID or password) ----
do_create() {
  local custom="${1:-}" exp quota limit
  need_xray || return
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
  if [[ -n "$custom" ]]; then ask_secret " Uuid             : "; else REPLY_SECRET=$(xr_new_secret "$PROTO"); fi
  ask_num " Quota Limit (GB) : " "Quota Limit"; quota="$REPLY_NUM"
  ask_num " Limit (IP)       : " "Limit (IP)"; limit="$REPLY_NUM"
  ask_days " Expired (days)   : "
  exp=$(( $(date +%s) + REPLY_DAYS * 86400 ))
  if ! xr_create_at "$PROTO" "$REPLY_USER" "$REPLY_SECRET" "$limit" "$exp" \
         "ip=${limit} days=${REPLY_DAYS} quota=${quota}GB" "$quota"; then
    acc_say "${ACC_RED}Account not created${NC}"; pt_enter; return
  fi
  tg_send "$(xr_tg_text "$PROTO" "$REPLY_USER" "$REPLY_SECRET" "$exp")"
  show_config "$REPLY_USER"
  pt_enter
}

# ---- 3. Trial: Potato Tunneling makes one at once; here the operator
# gives its time and Limit IP (the time hints of main menu -> SET
# REDUCE/TIME), and the result is Check Config's ----
do_trial() {
  local duration exp u s
  need_xray || return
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
  # "trial" + 5 letters/digits (main menu 8 can put the brand in the name);
  # Trojan logs in by its password alone, so that is always a random one. A
  # name or secret already taken is drawn again.
  for _ in 1 2 3 4 5; do u=$(trial_user); xr_user_taken "$PROTO" "$u" || break; done
  for _ in 1 2 3 4 5; do
    s=$(xr_new_secret "$PROTO")
    xr_secret_taken "$PROTO" "$s" || break
  done
  exp=$(( $(date +%s) + $(duration_to_seconds "$duration") ))
  if ! xr_create_at "$PROTO" "$u" "$s" "$REPLY_NUM" "$exp" "trial ${duration}"; then
    acc_say "${ACC_RED}Trial not created${NC}"; pt_enter; return
  fi
  tg_send "$(xr_tg_text "$PROTO" "$u" "$s" "$exp" trial)"
  show_config "$u" trial
  pt_enter
}

# acc_pick's status: 0 chosen; 1 nothing to list (back to the menu at
# once); else the database could not be read.
picked() { case "$1" in 0) return 0 ;; 1) return 1 ;; *) pt_enter; return 1 ;; esac; }

# ---- 4. Delete (live accounts; an expired one is in Recovery) ----
do_delete() {
  acc_pick "$PROTO" live status top; picked $? || return
  acc_choose "$PICK_USER" delete
  if ! pt_yes " Delete this account? (y/N) : "; then acc_say "Cancelled"; pt_enter; return; fi
  if xr_delete "$PROTO" "$PICK_USER"; then
    tg_send "<b>[ ${NAME} DELETED ]</b>%0AUsername: <code>${PICK_USER}</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Deleted (kept in Recovery)"
  else
    acc_say "${ACC_RED}Delete failed${NC}"
  fi
  pt_enter
}

# ---- 5. Renew/Extend: a new period (the traffic used goes back to 0) ----
do_renew() {
  local new
  acc_pick "$PROTO" live status top; picked $? || return
  acc_choose "$PICK_USER" renew
  ask_days " Day   Extend     :  "
  if new=$(xr_renew "$PROTO" "$PICK_USER" "$REPLY_DAYS") && [[ "$new" =~ ^[0-9]+$ ]]; then
    tg_send "<b>[ ${NAME} RENEWED ]</b>%0AUsername: <code>${PICK_USER}</code>%0ANew expiry: <code>$(xr_exp_disp "$new" trial)</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Renewed ${ACC_GRN}${REPLY_DAYS}${NC} Days"
    echo -e " Expired  :  $(xr_exp_disp "$new" trial)"
  else
    acc_say "${ACC_RED}Renew failed${NC}"
  fi
  pt_enter
}

# ---- 6. Modify UUID (a password for Trojan) ----
do_modify() {
  local cur
  acc_pick "$PROTO" live secret top; picked $? || return
  cur=$(db_get_field "$PROTO" "$PICK_USER" secret)
  acc_choose "$PICK_USER"
  echo " Maximum PASSWORD/UUID 36"
  echo " and"
  echo " PASSWORD/UUID No Blank"
  pt_line
  echo ""
  ask_secret " PASSWORD/UUID : " "$cur"
  if xr_set_secret "$PROTO" "$PICK_USER" "$REPLY_SECRET"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} UUID Changed: hand out the new config"
    pt_kv "Remarks" "$PICK_USER"
    pt_kv "UUID" "$REPLY_SECRET"
  else
    acc_say "${ACC_RED}UUID not changed${NC}"
  fi
  pt_enter
}

# ---- 7. Check Users Login: who connected in the last 5 minutes. USAGE is
# the account's traffic, TOTAL its addresses, LOG its connections ----
do_logins() {
  local win cutoff upto n=0 u nip nlog
  acc_screen
  printf '%13s%s%s\n' "" "$(pt_esc "$ACC_BLU")" "${NAME} USER LOGIN"
  pt_line
  printf '  %s%s\n' "$(pt_esc "$PT_HDR")" "USER          USAGE   TOTAL    LOG"
  pt_line
  if [[ -s "$XR_ACCESS_LOG" ]]; then
    win=$(xr_log_window 300); cutoff="${win%|*}"; upto="${win#*|}"
    while read -r u nip nlog; do
      valid_username "$u" && db_account_exists "$PROTO" "$u" || continue
      printf '  %-14s%-8s%-9s%s\n' "$u" "$(acc_size "$(db_get_field "$PROTO" "$u" used_bytes)")" "${nip} IP" "$nlog"
      n=$(( n + 1 ))
    done < <(tail -n 50000 "$XR_ACCESS_LOG" | awk -v c="$cutoff" -v t="$upto" -v p="@${PROTO}" '
      $3 == "from" && $5 == "accepted" && ($1 " " substr($2, 1, 8)) >= c && ($1 " " substr($2, 1, 8)) <= t {
        ip = $4; sub(/^(tcp|udp):/, "", ip); sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip)
        em = ""; for (i = 6; i <= NF; i++) if ($i == "email:") em = $(i + 1)
        n = length(p)
        if (em != "" && substr(em, length(em) - n + 1) == p) {
          u = substr(em, 1, length(em) - n); log_n[u]++
          if (!((u, ip) in seen)) { seen[u, ip] = 1; ips[u]++ }
        }
      }
      END { for (u in log_n) print u, ips[u], log_n[u] }' | sort)
  fi
  pt_line
  echo -e "      ${PT_HDR}Total Account: ${GREEN}${n} ${PT_HDR}users login${NC}"
  pt_line
  pt_enter
}

# ---- 8. List Users: QUOTA is the traffic used, LIMIT the quota ("UL":
# unlimited), STATUS empty for an open account, LOCKED for a locked one ----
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

# ---- 9 / 10. Lock / Unlock ----
do_lock() {
  acc_pick "$PROTO" live status top; picked $? || return
  if [[ "$(db_get_field "$PROTO" "$PICK_USER" note)" == locked ]]; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} is Locked already"
  elif xr_lock "$PROTO" "$PICK_USER"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Locked"
  else
    acc_say "${ACC_RED}Lock failed${NC}"
  fi
  pt_enter
}

do_unlock() {
  local note
  acc_pick "$PROTO" locked status top; picked $? || return
  note=$(db_get_field "$PROTO" "$PICK_USER" note)
  if xr_unlock "$PROTO" "$PICK_USER"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Unlocked"
    [[ "$note" == quota ]] && acc_bad "Its quota is used up: it locks again unless the quota is raised (15)"
  else
    acc_say "${ACC_RED}Unlock failed${NC}"
  fi
  pt_enter
}

# ---- 11. Check Config ----
do_config() {
  local e
  acc_pick "$PROTO" live status top config; picked $? || return
  echo ""
  e=$(db_get_field "$PROTO" "$PICK_USER" expired_at)
  # The time too when less than a day is left (a trial).
  if [[ "$e" =~ ^[0-9]{1,12}$ ]] && (( 10#$e - $(date +%s) < 86400 )); then show_config "$PICK_USER" trial
  else show_config "$PICK_USER"; fi
  pt_enter
}

# ---- 12. Recovery: expired and deleted accounts ("RECOVERY"). One comes
# back for DAYS from now (its traffic at 0); "deleteallusers" removes them
# all for good ----
# _recover USER DAYS, under the account lock; the new expiry in REC_EXP.
_recover() {
  local user="$1" days="$2" cur now
  # The days count from the old expiry when time was left, else from now.
  cur=$(db_query "SELECT expired_at FROM accounts WHERE protocol='$(sql_escape "$PROTO")' AND username='$(sql_escape "$user")';")
  now=$(date +%s)
  [[ "$cur" =~ ^[0-9]{1,12}$ ]] && (( 10#$cur > now )) || cur=$now
  REC_EXP=$(( 10#$cur + 10#$days * 86400 ))
  _xr_recover "$PROTO" "$user" "$REC_EXP"
}

do_recovery() {
  local rc n
  acc_pick "$PROTO" recover recover top; rc=$?
  if (( rc == 2 )); then
    n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='$(sql_escape "$PROTO")' AND status IN ('expired','deleted');")
    echo ""
    if pt_yes " Delete all ${n:-0} RECOVERY accounts for good? (y/N) : "; then
      if n=$(acc_purge_recovery "$PROTO"); then acc_say "All Users RECOVERY Deleted (${n})"
      else acc_say "${ACC_RED}Could not delete them${NC}"; fi
    else
      acc_say "Cancelled"
    fi
    pt_enter; return
  fi
  picked "$rc" || return
  acc_choose "$PICK_USER" recovery
  ask_days " Day   Extend     :  "
  REC_EXP=""
  if acc_locked _recover "$PICK_USER" "$REPLY_DAYS"; then
    tg_send "<b>[ ${NAME} RECOVERED ]</b>%0AUsername: <code>${PICK_USER}</code>%0ANew expiry: <code>$(xr_exp_disp "$REC_EXP")</code>"
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Recovered ${ACC_GRN}${REPLY_DAYS}${NC} Days"
    echo -e " Expired  :  $(xr_exp_disp "$REC_EXP")"
  else
    acc_say "${ACC_RED}Recovery of ${PICK_USER} failed${NC}"
  fi
  pt_enter
}

# ---- 13 / 14. Limit IP (limit-ip-xray reads it every minute); 0: none ----
do_limitip() {
  acc_pick "$PROTO" live ip top; picked $? || return
  acc_screen
  acc_hand "$PICK_USER"
  echo ""
  pt_line
  echo ""
  ask_num " Limit (IP) : " "Limit (IP)"
  if xr_set_limitip "$PROTO" "$PICK_USER" "$REPLY_NUM"; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Limit (IP) : ${ACC_GRN}${REPLY_NUM}${NC}"
  else
    acc_say "${ACC_RED}Limit IP not changed${NC}"
  fi
  pt_enter
}

# all_top KIND: the list of an "All" screen, false when there is none.
all_top() {
  top
  acc_rows "$PROTO" live || { err "Could not read the account database."; pt_enter; return 1; }
  (( ${#ACC_U[@]} > 0 )) || { acc_none; return 1; }
  acc_table "$1"
  echo ""
  echo "   Press CTRL+C for CANCEL"
  echo ""
}

do_limitip_all() {
  all_top ip || return
  ask_num " Limit (IP) : " "Limit (IP)"
  if xr_set_limitip "$PROTO" "*" "$REPLY_NUM"; then
    acc_say "All Users Limit (IP) : ${ACC_GRN}${REPLY_NUM}${NC}"
  else
    acc_say "${ACC_RED}Limit IP not changed${NC}"
  fi
  pt_enter
}

# ---- 15 / 16. Limit Bandwidth: the quota in GB (0: unlimited); quota-xray
# counts it every minute and locks the account at the quota. A higher one
# lifts that lock ----
do_quota() {
  acc_pick "$PROTO" live quota top; picked $? || return
  acc_screen
  acc_hand "$PICK_USER"
  echo ""
  pt_line
  echo ""
  ask_num " Quota Limit (GB)            : " "Quota Limit"
  if xr_set_quota "$PROTO" "$PICK_USER" "$REPLY_NUM" no; then
    acc_say "User ${PT_HDR}${PICK_USER}${NC} Quota Limit : ${ACC_GRN}$(acc_quota_disp $(( REPLY_NUM * XR_GB )))${NC}"
  else
    acc_say "${ACC_RED}Quota not changed${NC}"
  fi
  pt_enter
}

do_quota_all() {
  all_top quota || return
  ask_num " Quota Limit (GB)            : " "Quota Limit"
  if xr_set_quota "$PROTO" "*" "$REPLY_NUM" no; then
    acc_say "All Users Quota Limit : ${ACC_GRN}$(acc_quota_disp $(( REPLY_NUM * XR_GB )))${NC}"
  else
    acc_say "${ACC_RED}Quota not changed${NC}"
  fi
  pt_enter
}

proto_menu() {
  local left=""
  # Potato's TROJAN title sits one column left of the centre.
  [[ "$PROTO" == trojan ]] && left=16
  while true; do
    # Cleared twice, as Potato does.
    clear
    pt_mscreen "$NAME" "$left"
    pt_btop
    pt_bopt 1 "Create"
    pt_bopt 2 "Create [Custom UUID]"
    pt_bopt 3 "Trial"
    pt_bopt 4 "Delete"
    pt_bopt 5 "Renew/Extend"
    pt_bopt 6 "Modify UUID"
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
    pt_bopt x "Exit"
    pt_line
    pt_line
    echo ""
    pt_choice 17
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
      14) do_limitip_all ;;
      15) do_quota ;;
      16) do_quota_all ;;
      17) pt_back ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# Once: the loops below do not stack processes.
menu_depth_guard || exit 0
pt_menu_start
proto_menu
