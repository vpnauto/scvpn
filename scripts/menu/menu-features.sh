#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: FEATURES menu (main menu 6): Potato Tunneling's list 1-21
#              and its screens, and 22 Auth API (this panel's own).
#              "menu-system" opens it too (older screens go back there).
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
if [[ -f /usr/sbin/vpnauto/lib/xray.sh ]]; then
  . /usr/sbin/vpnauto/lib/xray.sh
else
  . /usr/sbin/vpnauto/lib/account.sh
fi

# Already open (a screen opened from here ended by running "menu-system"):
# go back to it instead of opening a second one inside.
[[ -n "${PT_FEATURES:-}" ]] && exit 0

require_root
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
db_init
pt_locale
pt_menu_start
export PT_FEATURES=1

# The sub-screens' options: "   1.) Label" (one space after the ")").
fe_opts() { printf '%4s.) %s\n' "$@"; }

# ---- 1. Check Bandwidth (vnStat) ----
# fe_vnstat ARG: one of vnStat's lists. vnStat 1 has no five-minute list:
# the hourly one stands in.
fe_vnstat() {
  pt_screen
  echo ""
  if ! command -v vnstat >/dev/null 2>&1; then
    warn "vnStat is not installed."
  elif [[ "$1" == -5 ]] && ! vnstat --help 2>&1 | grep -q -- '--fiveminutes'; then
    vnstat -h
  else
    vnstat "$1"
  fi
  pt_enter
}

fe_bandwidth() {
  while true; do
    pt_screen
    echo ""
    fe_opts 1 "Monitor Bandwidth per Days" 2 "Monitor Bandwidth per Months" \
            3 "Monitor Bandwidth 5" 4 "Back to Menu" x "Exit"
    echo ""
    pt_line
    echo ""
    pt_choice 4
    case "$REPLY_OPT" in
      1) fe_vnstat -d ;;
      2) fe_vnstat -m ;;
      3) fe_vnstat -5 ;;
      4) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# ---- 2. Set Date Auto Reboot: a reboot every N days (1-7) at an hour ----
# A systemd timer: OnCalendar=*-*-* HH:00:00 (every day) or *-*-1/N HH:00:00
# (every N days, counted from the 1st of the month, as cron's */N).
# Timers written before 2026-12-07 (every day at HH:MM) read the same way.
AR_UNIT="vpnauto-autoreboot"
AR_DIR="/etc/systemd/system"
# "DAYS HH:MM" of the timer; nothing when there is none.
ar_get() {
  sed -n 's/^OnCalendar=\*-\*-\(\*\|0\{0,1\}1\/[1-7]\) \([0-2][0-9]:[0-5][0-9]\):00$/\1 \2/p' \
    "${AR_DIR}/${AR_UNIT}.timer" 2>/dev/null | head -1 | sed 's/^\* /1 /; s/^0\{0,1\}1\///'
}
# "every day at 03:00", "every 2 days at 00:00".
ar_words() {
  if [[ "$1" == 1 ]]; then echo "every day at $2"; else echo "every $1 days at $2"; fi
}
# ar_set DAYS HOUR
ar_set() {
  local d="$1" t cal
  printf -v t '%02d:00' "$2"
  if (( d == 1 )); then cal="*-*-* ${t}:00"; else cal="*-*-1/${d} ${t}:00"; fi
  cat >"${AR_DIR}/${AR_UNIT}.service" <<EOF || return 1
[Unit]
Description=Auto reboot (menu -> FEATURES -> Set Date Auto Reboot)

[Service]
Type=oneshot
ExecStart=/bin/systemctl --no-block reboot
EOF
  cat >"${AR_DIR}/${AR_UNIT}.timer" <<EOF || return 1
[Unit]
Description=Auto reboot $(ar_words "$d" "$t") (menu -> FEATURES -> Set Date Auto Reboot)

[Timer]
OnCalendar=${cal}
# A reboot missed while the server was off is not made up at boot.
Persistent=false

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload && systemctl enable "${AR_UNIT}.timer" >/dev/null 2>&1 \
    && systemctl restart "${AR_UNIT}.timer"
}
ar_off() {
  systemctl disable --now "${AR_UNIT}.timer" >/dev/null 2>&1
  rm -f "${AR_DIR}/${AR_UNIT}.timer" "${AR_DIR}/${AR_UNIT}.service"
  systemctl daemon-reload
}
# ar_apply DAYS HOUR: set it and say so.
ar_apply() {
  local t; printf -v t '%02d:00' "$2"
  if ar_set "$1" "$2"; then ok "Auto Reboot $(ar_words "$1" "$t")."; else err "Could not set the timer."; fi
  pt_enter
}

# 2 -> 1: "day hour". The line above the format shows the timer in place
# ("Default Auto Reboot At 03:00" when it is the default).
ar_ask() {
  local cur a d h x
  cur=$(ar_get)
  clear
  echo ""
  pt_brand
  echo ""
  case "$cur" in
    "1 03:00") echo -e " Default Auto Reboot ${PT_HDR}At 03:00${NC}" ;;
    "1 "*)     echo -e " Auto Reboot ${PT_HDR}At ${cur#* }${NC}" ;;
    "")        echo -e " Auto Reboot ${PT_HDR}OFF${NC}" ;;
    *)         echo -e " Auto Reboot ${PT_HDR}Every ${cur%% *} Days At ${cur#* }${NC}" ;;
  esac
  echo ""
  echo " Format : day hour (separate with spaces)"
  echo -e "   example - ${BLUE}1 3${NC}"
  echo -e "             is the same as every day at ${PT_HDR}03:00${NC}"
  echo ""
  echo -e "   example - ${BLUE}2 0${NC}"
  echo -e "             is the same as every ${PT_HDR}2${NC} days at ${PT_HDR}00:00${NC}"
  echo ""
  echo " For day  : max 7"
  echo " For hour : max 23"
  echo ""
  pt_line
  pt_ask "   day hour : " a
  [[ -z "${a//[[:space:]]/}" ]] && return 0
  read -r d h x <<<"$a"
  if [[ -z "$x" && "$d" =~ ^[0-9]{1,2}$ && "$h" =~ ^[0-9]{1,2}$ ]] \
     && (( 10#$d >= 1 && 10#$d <= 7 && 10#$h <= 23 )); then
    ar_apply "$(( 10#$d ))" "$(( 10#$h ))"
  else
    pt_wrong
  fi
}

fe_autoreboot() {
  while true; do
    pt_screen
    echo ""
    fe_opts 1 "Set Date Auto Reboot" 2 "Delete Auto Reboot" 3 "Set to Default" \
            4 "Back to Menu" x "Exit"
    echo ""
    pt_line
    pt_choice 4
    case "$REPLY_OPT" in
      1) ar_ask ;;
      2) if [[ -f "${AR_DIR}/${AR_UNIT}.timer" ]]; then ar_off; ok "Auto Reboot deleted."
         else info "Auto Reboot is not set."; fi
         pt_enter ;;
      3) ar_apply 1 3 ;;
      4) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# ---- 3. Reboot VPS ----
fe_reboot() {
  pt_screen "REBOOT VPS"
  warn "Every customer is disconnected until the server is back (a minute or two)."
  if pt_yes " Reboot the server now? (y/N): "; then
    ok "Rebooting..."
    systemctl reboot
    exit 0
  fi
  info "Cancelled."; pt_enter
}

# ---- 4. Speed VPS ----
fe_speed() {
  pt_screen "SPEED VPS"
  if command -v speedtest >/dev/null 2>&1; then
    # Ookla's client asks once to accept its licence.
    echo "YES" | speedtest
  else
    warn "speedtest is not installed (apt-get install speedtest-cli)."
  fi
  pt_enter
}

# ---- 11. WARP Cloudflare: not offered (Potato's wording) ----
# Leaves the menus as Exit does. Started from a shell, it prints the
# credits in that screen's colours (plain cyan rules, a blank line after).
fe_warp() {
  local b n l r
  b=$(get_brand); n=${#b}; (( n > 40 )) && { b="${b:0:40}"; n=40; }
  l=$(( (40 - n) / 2 )); r=$(( 40 - n - l ))
  clear
  echo ""
  echo -e "${CYAN} ${PT_RULE}"
  printf "|%*s${PT_TTL}%s${CYAN}%*s|\n" "$l" "" "$b" "$r" ""
  echo -e " ${PT_RULE}${NC}"
  echo ""
  echo -e " \033[31mYou can not use this service,"
  printf ' because this service is only for \033[32m%s Script%b.\n' "$b" "$NC"
  echo ""
  echo -e "${CYAN} ${PT_RULE}"
  printf "      ${PT_TTL}%s\n" "Terimakasih sudah menggunakan-"
  printf '         Script Credit by %s\n' "$b"
  echo -e " ${CYAN}${PT_RULE}${NC}"
  echo ""
  # Every menu above this one ends too, without its own credits.
  [[ -n "${PT_IS_CHILD:-}" ]] && exit "$PT_EXIT_SILENT"
  exit 0
}

# ---- 21. Information System ----
# A report of the machine (Potato's fields and layout):
# "Label:<tabs>value", values from column 32 (tabs of 8), further values on
# lines of their own under the first. A field with no value is left out.
si_row() {
  local label="$1" tabs="" col v
  shift
  [[ $# -gt 0 && -n "$1" ]] || return 0
  col=${#label}
  while (( col < 32 )); do tabs+=$'\t'; col=$(( (col / 8 + 1) * 8 )); done
  printf '%s%s%s\n' "$label" "$tabs" "$1"
  shift
  for v in "$@"; do printf '\t\t\t\t%s\n' "$v"; done
}
# 1234567 -> 1,234,567
si_group() {
  local n="$1" out=""
  while (( ${#n} > 3 )); do out=",${n: -3}${out}"; n="${n:0:${#n}-3}"; done
  printf '%s%s' "$n" "$out"
}
# si_size KIB: "2,543 MiB (2.5GiB) (2,667 MB (2.7GB))"; the rounded sizes
# from 1 GiB and 1,000,000 KiB on.
si_size() {
  local k="$1" iec si
  iec="$(si_group $(( k / 1024 ))) MiB"
  (( k >= 1048576 )) && iec+=" ($(numfmt --to=iec-i $(( k * 1024 )))B)"
  si="$(si_group $(( k * 1024 / 1000000 ))) MB"
  (( k >= 1000000 )) && si+=" ($(numfmt --to=si $(( k * 1024 )))B)"
  printf '%s (%s)' "$iec" "$si"
}
# "address" or "addresses" for N of them.
si_addr() { if (( $1 > 1 )); then echo "$2 addresses:"; else echo "$2 address:"; fi; }

# The CPU caches: "L1d: 32 KiB × 2 (64KiB)", the size of one cache, how
# many there are (CPUs that share one count once), and all together.
si_caches() {
  local f lvl typ size shared name kib
  local -A seen=() count=() one=()
  local -a order=()
  for f in /sys/devices/system/cpu/cpu[0-9]*/cache/index[0-9]*; do
    [[ -r "$f/level" && -r "$f/size" ]] || continue
    read -r lvl <"$f/level"; read -r size <"$f/size"
    typ=""; read -r typ 2>/dev/null <"$f/type"
    shared=""; read -r shared 2>/dev/null <"$f/shared_cpu_list"
    case "$typ" in Data) name="L${lvl}d" ;; Instruction) name="L${lvl}i" ;; *) name="L${lvl}" ;; esac
    [[ -n "${seen["${name}|${shared:-$f}"]:-}" ]] && continue
    seen["${name}|${shared:-$f}"]=1
    case "$size" in
      *K) kib=${size%K} ;; *M) kib=$(( ${size%M} * 1024 )) ;; *G) kib=$(( ${size%G} * 1048576 )) ;;
      *) kib=$(( ${size:-0} / 1024 )) ;;
    esac
    [[ "$kib" =~ ^[0-9]+$ ]] || continue
    [[ -n "${count[$name]:-}" ]] || order+=("$name")
    count[$name]=$(( ${count[$name]:-0} + 1 )); one[$name]=$kib
  done
  for name in "${order[@]}"; do
    printf '%s: %s KiB × %d (%sB)\n' "$name" "$(si_group "${one[$name]}")" "${count[$name]}" \
      "$(numfmt --to=iec-i $(( ${one[$name]} * ${count[$name]} * 1024 )))"
  done
}

fe_info() {
  local v i mac bytes model="" tz lang=""
  local -a cpu=() caches=() disks=() v4=() v6=() ifs=() macs=()
  local k_mem k_swap sockets cores threads
  pt_screen
  echo ""
  echo ""
  si_row "Linux Distribution:" "$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-${ID:-Linux}${VERSION_ID:+-$VERSION_ID}}")"
  si_row "Linux Kernel:" "$(uname -r)"
  for v in sys_vendor product_name product_version; do
    i=""; read -r i 2>/dev/null <"/sys/class/dmi/id/${v}"
    [[ -n "$i" ]] && model+="${model:+ }${i}"
  done
  if [[ -z "$model" && -r /sys/firmware/devicetree/base/model ]]; then
    model=$(tr -d '\0' </sys/firmware/devicetree/base/model)
  fi
  si_row "Computer Model:" "$model"
  mapfile -t cpu < <(sed -n 's/^model name[[:blank:]]*:[[:blank:]]*//p' /proc/cpuinfo | awk '!seen[$0]++')
  (( ${#cpu[@]} )) || mapfile -t cpu < <(lscpu 2>/dev/null | sed -n 's/^Model name:[[:blank:]]*//p')
  si_row "Processor (CPU):" "${cpu[@]}"
  threads=$(nproc --all 2>/dev/null)
  sockets=$(lscpu -p=SOCKET 2>/dev/null | grep -v '^#' | sort -u | wc -l)
  cores=$(lscpu -p=SOCKET,CORE 2>/dev/null | grep -v '^#' | sort -u | wc -l)
  (( sockets > 0 )) || sockets=1
  (( cores > 0 )) || cores="$threads"
  si_row "CPU Sockets/Cores/Threads:" "${sockets}/${cores}/${threads}"
  mapfile -t caches < <(si_caches)
  si_row "CPU Caches:" "${caches[@]}"
  si_row "Architecture:" "$(uname -m) ($(getconf LONG_BIT 2>/dev/null)-bit)"
  k_mem=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  k_swap=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
  si_row "Total memory (RAM):" "$(si_size "${k_mem:-0}")"
  si_row "Total swap space:" "$(si_size "${k_swap:-0}")"
  mapfile -t disks < <(lsblk -dbn -o NAME,SIZE,TYPE 2>/dev/null | awk '$3 == "disk" {print $1, $2}')
  for i in "${!disks[@]}"; do
    read -r v bytes <<<"${disks[i]}"
    disks[i]="${v}: $(si_size $(( bytes / 1024 )))"
  done
  si_row "Disk space:" "${disks[@]}"
  si_row "Graphics Processor (GPU):" \
    "$(lspci 2>/dev/null | sed -n '/VGA\|3D\|Display/I {s/^[^ ]* [^:]*: //p}' | head -1)"
  v=""; [[ -r /etc/machine-info ]] && v=$(sed -n 's/^PRETTY_HOSTNAME=//p' /etc/machine-info | tr -d '"'"'")
  si_row "Computer name:" "${v:-$(uname -n)}"
  v=$(timeout 3 hostname -f 2>/dev/null)
  si_row "Hostname:" "${v:-$(uname -n)}"
  mapfile -t v4 < <(ip -o -4 addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $2 ": " $4}')
  si_row "$(si_addr ${#v4[@]} IPv4)" "${v4[@]}"
  mapfile -t v6 < <(ip -o -6 addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $2 ": " $4}')
  si_row "$(si_addr ${#v6[@]} IPv6)" "${v6[@]}"
  # The MAC address of each card above (none for a tunnel).
  mapfile -t ifs < <(printf '%s\n' "${v4[@]%%:*}" "${v6[@]%%:*}" | awk 'NF && !seen[$0]++')
  for i in "${ifs[@]}"; do
    mac=""; read -r mac 2>/dev/null <"/sys/class/net/${i}/address"
    macs+=("${i}: ${mac}")
  done
  si_row "$(si_addr ${#macs[@]} MAC)" "${macs[@]}"
  v=""; read -r v 2>/dev/null </etc/machine-id
  si_row "Computer ID:" "$v"
  tz=$(timeout 3 timedatectl show -p Timezone --value 2>/dev/null)
  [[ -n "$tz" ]] || tz=$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|^.*/zoneinfo/||p')
  si_row "Time zone:" "${tz:-UTC} ($(date +%Z), $(date +%z))"
  [[ -z "${LANG:-}" && -r /etc/default/locale ]] && lang=$(sed -n 's/^LANG=//p' /etc/default/locale | tr -d '"')
  si_row "Language:" "${LANG:-$lang}"
  v=$(systemd-detect-virt 2>/dev/null)
  [[ "$v" == none ]] && v=""
  si_row "Virtual Machine (VM) hypervisor:" "$v"
  si_row "Bash Version:" "$BASH_VERSION"
  si_row "Terminal:" "${TERM:-}"
  pt_enter
}

# FE_KEEP: draw the list under what is on the screen (10 prints a line
# above it).
FE_KEEP=""
# ---- 22. Auth API (this panel's own; not on Potato) ----
# The website API (api-setup): its address, documentation and token, and a
# new token on request. The server reads token.sha256 again when it
# changes, so a new token works at once, without a restart.
fe_api() {
  local d tok st
  while true; do
    pt_screen "AUTH API"
    echo ""
    d=$(get_domain)
    tok=$(/usr/sbin/api-setup token-show 2>/dev/null) || tok=""
    if [[ -z "$tok" ]]; then
      echo -e " Status   : ${RED}not installed${NC}"
      echo ""
      fe_opts 1 "Install API" 2 "Back to Menu" x "Exit"
    else
      st=$(systemctl is-active vpnauto-api.socket 2>/dev/null)
      if [[ "$st" == active ]]; then st="${PT_ON}ON${NC}"; else st="${RED}OFF${NC}"; fi
      echo -e " Status   : ${st}"
      pt_kv "Base URL" "https://${d}/vps/" 8
      pt_kv "Docs" "https://${d}/vps/docs/" 8
      pt_kv "Header" "Authorization: Bearer <token>" 8
      echo -e " Token    : ${PT_LIC}${tok}${NC}"
      echo ""
      echo -e " ${YELLOW}The token is the only key (any IP may call): keep it secret"
      echo -e " and use it from your website's server, never in a browser.${NC}"
      echo ""
      fe_opts 1 "Change Token" 2 "Back to Menu" x "Exit"
    fi
    echo ""
    pt_line
    pt_choice 2
    case "$REPLY_OPT" in
      1) if [[ -z "$tok" ]]; then
           info "Installing the API..."
           if /usr/sbin/api-setup install >/dev/null 2>&1; then ok "API installed."
           else err "API install failed (see: api-setup status)."; fi
         elif pt_yes " New token? The old one stops working at once. (y/N): "; then
           if /usr/sbin/api-setup token-new >/dev/null 2>&1; then
             ok "New token: $(/usr/sbin/api-setup token-show 2>/dev/null)"
             warn "Put the new token in your website."
           else
             err "Token not changed."
           fi
         else
           info "Cancelled."
         fi
         pt_enter ;;
      2) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

# ---- 23. Anti-Abuse ----
# Port scans, floods and spam leaving the box. BitTorrent is ALLOWED by
# default: the owner's plan has unlimited bandwidth, so peer-to-peer traffic
# is wanted and blocking it would work against the product. The screen says
# so in plain words, and the switch is there for a host that must not carry
# it. See scripts/system/anti-abuse.sh for why the previous version was
# removed (a match its kernel did not have, so nothing loaded at all).
aa_line() {
  local v=""
  [[ -x /usr/sbin/anti-abuse ]] && v=$(/usr/sbin/anti-abuse status 2>/dev/null)
  printf '%b\n' "${v:- Anti-Abuse  : not installed}"
}

aa_run() { [[ -x /usr/sbin/anti-abuse ]] && { clear; /usr/sbin/anti-abuse "$@"; pt_enter; } || { pt_wrong; }; }

fe_antiabuse() {
  while true; do
    pt_screen "ANTI-ABUSE"
    aa_line
    echo ""
    fe_opts 1 "Turn ON" 2 "Turn OFF" 3 "Allow Torrent" 4 "Block Torrent" \
            5 "Block SMTP (25)" 6 "Open SMTP (25)" 7 "Show Counters" \
            8 "Back to Menu" x "Exit"
    echo ""
    pt_line
    pt_choice 8
    case "$REPLY_OPT" in
      1) aa_run on ;;
      2) aa_run off ;;
      3) aa_run torrent allow ;;
      4) aa_run torrent block ;;
      5) aa_run smtp block ;;
      6) aa_run smtp open ;;
      7) clear; /usr/sbin/anti-abuse status; pt_enter ;;
      8) return 0 ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

draw() {
  if [[ -n "$FE_KEEP" ]]; then FE_KEEP=""; pt_bhead "FEATURES"; echo ""
  else pt_mscreen "FEATURES"; fi
  pt_btop
  pt_bopt 1 "Check Bandwidth"
  pt_bopt 2 "Set Date Auto Reboot"
  pt_bopt 3 "Reboot VPS"
  pt_bopt 4 "Speed VPS"
  pt_bopt 5 "Change Dropbear Version"
  pt_bopt 6 "Check All Service"
  pt_bsep "BOT TELEGRAM"
  pt_bopt 7 "Setup BOT"
  pt_bsep "BACKUP & RESTORE"
  pt_bopt 8 "Backup Configuration VPS"
  pt_bopt 9 "Restore Configuration VPS"
  pt_bsep "DOMAINS & WARP"
  pt_bopt 10 "Extra Domains (old servers)"
  pt_bopt 11 "WARP Cloudflare"
  pt_bsep "ROUTING XRAY/V2RAY"
  pt_bopt 12 "Outbounds Routing"
  pt_bopt 13 "Rules Routing"
  pt_bopt 14 "Check Config Routing"
  pt_bsep
  pt_bopt 15 "Start/Stop Service"
  pt_bopt 16 "Security SYN ETC"
  pt_bopt 17 "Change Domain VPS"
  pt_bopt 18 "Change Banner & Response"
  pt_bopt 19 "SlowDNS"
  pt_bopt 20 "Set Auto Update"
  pt_bopt 21 "Information System"
  pt_bopt 22 "Auth API"
  pt_bopt 23 "Anti-Abuse"
  pt_bopt 24 "Limit Speed VPS"
  pt_bopt 25 "Back to Menu"
  pt_bopt x "Exit"
  # Two rules and a blank line above the prompt, as on Potato.
  pt_line
  pt_line
  echo ""
}

while true; do
  draw
  pt_choice 25
  case "$REPLY_OPT" in
    1) fe_bandwidth ;;
    2) fe_autoreboot ;;
    3) fe_reboot ;;
    4) fe_speed ;;
    5) pt_run menu-dropbear ;;
    6) pt_run menu-services ;;
    7) pt_run set-telegram ;;
    8) clear; pt_run backup; pt_enter ;;
    9) clear; pt_run restore; pt_enter ;;
    # Potato's "Manages Domain Cloudflare" (Coming Soon there): the
    # domains of servers whose customers moved here.
    10) pt_run extra-domain ;;
    11) fe_warp ;;
    12) pt_run menu-routing outbounds ;;
    13) pt_run menu-routing rules ;;
    14) pt_run menu-routing check ;;
    15) pt_run status ;;
    16) pt_run menu-hardening ;;
    17) pt_run menu-host ;;
    18) pt_run menu-banner ;;
    19) pt_run menu-slowdns ;;
    20) pt_run menu-update ;;
    21) fe_info ;;
    22) fe_api ;;
    23) fe_antiabuse ;;
    24) pt_run menu-limitspeed ;;
    25) pt_back ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
