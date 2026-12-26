#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Xray routing (FEATURES 12-14): edit a protocol's
#              outbounds.json or rules.json, show the routing identity
#              of each protocol (menu-routing outbounds|rules|check)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Each protocol's Xray reads its own folder (xr_dir): <protocol>.json is built
# by the panel (never edited here); outbounds.json and rules.json are the
# operator's. The panel keeps its own rules (ruleTag "vpnauto-*") first in
# rules.json and puts them back on every sync; everything else written here
# is kept. The copy kept for a rollback lives in ${AS_ETC}/xray-routing/,
# not next to the file (Xray reads only the three files it is given, but an
# older unit read every *.json of the folder).
# ========================================================
. /usr/sbin/vpnauto/lib/xray.sh

require_root
pt_locale
MODE="${1:-}"
case "$MODE" in
  outbounds) FILE="outbounds.json"; TITLE="OutBounds" ;;
  rules)     FILE="rules.json";     TITLE="Rules" ;;
  check)     FILE="" ;;
  *) echo "Usage: menu-routing outbounds|rules|check"; exit 2 ;;
esac
SAVE_DIR="${AS_ETC}/xray-routing"

need_xray() {
  xr_installed && [[ -d "$(xr_dir vmess)" ]] && return 0
  pt_screen
  echo ""
  warn "Xray is not installed yet (run: xray-setup install)."
  pt_enter; return 1
}

editor() {
  if command -v nano >/dev/null 2>&1; then nano "$1"
  elif command -v vi >/dev/null 2>&1; then vi "$1"
  else err "No editor found (nano or vi)."; return 1; fi
}

# Install SRC as PROTO's FILE: owned like the files the panel writes
# (root:xray 640), replaced by a rename.
put() {
  local dst; dst="$(xr_dir "$2")/${FILE}"
  install -m 640 -o root -g xray "$1" "${dst}.new.$$" 2>/dev/null || install -m 640 "$1" "${dst}.new.$$" || return 1
  mv -f "${dst}.new.$$" "$dst"
}

# Under the account lock, as xr_sync rewrites these files: save the live
# file, install the edited one (with the panel's vpnauto-* rules in place),
# check the folder with Xray. CHECK_OUT holds Xray's complaint.
apply() {
  local proto="$1" work="$2" live norm
  live="$(xr_dir "$proto")/${FILE}"
  norm=$(mktemp "${SAVE_DIR}/.norm.XXXXXX") || return 1
  if ! xr_routing_file "$proto" "$FILE" "$work" >"$norm" || [[ ! -s "$norm" ]]; then
    rm -f "$norm"; CHECK_OUT="could not build ${FILE} from the edited file"; return 1
  fi
  if [[ -f "$live" ]]; then cp -f "$live" "${SAVE_DIR}/${proto}-${FILE}.prev" || { rm -f "$norm"; return 1; }
  else rm -f "${SAVE_DIR}/${proto}-${FILE}.prev"; fi
  put "$norm" "$proto" || { rm -f "$norm"; CHECK_OUT="could not write ${live}"; return 1; }
  rm -f "$norm"
  CHECK_OUT=$(xr_routing_check "$proto") && return 0
  return 2
}

restore_prev() {
  local proto="$1" prev="${SAVE_DIR}/${1}-${FILE}.prev"
  if [[ -f "$prev" ]]; then put "$prev" "$proto"
  else rm -f "$(xr_dir "$proto")/${FILE}"; fi
}

edit_one() {
  local proto="$1" live work rc
  live="$(xr_dir "$proto")/${FILE}"
  mkdir -p "$SAVE_DIR" && chmod 700 "$SAVE_DIR"
  work="${SAVE_DIR}/${proto}-${FILE}.edit"
  if [[ -s "$live" ]]; then jq . "$live" >"$work" 2>/dev/null || cp -f "$live" "$work"
  else xr_routing_file "$proto" "$FILE" "" default >"$work"; fi
  cp -f "$work" "${work}.orig"
  while true; do
    editor "$work" || { rm -f "$work" "${work}.orig"; pt_enter; return; }
    if cmp -s "$work" "${work}.orig"; then
      info "No change: ${proto} ${FILE} left as it is."
      rm -f "$work" "${work}.orig"; pt_enter; return
    fi
    # Exactly one object: "{..}{..}" (two pasted objects) passes a plain
    # type check but cannot be merged.
    if ! CHECK_OUT=$(jq -e -s 'length == 1 and (.[0] | type == "object")' "$work" 2>&1 >/dev/null); then
      err "Not a JSON object${CHECK_OUT:+: ${CHECK_OUT}}"
      pt_yes " Edit it again? (y/N, N = discard the change): " && continue
      rm -f "$work" "${work}.orig"; info "Change discarded."; pt_enter; return
    fi
    break
  done
  acc_lock || { err "Another account change is running; try again."; pt_enter; return; }
  apply "$proto" "$work"; rc=$?
  acc_unlock
  if (( rc == 0 )); then
    ok "${proto} ${FILE} saved; Xray accepts the folder."
    rm -f "$work" "${work}.orig"
    echo " Rules tagged vpnauto-* are the panel's own and stay first."
    if pt_yes " Restart ${proto} now? (y/N): "; then
      if xr_restart "$proto"; then ok "$(xr_unit "$proto") restarted."
      else err "$(xr_unit "$proto") did not start: journalctl -u $(xr_unit "$proto")"; fi
    else
      info "Saved; ${proto} uses it at its next restart."
    fi
  else
    err "Xray does not accept ${proto} with this ${FILE}:"
    printf '%s\n' "$CHECK_OUT" | sed 's/^/   /'
    mv -f "$work" "${SAVE_DIR}/${proto}-${FILE}.rejected"; rm -f "${work}.orig"
    # rc 1: apply stopped before the live file was touched; there is nothing
    # to put back (and no .prev of this edit: restore_prev would delete it).
    # rc 2: the refused file is live. Xray still runs the old one from
    # memory, but would not start with it (next reboot or restart), so
    # the previous file goes back unless the operator insists (default N).
    if (( rc == 1 )); then
      info "The live ${FILE} was not changed."
    elif pt_yes " Keep the refused ${FILE} anyway? (y/N, N = put the previous back): "; then
      warn "Kept. ${proto} will not start with it; until it is fixed, the next account change runs ${proto} with the panel's defaults."
    elif acc_lock; then
      if restore_prev "$proto"; then ok "Previous ${FILE} back in place."; else err "Could not put it back."; fi
      acc_unlock
    else
      err "Another account change is running; the refused file stays. Edit it again or restore ${SAVE_DIR}/${proto}-${FILE}.prev"
    fi
    echo " Your edit is kept in ${SAVE_DIR}/${proto}-${FILE}.rejected"
  fi
  pt_enter
}

# FEATURES 14, Check Config Routing: each protocol's routing identity
# (xr_routing_ident), what another server enters to route through this one.
# The file is read, never sourced.
show_ident() {
  local p f k v PROTOCOL HOST UUID PATH_
  clear; echo ""; pt_brand; echo ""
  for p in vmess vless trojan; do
    PROTOCOL="${p^^}"; HOST="-"; UUID="-"; PATH_="-"
    if f=$(xr_routing_ident "$p") && [[ -r "$f" ]]; then
      while IFS='=' read -r k v; do
        v="${v#\"}"; v="${v%\"}"
        [[ -n "$v" ]] || continue
        case "$k" in
          PROTOCOL) PROTOCOL="$v" ;; HOST) HOST="$v" ;; UUID) UUID="$v" ;; PATH_) PATH_="$v" ;;
        esac
      done <"$f"
    fi
    printf ' PROTOCOL : %b%s%b\n' "$BLUE" "$PROTOCOL" "$NC"
    printf ' HOST     : %b%s%b\n' '\033[32m' "$HOST" "$NC"
    printf ' UUID     : %b%s%b\n' "$PT_HDR" "$UUID" "$NC"
    printf ' PATH     : %b%s%b\n' "$PT_LIC" "$PATH_" "$NC"
    pt_line
  done
  echo ""
  printf '%4s.) %s\n' 1 "Back" x "Exit"
  echo ""
  pt_line
  pt_ask " Select From Options [1 or x] : " REPLY_OPT 1
  pt_opt_clean 1
}

need_xray || exit 0
menu_depth_guard || exit 0
pt_menu_start
if [[ "$MODE" == check ]]; then
  while true; do
    show_ident
    case "$REPLY_OPT" in
      1) pt_back menu-features ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
fi

# FEATURES 12 / 13: pick the protocol whose file to edit.
while true; do
  clear; echo ""; pt_brand; echo ""
  pt_bhead "$TITLE"
  echo ""
  pt_bopt 1 "VMESS"
  pt_bopt 2 "VLESS"
  pt_bopt 3 "TROJAN"
  pt_bopt 4 "Back to Menu"
  pt_bopt x "Exit"
  pt_bbot
  pt_choice 4
  case "$REPLY_OPT" in
    1) edit_one vmess ;;
    2) edit_one vless ;;
    3) edit_one trojan ;;
    4) pt_back menu-features ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
