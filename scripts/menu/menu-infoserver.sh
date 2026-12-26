#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Info Server (FEATURES 25): OS, CPU, RAM and DISK
#              with green usage bars, a percentage and the real
#              values, in the style of the owner's screenshot.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: menu-infoserver            the screen (FEATURES 25)
#        menu-infoserver --plain    the four lines only (for other screens)
#
# Bars: 20 cells, filled cells in green, the rest grey. The
# percentage is green like the bar; the values follow it.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh

BAR_CELLS=20
GREEN=$'\033[38;1;32m'
GREY=$'\033[38;5;240m'
BOLD=$'\033[1m'

# is_bar PCT: a 20-cell bar, PCT filled.
is_bar() {
  local pct="$1" fill out="" i
  fill=$(( pct * BAR_CELLS / 100 ))
  (( fill > BAR_CELLS )) && fill=$BAR_CELLS
  (( fill < 0 )) && fill=0
  out+="${GREEN}"
  for (( i = 0; i < fill; i++ )); do out+="━"; done
  out+="${GREY}"
  for (( i = fill; i < BAR_CELLS; i++ )); do out+="━"; done
  printf '%s' "${out}${NC}"
}

is_line() {
  # is_line LABEL PCT DETAIL: "  LABEL : ━━━━━ 12% DETAIL", padded so the
  # line is 47 visible columns and the box border is straight. The bar is
  # 20 cells, the label 8 wide, the pct 3 wide.
  local label="$1" pct="$2" detail="$3"
  local bar; bar=$(is_bar "$pct")
  local head; printf -v head '  %-7s: ' "$label"
  local tail; printf -v tail '%3d%% %s' "$pct" "$detail"
  # head (13) + bar (20) + space (1) + tail: pad the tail to fill 47.
  local pad=""
  while (( 12 + 20 + 1 + ${#tail} + ${#pad} < 48 )); do pad+=" "; done
  printf '%b\n' "${BOLD}${head}${NC}${bar} ${GREEN}${tail}${NC}${pad}"
}

is_cpu_pct() {
  # The load average against the core count, as a percentage
  # (the snapshot a menu shows, not a per-second meter).
  local load nproc pct
  load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)
  nproc=$(nproc 2>/dev/null || echo 1)
  pct=$(awk -v l="$load" -v n="$nproc" 'BEGIN { p = l * 100 / n; if (p > 100) p = 100; printf "%d", p }')
  echo "$pct"
}

is_info() {
  local os cpu_pct ram_line disk_line ram_pct disk_pct mem_total mem_avail disk_total disk_used
  os=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}")
  cpu_pct=$(is_cpu_pct)
  local cores; cores=$(nproc 2>/dev/null || echo 1)
  read -r mem_total mem_avail < <(free -m 2>/dev/null | awk '/^Mem:/ {print $2, $7}')
  if [[ -n "$mem_total" && -n "$mem_avail" && "$mem_total" -gt 0 ]]; then
    ram_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))
    ram_line="$(( mem_total - mem_avail ))M/${mem_total}M"
  else
    ram_pct=0; ram_line="N/A"
  fi
  read -r disk_total disk_used < <(df -m / 2>/dev/null | awk 'NR==2 {print $2, $3}')
  if [[ -n "$disk_total" && -n "$disk_used" && "$disk_total" -gt 0 ]]; then
    disk_pct=$(( disk_used * 100 / disk_total ))
    disk_line=$(awk -v u="$disk_used" -v t="$disk_total" 'BEGIN { printf "%.1fG/%.1fG", u / 1024, t / 1024 }')
  else
    disk_pct=0; disk_line="N/A"
  fi
  local head; printf -v head '  %-7s: ' "OS"
  local pad=""
  while (( 12 + ${#os} + ${#pad} < 48 )); do pad+=" "; done
  printf '%b\n' "${BOLD}${head}${NC}${os}${pad}"
  is_line "CPU" "$cpu_pct" "$cores core"
  is_line "RAM" "$ram_pct" "$ram_line"
  is_line "DISK" "$disk_pct" "$disk_line"
}

case "${1:-}" in
  --plain) is_info; exit 0 ;;
esac

is_screen() {
  pt_menu_start
  while true; do
    pt_screen "INFO SERVER"
    is_info
    pt_line
    echo ""
    printf '    %s.) %s\n' 1 "Refresh" 2 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_choice 2
    case "$REPLY_OPT" in
      1) ;;
      2) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}
is_screen
