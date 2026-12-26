#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Main menu, laid out as Potato Tunneling's (brand box, server
#              box, service line, version box, options 1-9)
# Supported: Debian 11/12/13 and Ubuntu 20.04/22.04/24.04/26.04
# ========================================================
if [[ -f /usr/sbin/vpnauto/lib/xray.sh ]]; then
  . /usr/sbin/vpnauto/lib/xray.sh
else
  . /usr/sbin/vpnauto/lib/account.sh
fi
# A screen opened from this menu that ends by running "menu" (the older
# ones do) comes back here instead of starting a second main menu inside it.
[[ -n "${PT_MENU:-}" ]] && exit 0

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
db_init 2>/dev/null
pt_locale
pt_menu_start
export PT_MENU=1

# Network cards only: VPN tunnels and test interfaces carry traffic that
# also crosses a card.
NET_SKIP='^(lo|tun|tap|vnt|veth|docker|br-|wg)'

# Bytes received + sent on the network cards so far (/proc/net/dev).
net_bytes() {
  awk -v skip="$NET_SKIP" 'NR > 2 { sub(/^ +/, ""); split($0, a, /:[ ]*/); n = a[1]
         if (n ~ skip) next; split(a[2], f, / +/); s += f[1] + f[9] } END { printf "%.0f", s }' /proc/net/dev
}

# Sizes as vnStat 2 prints them (IEC units, as on Potato).
human() {
  awk -v b="${1:-0}" 'BEGIN { if (b >= 1099511627776) printf "%.2f TiB", b / 1099511627776
                              else if (b >= 1073741824) printf "%.2f GiB", b / 1073741824
                              else if (b >= 1048576) printf "%.2f MiB", b / 1048576
                              else if (b >= 1024) printf "%.2f KiB", b / 1024
                              else printf "%d B", b }'
}

# "MONTH_RX MONTH_TX DAY_RX DAY_TX" in bytes, from vnStat 2 (vnStat 1 named
# the lists "months"/"days").
vnstat_traffic() {
  local t=""
  if command -v vnstat >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    t=$(vnstat --json 2>/dev/null | jq -r --arg skip "$NET_SKIP" \
          --argjson y "$(date +%-Y)" --argjson m "$(date +%-m)" --argjson d "$(date +%-d)" '
      def sum(f): [.[] | f] | add // 0;
      [.interfaces[]? | select(.name | test($skip) | not)]
      | [.[] | (.traffic.month // .traffic.months // [])[] | select(.date.year == $y and .date.month == $m)] as $mo
      | [.[] | (.traffic.day // .traffic.days // [])[]
             | select(.date.year == $y and .date.month == $m and .date.day == $d)] as $dy
      | "\($mo | sum(.rx // 0)) \($mo | sum(.tx // 0)) \($dy | sum(.rx // 0)) \($dy | sum(.tx // 0))"' 2>/dev/null)
  fi
  [[ "$t" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] || t="0 0 0 0"
  echo "$t"
}

# ON / OFF of the three things the service line shows.
state_xray() {
  declare -F xr_installed >/dev/null && xr_installed || { echo "N/A"; return; }
  case "$(xr_state)" in
    ON) echo "ON" ;; OFF) echo "OFF" ;;
    # Some protocols down: how many run, e.g. 2/3.
    *) local u n=0 on=0
       for u in $(xr_units); do n=$((n + 1)); svc_active "$u" && on=$((on + 1)); done
       echo "${on}/${n}" ;;
  esac
}
# SSH over WebSocket: the WS engine and Dropbear behind it.
state_sshws() { svc_active ssh-ws && svc_active dropbear && echo ON || echo OFF; }
# HAProxy: what customers reach is its listener on 443, not just the unit.
state_lb() {
  svc_active haproxy && ss -tlnH 'sport = :443' 2>/dev/null | grep -q . && echo ON || echo OFF
}

onoff() { case "$1" in ON) echo "${PT_ON}$1${NC}" ;; OFF) echo "${RED}$1${NC}" ;; *) echo "${YELLOW}$1${NC}" ;; esac; }

draw() {
  local t0 b0 t1 b1 os ram swap city isp ip dom up mrx mtx drx dtx rate
  local xs ss_ lb word seg used rest l c ver
  t0=$(date +%s%N); b0=$(net_bytes)

  os=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}")
  # As on Potato: the memory still available and the free swap.
  ram=$(free -m 2>/dev/null | awk '/^Mem:/ {printf "%dM ", $7}')
  swap=$(free -m 2>/dev/null | awk '/^Swap:/ {printf "%dM ", $4}')
  city=$(server_city); isp=$(server_isp)
  # IPv4 only: see get_public_ip(). Looked up at most once an hour: the
  # menu is drawn again after every screen, and a slow ifconfig.me held
  # each redraw up to 6 s.
  local ipf="${AS_ETC}/.public_ip"
  ip=""
  if [[ -s "$ipf" ]] && (( $(date +%s) - $(stat -c %Y "$ipf" 2>/dev/null || echo 0) < 3600 )); then
    ip=$(head -c 15 "$ipf")
  fi
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(get_public_ip)
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ -w "$AS_ETC" ]] && printf '%s' "$ip" >"$ipf"
  fi
  [[ -n "$ip" ]] || ip="N/A"
  dom=$(get_domain)
  up=$(uptime -p 2>/dev/null | sed 's/^up //')
  read -r mrx mtx drx dtx <<<"$(vnstat_traffic)"
  xs=$(state_xray); ss_=$(state_sshws); lb=$(state_lb)
  ver="script v1"   # shown in place of the commit id, at the owner's request

  # Current traffic: the cards' counters over the time the lines above took
  # (at least half a second).
  t1=$(date +%s%N)
  (( t1 - t0 < 500000000 )) && { sleep 0.5; t1=$(date +%s%N); }
  b1=$(net_bytes)
  rate=$(awk -v b=$(( b1 - b0 )) -v t=$(( t1 - t0 )) 'BEGIN { r = b * 8 / (t / 1e9); if (r < 0) r = 0
          if (r >= 1e9) printf "%.2f Gbit/s", r / 1e9; else if (r >= 1e6) printf "%.2f Mbit/s", r / 1e6
          else printf "%.2f kbit/s", r / 1e3 }')

  clear
  pt_mbar
  pt_mtop
  # The owner's info bar: OS, CPU, RAM, DISK with green usage bars
  # (menu-infoserver --plain), then the gradient, then the rest. Each row
  # is padded to the box width so the right border is a straight line.
  while IFS= read -r _il; do pt_mrow "  $_il"; done < <(/usr/sbin/menu-infoserver --plain 2>/dev/null | sed '/^$/d')
  pt_mrow "  $(pt_grad 37)"
  pt_mrow "  SWAP    : ${swap}"
  pt_mrow "  CITY    : ${city:--}"
  pt_mrow "  ISP     : ${isp:--}"
  pt_mrow "  IP      : ${PT_BOX}${ip}${NC}"
  pt_mrow "  DOMAIN  : ${PT_BOX}${dom}${NC}"
  pt_mrow "  UPTIME  : ${up}"
  pt_mrow "  $(pt_grad 37)"
  pt_mrow "  MONTH   : $(printf '%-13s' "$(human $(( mrx + mtx )))")[$(LC_ALL=C date +%B)]"
  pt_mrow "  RX      : $(human "$mrx")"
  pt_mrow "  TX      : $(human "$mtx")"
  pt_mrow "  $(pt_grad 37)"
  pt_mrow "  DAY     : $(printf '%-13s' "$(human $(( drx + dtx )))")[$(LC_ALL=C date +%A)]"
  pt_mrow "  RX      : $(human "$drx")"
  pt_mrow "  TX      : $(human "$dtx")"
  pt_mrow "  TRAFFIC : ${rate}"
  pt_mbot

  # XRAY : ON │ SSH-WS : ON │ LOADBLC : ON │  GOOD  │
  if [[ "$ss_" == ON && "$lb" == ON && ( "$xs" == ON || "$xs" == "N/A" ) ]]; then
    word="${PT_GOOD}GOOD${NC}"; l=4
  else
    word="${RED}ERROR${NC}"; l=5
  fi
  seg=" XRAY : $(onoff "$xs") ${PT_BOX}│${NC} SSH-WS : $(onoff "$ss_") ${PT_BOX}│${NC} LOADBLC : $(onoff "$lb") ${PT_BOX}│${NC}"
  used=$(pt_vlen "$seg"); rest=$(( PT_BW - used )); (( rest < l )) && rest=$l
  c=$(( (rest - l) / 2 ))
  pt_mtop
  pt_mrow "${seg}$(printf '%*s' "$c" "")${word}"
  pt_mbot

  # Potato's licence box, with this panel's own facts: its
  # version, the brand, this server's name, and no licence expiry.
  pt_mtop 43 "   "
  pt_mrow "  Version     : ${PT_VER}${ver}${NC}" 43 "   "
  pt_mrow "  Order By    : ${PT_LIC}$(get_brand)${NC}" 43 "   "
  pt_mrow "  Client Name : ${PT_LIC}$(hostname -s 2>/dev/null || hostname)${NC}" 43 "   "
  pt_mrow "  Expiry In   : ${PT_LIC}Lifetime${NC}" 43 "   "
  pt_mbot 43 "   "
  echo " $(pt_grad 49)"

  # Every other row of the options box has borders, as on Potato.
  pt_mtop
  opt_row 0 1 "SSH"       6 "FEATURES"
  opt_row 1 2 "VMESS"     7 "SET REDUCE/TIME"
  opt_row 0 3 "VLESS"     8 "SET BRAND NAME"
  opt_row 1 4 "TROJAN"    9 "CHECK SERVICES"
  opt_row 0 5 "SETUP BOT" 10 "ZIVPN"
  opt_row 1 11 "SET BANWHITE" x "EXIT"
  pt_mbot
  echo " $(pt_grad 49)"
}

# opt_row BORDER N LABEL [N LABEL]: "1.) ☞ SSH" with a blue number and a
# yellow hand (the right one may be left out).
opt_row() {
  local left right
  left=$(pt_fit "  ${PT_NUM}$2.) ${PT_HAND}☞${NC} $3" 25)
  right=""
  [[ -n "${4:-}" ]] && right=$(pt_fit "${PT_NUM}$(printf '%2s' "$4").) ${PT_HAND}☞${NC} $5" 24)
  pt_mrow "${left}${right}"
}

MN_Y='\033[0;33m'; MN_G='\033[32m'; MN_R='\033[31m'

# ---- 7. SET REDUCE/TIME: how long Limit IP locks an account ----
# Potato's screen; its time prompt reads "Trial Time" there as well.
reduce_menu() {
  local t m
  while true; do
    pt_screen
    echo ""
    echo -e " Time Banned Active : ${MN_Y}$(pt_ban_min)m:0s${NC}"
    echo ""
    printf '    %s.)  %s\n' 1 "Set Time Banned" 2 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_choice 2
    case "$REPLY_OPT" in
      1) pt_screen
         echo ""
         echo " Time Format :"
         echo ""
         echo -e "   ${MN_G}h - H (Hours)${NC}"
         echo -e "   ${MN_G}m - M (Minutes)${NC}"
         echo ""
         echo -e " Example : ${MN_Y}1h${NC} for 1 hours"
         echo ""
         pt_line
         echo ""
         pt_ask " Trial Time       : " t
         t="${t//[[:space:]]/}"; t="${t,,}"; m=""
         if [[ "$t" =~ ^([0-9]{1,4})h$ ]]; then m=$(( 10#${BASH_REMATCH[1]} * 60 ))
         elif [[ "$t" =~ ^([0-9]{1,4})m$ ]]; then m=$(( 10#${BASH_REMATCH[1]} )); fi
         if [[ -n "$m" ]] && (( m >= 1 && m <= 1440 )); then
           if ( umask 022; printf '%s\n' "$m" >"$(pt_ban_file).tmp" && mv -f "$(pt_ban_file).tmp" "$(pt_ban_file)" ); then
             ok "Time Banned : ${m}m:0s"
           else
             err "Could not write $(pt_ban_file)."
           fi
         else
           err "Format : 15m or 1h (1 minute to 24 hours)."
         fi
         sleep 2 ;;
      2) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# ---- 7b. SET BANWHITE: addresses that never count towards Limit IP ----
# The owner's own office or warnet is the case this exists for: everyone
# there leaves by one address, so a customer with Limit 1 who logs in from
# there would look like a shared account and be locked out of their own
# connection. Entries live in ${AS_ETC}/whitelist-ip, one per line; a line
# may be a plain address or a CIDR range, and "#" starts a note.
banwhite_screen() {
  local f; f=$(pt_white_file)
  pt_screen "SET BANWHITE"
  echo ""
  echo -e "  Whitelist IP   : ${MN_Y}$(pt_white_count)${NC} entri"
  echo -e "  File           : ${MN_Y}${f}${NC}"
  echo ""
  if [[ "$(pt_white_count)" -gt 0 ]]; then
    echo -e "  ${MN_G}Alamat yang dikecualikan dari Limit IP:${NC}"
    pt_white_list | while read -r l; do echo -e "     ${MN_Y}${l}${NC}"; done
  else
    echo -e "  ${MN_R}Belum ada. Semua IP dihitung ke Limit IP.${NC}"
  fi
  echo ""
  pt_line
  echo ""
  printf '   %s.) %s\n' 1 "Tambah IP / CIDR" 2 "Hapus IP" 3 "Kosongkan" \
                        4 "Lihat daftar" 5 "Back to Menu" x "Exit"
  echo ""
  pt_line
  pt_choice 5
  local in tmp
  case "$REPLY_OPT" in
    1) pt_screen "SET BANWHITE"
       echo ""
       echo -e "  Contoh: ${MN_Y}203.0.113.5${NC} atau ${MN_Y}198.51.100.0/29${NC}"
       echo -e "  (IPv4 dan IPv6 boleh)"
       echo ""
       pt_line
       echo ""
       pt_ask " Alamat IP / CIDR : " in
       in="${in//[[:space:]]/}"
       if [[ -z "$in" ]]; then
         err "Tidak ada yang dimasukkan."
       # Validated before it is written: a typo that silently never matches
       # is worse than a refusal, because the owner would believe the
       # address is excused while it still counts.
       elif ! python3 -I -c '
import ipaddress, sys
v = sys.argv[1]
try:
    ipaddress.ip_network(v, strict=False) if "/" in v else ipaddress.ip_address(v)
except ValueError:
    sys.exit(1)
' "$in" 2>/dev/null; then
         err "Bukan alamat IP atau CIDR yang sah: ${in}"
       elif pt_white_list | grep -qxF "$in"; then
         info "Sudah ada di daftar: ${in}"
       else
         ( umask 022
           { [[ -s "$f" ]] || printf '# Alamat di sini tidak dihitung ke Limit IP (banwhite).\n# Satu per baris; boleh CIDR, mis. 198.51.100.0/29\n'
             printf '%s\n' "$in"
           } >>"$f" ) && ok "Ditambahkan: ${in}"
       fi
       sleep 2 ;;
    2) pt_screen "SET BANWHITE"
       echo ""
       pt_ask " Alamat yang dihapus : " in
       in="${in//[[:space:]]/}"
       if [[ -n "$in" ]] && pt_white_list | grep -qxF "$in"; then
         tmp=$(mktemp) || { err "Tidak bisa membuat berkas sementara."; sleep 2; return; }
         grep -vxF "$in" "$f" >"$tmp" 2>/dev/null
         mv -f "$tmp" "$f" && ok "Dihapus: ${in}"
       else
         err "Tidak ada di daftar: ${in}"
       fi
       sleep 2 ;;
    3) pt_screen "SET BANWHITE"
       echo ""
       pt_ask " Hapus semua entri whitelist? (y/N) : " in
       if [[ "${in,,}" == "y" ]]; then
         rm -f "$f" && ok "Daftar dikosongkan. Semua IP kembali dihitung."
       else
         info "Dibatalkan."
       fi
       sleep 2 ;;
    4) pt_screen "SET BANWHITE"
       echo ""
       if [[ "$(pt_white_count)" -gt 0 ]]; then
         pt_white_list | nl -ba | sed 's/^/   /'
       else
         echo "   (daftar kosong)"
       fi
       echo ""
       pt_enter ;;
    5) return 0 ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
}

# ---- 8. SET BRAND NAME: the two switches for trial accounts ----
# With Brand Name: a trial's password (SSH, Trojan) is the brand followed
# by 4 digits; VMess/VLESS keep a random UUID (Xray wants a UUID there).
# With User: a trial's name starts with the brand instead of "trial".
# (trial_user / trial_pass in lib/common.sh; brand.conf holds the state.)
brand_onoff() { if brand_opt "$1"; then echo -e "${MN_G}ON${NC}"; else echo -e "${MN_R}OFF${NC}"; fi; }
brand_menu() {
  while true; do
    pt_screen
    echo ""
    echo -e "       With Brand Name : $(brand_onoff BRAND_NAME)"
    echo -e "       With User       : $(brand_onoff WITH_USER)"
    echo ""
    echo -e "       Brand Name for ${MN_Y}[password/uuid]${NC}"
    echo -e "       With User for  ${MN_Y}[user trial]${NC}"
    echo ""
    pt_line
    echo ""
    printf '   %s.) %s\n' 1 "Set ON Brand Name" 2 "Set ON With User" 3 "Set OFF Brand Name" \
                          4 "Set OFF With User" 5 "Back to Menu" x "Exit"
    echo ""
    pt_line
    pt_choice 5
    case "$REPLY_OPT" in
      1) brand_set BRAND_NAME on ;;
      2) brand_set WITH_USER on ;;
      3) brand_set BRAND_NAME off ;;
      4) brand_set WITH_USER off ;;
      5) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

while true; do
  draw
  pt_choice 11
  case "$REPLY_OPT" in
    1) pt_run menu-ssh ;;
    2) pt_run menu-xray vmess ;;
    3) pt_run menu-xray vless ;;
    4) pt_run menu-xray trojan ;;
    5) pt_run set-telegram ;;
    6) pt_run menu-features ;;
    7) reduce_menu ;;
    8) brand_menu ;;
    9) pt_run menu-services ;;
    10) pt_run menu-proto zivpn ;;
    11) banwhite_screen ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
