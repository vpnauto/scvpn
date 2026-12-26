#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Limit Speed VPS (FEATURES 25): cap the VPS total
#              bandwidth with tc htb (ingress + egress) on eth0,
#              200/300 Mbps, a custom value, or unlimited (off).
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: menu-limitspeed           the screen (FEATURES 25)
#        menu-limitspeed --on 300  apply a 300 Mbit cap (same as option 2)
#        menu-limitspeed --off     remove the cap (unlimited, option 4)
#        menu-limitspeed --status  ON or OFF, with the current cap
#
# The cap is kept in /usr/sbin/vpnauto/limitspeed.conf ("300mbit").
# vpnauto-limitspeed.service reapplies it at every boot.
# Unlimited deletes the tc root qdisc from eth0, the kernel's own
# fq queue takes over again, and clears the state file.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; }

IFACE="eth0"
STATE="/usr/sbin/vpnauto/limitspeed.conf"

ls_state() { [[ -f "$STATE" ]] && cat "$STATE" 2>/dev/null; }
ls_is_on() { [[ -n "$(ls_state)" ]]; }
ls_on()    { tc qdisc show dev "$IFACE" 2>/dev/null | grep -q "htb 8001:"; }

# ls_apply RATE: put an htb root qdisc on eth0 and a matching ingress
# ifb htb. RATE is a tc rate, e.g. "300mbit".
ls_apply() {
  local rate="$1"
  # Egress: htb 8001 on eth0.
  tc qdisc replace dev "$IFACE" root handle 8001: htb default 30
  tc class replace dev "$IFACE" parent 8001: classid 8001:30 htb rate "$rate" ceil "$rate" burst 256k cburst 256k
  # Ingress: ifb0 mirrors eth0, its own htb caps what the VPS receives.
  modprobe ifb 2>/dev/null || true
  # modprobe ifb does not create the device on every kernel (trixie's
  # does not): ip link add does, and fails harmlessly when it exists.
  ip link add ifb0 type ifb 2>/dev/null || true
  ip link set dev ifb0 up 2>/dev/null || true
  tc qdisc replace dev "$IFACE" handle ffff: ingress
  tc filter replace dev "$IFACE" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb0
  tc qdisc replace dev ifb0 root handle 8002: htb default 30
  tc class replace dev ifb0 parent 8002: classid 8002:30 htb rate "$rate" ceil "$rate" burst 256k cburst 256k
  echo "$rate" > "$STATE"
}

# ls_off: unlimited. Delete the qdiscs and the state.
ls_off() {
  tc qdisc del dev "$IFACE" root 2>/dev/null
  tc qdisc del dev "$IFACE" ingress 2>/dev/null
  tc qdisc del dev ifb0 root 2>/dev/null
  ip link set dev ifb0 down 2>/dev/null
  rm -f "$STATE"
}

ls_status() {
  if ls_is_on; then
    echo "Limit Speed: ON ($(ls_state))"
  else
    echo "Limit Speed: OFF (unlimited)"
  fi
}

case "${1:-}" in
  --on)
    [[ -n "$2" ]] || { err "Usage: menu-limitspeed --on <mbit>"; exit 1; }
    ls_apply "$2"mbit && ok "Limit Speed ON: $2 Mbit on $IFACE."
    exit 0 ;;
  --restore)
    ls_is_on && ls_apply $(ls_state) 2>/dev/null
    exit 0 ;;
  --off)
    ls_off && ok "Limit Speed OFF: unlimited."
    exit 0 ;;
  --status)
    ls_status
    exit 0 ;;
esac

# ---- The screen (FEATURES 25) ----
ls_screen() {
  local state
  pt_menu_start
  while true; do
    if ls_is_on; then
      state="\033[32m$(ls_state)\033[0m"
    else
      state="\033[31mUNLIMITED\033[0m"
    fi
    pt_screen
    echo ""
    echo -e "             Limit Speed VPS : ${state}"
    echo ""
    pt_line
    echo ""
    printf '    %s.) %s\n' 1 "Limit 200 Mbps" 2 "Limit 300 Mbps" \
            3 "Custom Speed (Mbps)" 4 "Unlimited (OFF)" 5 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_choice 5
    case "$REPLY_OPT" in
      1) echo ""
         if ls_apply 200mbit; then
           ok "Limit Speed ON: 200 Mbit on $IFACE."
         else
           err "Limit Speed not applied."
         fi ;;
      2) echo ""
         if ls_apply 300mbit; then
           ok "Limit Speed ON: 300 Mbit on $IFACE."
         else
           err "Limit Speed not applied."
         fi ;;
      3) echo ""
         read -r -p " Speed in Mbps (e.g. 150): " mb
         if [[ "$mb" =~ ^[0-9]+$ ]] && (( mb > 0 )); then
           if ls_apply "${mb}mbit"; then
             ok "Limit Speed ON: $mb Mbit on $IFACE."
           else
             err "Limit Speed not applied."
           fi
         else
           err "Not a number: $mb"
         fi ;;
      4) echo ""
         ls_off && ok "Limit Speed OFF: unlimited (fq restored)." ;;
      5) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}
ls_screen
