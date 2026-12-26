#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Shared common helpers (colors, validation, IO, Telegram)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Source this file:  . /usr/sbin/vpnauto/lib/common.sh
[[ -n "${__AS_COMMON_LOADED:-}" ]] && return 0
__AS_COMMON_LOADED=1

# Bash regex ranges ([0-9], [a-z]) follow the locale's collation: under
# en_US.UTF-8 (this server's, the services' and the API's) [0-9] also
# matched "٢" or "２" and [a-z] "é", so a value checked as a number could
# still break $(( )) further on (an account printed and sent to Telegram
# but never made). Collation is C wherever the panel runs; characters stay
# UTF-8 for the screens.
export LC_COLLATE=C
case "${LC_ALL:-}" in
  ""|C|POSIX|C.UTF-8|C.utf8) ;;
  *) export LC_ALL=C.UTF-8 ;;
esac

# --- Paths ---
export AS_ETC="/usr/sbin/vpnauto"
export AS_DB="${AS_ETC}/vpnauto.db"
export AS_DOMAIN_FILE="${AS_ETC}/domain"
export AS_BOTKEY="${AS_ETC}/bot.key"
export AS_CHATID="${AS_ETC}/client.id"
AS_LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export AS_LIBDIR

# --- Colors ---
export NC='\033[0m'
export RED='\033[0;31m'
export GREEN='\033[0;32m'
export YELLOW='\033[1;33m'
export BLUE='\033[0;34m'
export CYAN='\033[0;36m'
export WHITE='\033[1;37m'
export BICyan='\033[1;96m'
export BIWhite='\033[1;97m'

# --- The older menus' helpers, drawn Potato's way (see pt_* below):
# rules of 40 blinking cyan dashes, magenta titles, "   1.)  Option" ---
ui_width() { echo 40; }

ui_rep() { local ch="$1" n="$2" out=""; while (( n > 0 )); do out+="$ch"; ((n--)); done; printf '%s' "$out"; }

line() { pt_line; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
info()  { echo -e "${BLUE}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()   { echo -e "${RED}[ERROR]${NC} $1"; }

ui_rule() { pt_line; }
ui_edge() { pt_line; }

# A screen's title: magenta, centred between two rules.
ui_header() { pt_bhead "$1"; }
ui_sep()  { ui_rule; }
ui_foot() { ui_edge; }

ui_center() { echo -e " ${PT_TTL}$(pt_center "$1" 40)${NC}"; }

# A section of a menu: a blue bar, as Potato's.
ui_label() {
  local t="$1" n l r
  n=${#t}; (( n > 40 )) && { t="${t:0:40}"; n=40; }
  l=$(( (40 - n) / 2 )); r=$(( 40 - n - l ))
  printf ' %b%*s%s%*s%b\n' "$PT_SEC" "$l" "" "$t" "$r" "" "$NC"
}
ui_opt() { printf '%4s.)  %s\n' "$1" "$2"; }
ui_back() { echo ""; read -n 1 -s -r -p "$(echo -e " ${PT_TTL}Press any key for Back to Manage${NC}")"; }

ui_kv() {
  local label="$1" value="$2" vcol="${3:-$GREEN}"
  printf " %-12s : ${vcol}%s${NC}\n" "$label" "$value"
}

ui_status() { printf " %-12s : %b\n" "$1" "$2"; }

# --- Panel look (the layout of Potato Tunneling's menus) ---
# The brand shown in every box: the file ${AS_ETC}/brand (SET BRAND NAME in
# the main menu only switches how trial accounts use it, see brand_opt).
# Paths are read at call time, so a test that points AS_ETC elsewhere after
# sourcing this file does not touch the live ones.
brand_file() { echo "${AS_ETC}/brand"; }
get_brand() {
  local b="" f; f=$(brand_file)
  [[ -s "$f" ]] && b=$(head -c 64 "$f" | tr -d '\r\n')
  echo "${b:-vpnauto}"
}
# ---- Potato's look (Potato Tunneling) ----
# Colours as that panel prints them:
#   PT_DIV  the 40-dash rule of every screen     (blinking cyan on black)
#   PT_TTL  screen titles, the brand, prompts     (magenta)
#   PT_SEC  section bars inside a menu            (bold on blue)
#   PT_HDR  table headings, values to notice      (yellow)
#   PT_BOX  the main menu's box lines             (bold cyan)
#   PT_BAR  the main menu's brand bar             (bold, red background)
#   PT_NUM / PT_HAND  main menu numbers and the ☞ (blue / bold yellow)
#   PT_ON / PT_GOOD  main menu ON and GOOD        (bold yellow / bold green)
#   PT_VER / PT_LIC  version box values           (bold green / orange)
#   PT_GRAD the main menu's dashes, dark red to violet and back (256 colours)
export PT_DIV='\033[5;36;40m'
export PT_TTL='\033[0;35m'
export PT_SEC='\033[1;44m'
export PT_HDR='\033[0;33m'
export PT_BOX='\033[38;1;36m'
export PT_BAR='\033[1;44;41m'
export PT_NUM='\033[38;5;27m'
export PT_HAND='\033[38;1;33m'
export PT_ON='\033[38;1;33m'
export PT_GOOD='\033[38;1;32m'
export PT_VER='\033[38;1;32m'
export PT_LIC='\033[38;5;166m'
PT_GRAD="52 53 54 55 56 57 57 56 55 54 53 52"
# 40 em dashes, the rule of every screen.
PT_RULE="————————————————————————————————————————"
pt_line() { echo -e " ${PT_DIV}${PT_RULE}${NC}"; }
# TEXT centred in WIDTH columns (counts characters, not bytes).
pt_center() {
  local t="$1" w="${2:-41}" n pad
  n=${#t}; (( n > w )) && { t="${t:0:w}"; n=$w; }
  pad=$(( (w - n) / 2 ))
  printf '%*s%s' "$pad" "" "$t"
}
# The brand row of every screen but the menus':
#  ————————————————————————————————————————
# |               vpnauto                |
#  ————————————————————————————————————————
pt_brand() {
  local b n l r
  b=$(get_brand); n=${#b}; (( n > 40 )) && { b="${b:0:40}"; n=40; }
  l=$(( (40 - n) / 2 )); r=$(( 40 - n - l ))
  pt_line
  printf "${PT_DIV}|%*s${PT_TTL}%s${PT_DIV}%*s|${NC}\n" "$l" "" "$b" "$r" ""
  pt_line
}
# The tables' rule: 53 "=" (account lists and pickers).
pt_eq() { echo -e " ${PT_DIV}=====================================================${NC}"; }
# "Total Account: N user" under a table.
pt_total() { echo -e "     ${PT_HDR}Total Account: ${GREEN}${1} ${PT_HDR}user${NC}"; }
# A title (magenta, centred over the rule), then the rule.
pt_title() { echo -e "${PT_TTL}$(pt_center "$1")${NC}"; pt_line; }
# " LABEL<pad> : VALUE" with the label padded to WIDTH (default 13).
pt_kv() { printf " %-${3:-13}s : %s\n" "$1" "$2"; }
# Screens end with this (Potato's wording and colour).
pt_enter() { echo ""; read -r -p "$(echo -e " ${PT_TTL}Press Enter for Back to Manage${NC}")" _; }

# ISP and city of this server, looked up once a week (cached), as JSON:
# {"isp": "...", "city": "...", "region": "...", "country": "..."}.
server_geo() {
  local age=999999999 j f="${AS_ETC}/geo.json"
  [[ -f "$f" ]] && age=$(( $(date +%s) - $(stat -c %Y "$f") ))
  if (( age > 7 * 86400 )) && [[ -w "$AS_ETC" ]]; then
    j=$(curl -4 -fsS --max-time 4 https://ipinfo.io/json 2>/dev/null \
        | jq -c '{isp: ((.org // "") | sub("^AS[0-9]+ "; "")), city: (.city // ""),
                  region: (.region // ""), country: (.country // "")}' 2>/dev/null)
    # Written even when the lookup failed, so a failure is retried next week,
    # not on every call.
    [[ -n "$j" ]] || j='{"isp":"","city":"","region":"","country":""}'
    ( umask 022; printf '%s\n' "$j" >"${f}.tmp" && mv -f "${f}.tmp" "$f" ) 2>/dev/null
  fi
  jq -ce 'objects' "$f" 2>/dev/null || echo '{"isp":"","city":"","region":"","country":""}'
}
server_isp()  { server_geo | jq -r '.isp // ""'; }
server_city() { server_geo | jq -r '.city // ""'; }

# Box padding counts characters (${#var}): use C.UTF-8 when the session's
# locale is not UTF-8 (a root login often has none). Menus call it first.
pt_locale() {
  [[ "$(locale charmap 2>/dev/null)" == "UTF-8" ]] && return 0
  locale -a 2>/dev/null | grep -qix 'c.utf-\{0,1\}8' && export LC_ALL=C.UTF-8
  return 0
}
# TEXT with this file's colour codes ("\033[...m") made real. Any other
# backslash stays as typed: names, domains and ISPs are printed as they are.
# _pt_prep TEXT sets PT_S (colours real) and PT_P (no colours) without a
# subshell: a menu draws many rows.
_pt_prep() {
  local re=$'\033''\[[0-9;]*m'
  PT_S="${1//\\033/$'\033'}"; PT_P="$PT_S"
  while [[ "$PT_P" =~ $re ]]; do PT_P="${PT_P/"${BASH_REMATCH[0]}"/}"; done
}
pt_esc() { _pt_prep "$1"; printf '%s' "$PT_S"; }
pt_plain() { _pt_prep "$1"; printf '%s' "$PT_P"; }
# Visible length of TEXT (colours left out).
pt_vlen() { _pt_prep "$1"; echo "${#PT_P}"; }
# TEXT padded to WIDTH visible characters (cut, colours dropped, if longer),
# in PT_F; pt_fit prints it.
_pt_fit() {
  local pad
  _pt_prep "$1"
  if (( ${#PT_P} > $2 )); then PT_F="${PT_P:0:$2}"; return 0; fi
  printf -v pad '%*s' $(( $2 - ${#PT_P} )) ''
  PT_F="${PT_S}${pad}"
}
pt_fit() { _pt_fit "$1" "$2"; printf '%s' "$PT_F"; }
pt_rep() { local s; printf -v s '%*s' "$2" ''; printf '%s' "${s// /$1}"; }

# ---- The main menu's boxes: 51 columns with the borders, so a phone held
# upright shows them whole ----
#   ┌──────┐  pt_mtop        │ text │  pt_mrow
#   └──────┘  pt_mbot        │ text     pt_mleft (no right border)
PT_BW=49
_pt_hline() { # LEFT RIGHT WIDTH INDENT
  local s; printf -v s '%*s' "$3" ''
  printf '%s%s%s%s%s%s\n' "$4" "${PT_BOX//\\033/$'\033'}" "$1" "${s// /─}" "$2" "${NC//\\033/$'\033'}"
}
# pt_mtop / pt_mbot [WIDTH] [INDENT]
# shellcheck disable=SC2120 # menu.sh passes WIDTH and INDENT
pt_mtop() { _pt_hline ┌ ┐ "${1:-$PT_BW}" "${2:-}"; }
# shellcheck disable=SC2120
pt_mbot() { _pt_hline └ ┘ "${1:-$PT_BW}" "${2:-}"; }
# pt_mrow TEXT [WIDTH] [INDENT]: │TEXT<pad>│
pt_mrow() {
  local b="${PT_BOX//\\033/$'\033'}│${NC//\\033/$'\033'}"
  _pt_fit "$1" "${2:-$PT_BW}"
  printf '%s%s%s%s\n' "${3:-}" "$b" "$PT_F" "$b"
}
# pt_mleft TEXT [INDENT]: │TEXT, no right border (values of any length).
pt_mleft() { _pt_prep "$1"; printf '%s%s│%s%s\n' "${2:-}" "${PT_BOX//\\033/$'\033'}" "${NC//\\033/$'\033'}" "$PT_S"; }
# pt_grad N: N dashes in the main menu's gradient, three per colour.
pt_grad() {
  local n="$1" per=$(( ${1} >= 48 ? 4 : 3 )) c out="" k
  for c in $PT_GRAD; do
    (( n <= 0 )) && break
    k=$(( n < per ? n : per ))
    out+=$'\033'"[38;5;${c}m$(pt_rep — "$k")"$'\033[0m'; n=$(( n - k ))
  done
  (( n > 0 )) && out+=$'\033'"[38;5;52m$(pt_rep — "$n")"$'\033[0m'
  printf '%s' "$out"
}
# The main menu's brand bar: │ BRAND (upper case, red bar) │
pt_mbar() {
  local b n l r
  b=$(get_brand); b="${b^^}"; n=${#b}; (( n > 47 )) && { b="${b:0:47}"; n=47; }
  l=$(( (47 - n) / 2 )); r=$(( 47 - n - l ))
  pt_mtop
  printf '%s│%s %s%*s%s%*s%s %s│%s\n' "$(pt_esc "$PT_BOX")" "$(pt_esc "$NC")" "$(pt_esc "$PT_BAR")" \
    "$l" "" "$b" "$r" "" "$(pt_esc "$NC")" "$(pt_esc "$PT_BOX")" "$(pt_esc "$NC")"
  pt_mbot
}

# ---- Every other screen, Potato's way: rules, a magenta title,
# blue section bars, options as "  1.)  Create" ----
# The calls keep the names they had when screens were boxes:
#   pt_btop        (nothing: the title's rule opens the list)
#   pt_bopt N TXT  "   1.)  Create"            pt_brow TEXT   " TEXT"
#   pt_bsep [T]    the rule, or a section bar  pt_bbot        the closing rule
# shellcheck disable=SC2120 # WIDTH/INDENT: kept for older callers
pt_btop() { :; }
# shellcheck disable=SC2120
pt_bbot() { pt_line; }
pt_brow() { _pt_prep "$1"; printf ' %s\n' "$PT_S"; }
pt_bleft() { _pt_prep "$1"; printf '%s %s\n' "${2:-}" "$PT_S"; }
# pt_bcenter TEXT: TEXT centred over the rule.
pt_bcenter() {
  local n l
  n=$(pt_vlen "$1"); (( n > 40 )) && n=40
  l=$(( (40 - n) / 2 ))
  pt_brow "$(printf '%*s' "$l" "")$1"
}
# pt_bsep [TITLE]: the rule; with a title, the rule, a blue section bar
# (40 columns) and the rule again.
# Potato places a few of its titles by hand, one column off the
# centre ("LOCK & UNLOCK"): LEFT, when given, is the padding before TEXT.
pt_bsep() {
  local t="${1:-}" n l r
  pt_line
  [[ -n "$t" ]] || return 0
  n=${#t}; (( n > 40 )) && { t="${t:0:40}"; n=40; }
  l=$(( (40 - n) / 2 ))
  [[ "${2:-}" =~ ^[0-9]+$ ]] && (( $2 <= 40 - n )) && l=$2
  r=$(( 40 - n - l ))
  printf ' %s%*s%s%*s%s\n' "$(pt_esc "$PT_SEC")" "$l" "" "$t" "$r" "" "$(pt_esc "$NC")"
  pt_line
}
# pt_bhead TEXT [LEFT]: a magenta title between two rules (LEFT: as pt_bsep).
pt_bhead() {
  pt_line
  if [[ "${2:-}" =~ ^[0-9]+$ ]]; then printf ' %b%*s%s%b\n' "$PT_TTL" "$2" "" "$1" "$NC"
  else echo -e " ${PT_TTL}$(pt_center "$1" 40)${NC}"; fi
  pt_line
}
# The top of a screen: a blank line (as on Potato), the brand
# row, then the screen's title.
pt_screen() {
  clear; echo ""; pt_brand
  [[ -n "${1:-}" ]] && { echo -e " ${PT_TTL}$(pt_center "$1" 40)${NC}"; pt_line; }
  return 0
}
# The top of a menu (SSH, VMESS, FEATURES ...): its title alone.
pt_mscreen() { clear; pt_bhead "$1" "${2:-}"; echo ""; }
# pt_bopt N LABEL: "   1.)  LABEL" (" 10.)" from two digits on); a blank
# line follows Exit, as on Potato.
pt_opt() { printf '%4s.)  %s' "$1" "$2"; }
pt_bopt() { pt_opt "$1" "$2"; echo; [[ "$1" == x ]] && echo; return 0; }

# Reading answers. End-of-file (no terminal, stdin closed) ends the script
# at once: an empty answer must never loop or open another menu (that is
# how a menu once forked itself until the host could not start a session).
#
# A terminal's own replies (Device Attributes "ESC [ ? 61;4;...c", cursor
# reports "ESC [ 12;5 R", DECREQTPARM "ESC [ 1;1;128;128;1;0x") can arrive
# while a menu waits and land in the answer, so "6" is read as
# "661;4;6;7;...;52c" and every choice was "Please enter an correct
# number". The owner reported the loop on 2026-12-11.
#
# The replies a terminal sends on its own, escape removed. Kept as whole
# strings on purpose: telling "the owner pressed 6 and the reply followed"
# ("661;4;6;...;52c") apart from "the reply arrived alone" ("61;4;6;...;52c")
# is only possible by comparing against the reply itself. A shape test alone
# cannot do it - both match "many numbers joined by ;".
PT_NOISE_KNOWN='61;4;6;7;14;21;22;23;24;28;32;42;52c'
PT_NOISE_KNOWN+='|1;1;128;128;1;0x'
PT_NOISE_KNOWN+='|1;2;6;9;15;18;21;22;29c'
PT_NOISE_KNOWN+='|64;1;2;4;6;9;15;16;17;18;21;22;28c'
PT_NOISE_KNOWN+='|0;95;0c'

# pt_noise_known TEXT: is TEXT one of those replies, or several of them
# glued together ("61;4;...;52c61;4;...;52c")? This is the strict test, and
# it is the one used to decide whether a remainder is the terminal talking.
# A loose "many numbers joined by ;" shape is NOT enough: "661;4;...;52c"
# matches that shape too, and reading it as noise is exactly the bug - it
# swallows the 6 the owner pressed along with the reply that followed it.
pt_noise_known() {
  local re="^(${PT_NOISE_KNOWN})((${PT_NOISE_KNOWN}))*$"
  [[ "$1" =~ $re ]]
}

# pt_noise_only TEXT: the loose test, for telling the owner that a prompt
# is being repeated because the terminal is talking. Not used to decide
# what to keep.
pt_noise_only() {
  # The patterns are kept in variables: an unquoted ";" inside [[ =~ ]] ends
  # the command and bash reports a syntax error (seen 2026-12-11).
  local re_long='^[0-9]+(;[0-9]+){3,}[cxR]$' re_cpr='^[0-9]+;[0-9]+R$'
  [[ "$1" == *\;* ]] || return 1
  pt_noise_known "$1" && return 0
  [[ "$1" =~ $re_long ]] && return 0
  # A cursor position report is only two numbers ("12;5R"). The R ending is
  # what marks it; no menu answer ends in R.
  [[ "$1" =~ $re_cpr ]] && return 0
  return 1
}

# pt_clean_reply TEXT [MAX]: TEXT with escape sequences and with a terminal
# reply taken out. Printed on stdout; exit status 2 when TEXT was nothing
# but a reply (nothing of the owner's own is in it).
#
# A reply can arrive glued to the keystroke, so the answer is peeled off the
# front, longest first, and only what is left may be a reply:
#
#   "1061;4;6;...;52c"  the owner pressed 10  -> "10", remainder is a reply
#   "661;4;6;...;52c"   the owner pressed 6   -> "66" is not an option
#                                              (MAX is 10), so -> "6"
#
# Longest first matters: shortest first would read "1061;4;..." as "1" with
# "061;4;..." left over, which is also a valid-looking reply, and the owner
# would land in the wrong menu. Stripping the reply with one greedy
# substitution is what broke it before - "s/[0-9]+(;[0-9]+){3,}[cxR]//g"
# eats the leading digits too, because "661;4;...;52c" matches as a whole.
pt_clean_reply() {
  local v="$1" max="${2:-}" i pre rest re
  if [[ "$v" == *$'\e'* ]]; then
    v=$(printf '%s' "$v" | sed -E 's/\x1b\[[0-9;?]*[ -\/]*[@-~]//g; s/\x1b[()][A-Za-z0-9]//g; s/\x1b[=>]//g; s/\x1b//g')
  fi
  [[ "$v" == *\;* ]] || { printf '%s' "$v"; return 0; }

  # The answer is peeled off the front, longest first, and the remainder has
  # to BE a reply the terminal is known to send - not merely look like one.
  # "661;4;6;...;52c" is the owner pressing 6 and the reply arriving right
  # after; "61;4;6;...;52c" alone is the reply with no keystroke in it.
  for (( i = 2; i >= 1; i-- )); do
    (( ${#v} > i )) || continue
    pre="${v:0:i}"; rest="${v:i}"
    [[ "$pre" =~ ^([0-9]{1,2}|[xX])$ ]] || continue
    pt_noise_known "$rest" || continue
    [[ -z "$max" || "$pre" =~ ^[xX]$ || "$pre" -le "$max" ]] || continue
    printf '%s' "$pre"; return 0
  done

  # Nothing of the owner's own: the answer was the reply, nothing else.
  pt_noise_known "$v" && { printf ''; return 2; }

  # A reply glued on either side, with a value that is not a menu option
  # (a token, a domain). Only the exact replies are taken out, so a leading
  # digit is never eaten by a greedy match.
  re="(${PT_NOISE_KNOWN})"
  v=$(printf '%s' "$v" | sed -E "s@${re}@@g")
  printf '%s' "$v"
}

# pt_drain: throw away input that is already waiting. Called only once a
# terminal reply has actually been seen (PT_NOISY), so ordinary typing -
# including typing ahead - is never eaten.
pt_drain() {
  [[ -t 0 ]] || return 0
  local _junk
  while IFS= read -r -t 0.05 _junk 2>/dev/null; do :; done
}

# pt_ask PROMPT VAR [MAX]
#
# The owner's report on 2026-12-11: pressing 6 printed
# "61;4;6;7;14;21;22;23;24;28;32;42;52c" over and over and the menu kept
# saying "Please enter an correct number". The terminal sends that reply
# (Device Attributes) by itself and it lands in the answer. Stripping it was
# already tried, but when the answer was nothing BUT the reply the stripped
# result was empty - and an empty answer is a wrong answer, so the menu
# complained, the owner pressed 6 again, a fresh reply arrived, and it went
# round for ever.
#
# Now a reply is told apart from a real answer, and only a reply makes the
# prompt come back quietly: no error line, no one-second pause, and input
# already waiting is dropped first. An answer that was empty to begin with
# is left alone - a bare Enter is a real answer for prompts such as
# "New Domain".
pt_ask() {
  local var="$2" max="${3:-}" raw v tries=0
  [[ -n "${PT_NOISY:-}" ]] && pt_drain
  while :; do
    printf '%s' "$1"
    read -r "$var" || { echo; exit 0; }
    raw="${!var}"
    v="$(pt_clean_reply "$raw" "$max")"
    if [[ -n "$raw" && -z "$v" ]] && pt_noise_only "${raw//[[:space:]]/}"; then
      PT_NOISY=1
      pt_drain
      (( tries++ < 5 )) && continue
    fi
    printf -v "$var" '%s' "$v"
    [[ "$raw" != "$v" ]] && PT_NOISY=1
    return 0
  done
}
# pt_choice MAX: the menu prompt; the answer is in REPLY_OPT.
pt_choice() {
  pt_ask " Select From Options [1-${1} or x] : " REPLY_OPT "$1"
  pt_opt_clean "$1"
}
# pt_opt_clean [MAX]: REPLY_OPT without spaces and without a terminal reply.
pt_opt_clean() {
  local r
  r="$(pt_clean_reply "${REPLY_OPT//[[:space:]]/}" "${1:-}")"
  REPLY_OPT="$r"
}
pt_wrong() { echo -e " ${RED}Please enter an correct number${NC}"; sleep 1; }
# pt_yes PROMPT: true for y/Y (anything else, Enter included, is no).
pt_yes() { local a; pt_ask "$1" a; [[ "$a" =~ ^[Yy]$ ]]; }

# Menu flow. A menu that runs other screens as children calls
# pt_menu_start first. "Back to Menu" in a child then returns to the menu
# that opened it, and "Exit" (status PT_EXIT) closes every menu up to the
# shell; started from a shell, Back opens the main menu and Exit leaves.
# The main menu exports PT_MENU and FEATURES PT_FEATURES: the older screens
# end by running "menu" or "menu-system", which then return at once to the
# menu already open instead of starting a second one inside them.
PT_EXIT=99
# A screen that has printed its own goodbye ends every menu with this one:
# the menus above it leave without printing theirs.
PT_EXIT_SILENT=98
pt_menu_start() { PT_IS_CHILD="${PT_PARENT:-}"; export PT_PARENT=$$; }
# pt_run CMD [ARGS]: run a screen; an Exit chosen in it exits here too.
pt_run() {
  "$@"; local rc=$?
  (( rc == PT_EXIT )) && pt_exit
  if (( rc == PT_EXIT_SILENT )); then [[ -n "${PT_IS_CHILD:-}" ]] && exit "$PT_EXIT_SILENT"; exit 0; fi
  return "$rc"
}
pt_exit() {
  [[ -n "${PT_IS_CHILD:-}" ]] && exit "$PT_EXIT"
  pt_line
  echo -e "      ${PT_TTL}Terimakasih sudah menggunakan-"
  echo -e "         Script Credit by $(get_brand)${NC}"
  pt_line
  exit 0
}
# pt_back [MENU]: back to the menu that opened this one, else start MENU
# (default: the main menu).
pt_back() {
  [[ -n "${PT_IS_CHILD:-}" ]] && exit 0
  unset PT_PARENT PT_MENU PT_FEATURES
  exec "${1:-menu}"
}

# "11 Dec,2026" for an epoch; "-" for anything else.
pt_date() {
  if [[ "$1" =~ ^[0-9]{1,12}$ ]]; then LC_ALL=C date -d "@$1" '+%d %b,%Y'; else echo "-"; fi
}
# Traffic as the account lists show it: "4.4GB", "620MB", "12KB", "0B".
pt_size() {
  local b="$1"; [[ "$b" =~ ^[0-9]{1,20}$ ]] || b=0
  awk -v b="$b" 'BEGIN { if (b >= 1073741824) printf "%.1fGB", b / 1073741824
                         else if (b >= 1048576) printf "%dMB", b / 1048576
                         else if (b >= 1024) printf "%dKB", b / 1024
                         else printf "%dB", b }'
}
# The panel's version: the short commit installed (menu-update records it).
pt_version() {
  local c; c=$(head -c 64 "${AS_ETC}/.commit" 2>/dev/null | tr -dc '0-9a-f')
  echo "${c:0:7}"
}

# How long an account that went over its Limit IP stays locked, in minutes
# (main menu -> SET REDUCE/TIME). limit-ip-ssh and limit-ip-xray read it on
# every run; 15 when the file is missing or holds anything else.
pt_ban_file() { echo "${AS_ETC}/iplimit-ban-min"; }
pt_ban_min() {
  local m="" f; f=$(pt_ban_file)
  [[ -s "$f" ]] && m=$(head -c 16 "$f" 2>/dev/null | tr -dc '0-9')
  if [[ "$m" =~ ^[0-9]{1,4}$ ]] && (( 10#$m >= 1 && 10#$m <= 1440 )); then
    echo $(( 10#$m ))
  else
    echo 15
  fi
}

# --- IP whitelist ("banwhite") -------------------------------------------
# Addresses that never count towards a customer's Limit IP. The owner's own
# office or warnet is the case this exists for: everyone there leaves by one
# address, so a customer with Limit 1 who logs in from there would look like
# a shared account and be locked out of their own connection.
#
# One address per line in ${AS_ETC}/whitelist-ip. A line may be a plain
# address or a range in CIDR form, and "#" starts a comment, so the file can
# carry a note about why an entry is there. Blank lines are ignored.
#
# The match is done with Python's ipaddress module: it handles IPv4, IPv6
# and the "::ffff:1.2.3.4" form that a dual-stack socket reports, and it
# cannot be confused by a hostname or a malformed line - a bad entry simply
# never matches instead of matching everything.
pt_white_file() { echo "${AS_ETC}/whitelist-ip"; }

# Print the usable lines of the whitelist (no comments, no blanks).
pt_white_list() {
  local f; f=$(pt_white_file)
  [[ -s "$f" ]] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | tr -d ' \t\r'
}

# pt_white_match ADDRESS [FILE]: true when ADDRESS is on the whitelist.
# Reads the list once per call; callers that test many addresses should use
# pt_white_load and pt_white_is instead.
pt_white_match() {
  local list; list=$(pt_white_list)
  [[ -n "$list" ]] || return 1
  pt_white_is "$1" "$list"
}

# pt_white_is ADDRESS LIST: the actual test, LIST as one string of entries
# separated by newlines. Kept apart from the file so a caller can load the
# list once and test every address of a run against it.
pt_white_is() {
  [[ -n "$1" && -n "$2" ]] || return 1
  python3 -I -c '
import ipaddress, sys
try:
    addr = ipaddress.ip_address(sys.argv[1].replace("::ffff:", ""))
except ValueError:
    sys.exit(1)
for line in sys.argv[2].split("\n"):
    line = line.strip()
    if not line:
        continue
    try:
        if "/" in line:
            net = ipaddress.ip_network(line, strict=False)
            # Compare the versions first: "addr in net" raises TypeError
            # when one side is IPv4 and the other IPv6, and TypeError is not
            # a ValueError, so it would leave this loop with a traceback and
            # the entries after it would never be tested. A list holding
            # both families is normal (an IPv6 block and an IPv4 address).
            if net.version == addr.version and addr in net:
                sys.exit(0)
        elif addr == ipaddress.ip_address(line.replace("::ffff:", "")):
            sys.exit(0)
    except ValueError:
        # A malformed entry is skipped, not fatal: one typo in the file must
        # not stop the others from working.
        continue
sys.exit(1)
' "$1" "$2" 2>/dev/null
}

# Load the whitelist into PT_WHITE once (empty when there is none), so a run
# over hundreds of sessions does not re-read the file for every address.
pt_white_load() {
  PT_WHITE=$(pt_white_list)
  export PT_WHITE
}

# pt_white_test ADDRESS: uses PT_WHITE when it has been loaded, else reads
# the file. This is what the limit scripts call.
pt_white_test() {
  if [[ -n "${PT_WHITE:-}" ]]; then
    pt_white_is "$1" "$PT_WHITE"
  else
    pt_white_match "$1"
  fi
}

# pt_white_count: how many entries the file holds (for the menu to show).
pt_white_count() {
  local n; n=$(pt_white_list | grep -c . 2>/dev/null)
  echo "${n:-0}"
}

# pt_white_drop: a filter for pipelines. Reads "KEY ADDRESS" lines and
# prints only the ones whose address is NOT whitelisted, so the caller can
# count what is left. Xray's limit script counts addresses inside awk and
# would otherwise need the CIDR logic written a second time in awk; this
# keeps one implementation of the match.
pt_white_drop() {
  local list="${PT_WHITE:-$(pt_white_list)}"
  [[ -n "$list" ]] || { cat; return 0; }
  PT_WHITE_DROP="$list" python3 -I -c '
import ipaddress, os, sys
nets, addrs = [], set()
for line in os.environ.get("PT_WHITE_DROP", "").split("\n"):
    line = line.strip()
    if not line:
        continue
    try:
        if "/" in line:
            nets.append(ipaddress.ip_network(line, strict=False))
        else:
            addrs.add(ipaddress.ip_address(line.replace("::ffff:", "")))
    except ValueError:
        continue
for raw in sys.stdin:
    parts = raw.split()
    if not parts:
        continue
    cand = parts[-1]
    try:
        a = ipaddress.ip_address(cand.replace("::ffff:", ""))
    except ValueError:
        sys.stdout.write(raw)
        continue
    # "a in net" raises TypeError when one is IPv4 and the other IPv6, so
    # the versions are compared first: a v4 address can never be inside a
    # v6 range, and the list may hold both.
    hit = a in addrs
    if not hit:
        for n in nets:
            if n.version == a.version and a in n:
                hit = True
                break
    if hit:
        continue
    sys.stdout.write(raw)
' 2>/dev/null
}

# --- Service status helpers ---
svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

svc_badge() {
  if svc_active "$1"; then echo -e "${GREEN}[ ON ]${NC}"; else echo -e "${RED}[ OFF ]${NC}"; fi
}

ssh_stack_badge() {
  local a=0 b=0
  svc_active dropbear && a=1
  svc_active ssh-ws  && b=1
  if   (( a==1 && b==1 )); then echo -e "${GREEN}[ ON ]${NC}"
  elif (( a==1 || b==1 )); then echo -e "${YELLOW}[ WARN ]${NC}"
  else echo -e "${RED}[ OFF ]${NC}"
  fi
}

# --- Domain / IP ---
get_domain() { cat "$AS_DOMAIN_FILE" 2>/dev/null || echo "not set"; }
get_ip() {
  if [[ -s /root/.ip ]]; then cat /root/.ip
  else hostname -I | awk '{print $1}'
  fi
}

# Public IPv4 of this server, for anything a CLIENT has to type (config links,
# subscription text). Deliberately IPv4-only: "curl ifconfig.me" returns the
# IPv6 address on a dual-stack host, and an IPv6 address in a client config is
# useless on networks that are IPv4-only. Never invents a value: falls back to
# the local route, then to the first IPv4 of hostname -I.
get_public_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip=$(curl -4 -s --max-time 6 ifconfig.me 2>/dev/null | tr -d '[:space:]')
  fi
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)
  fi
  if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
  fi
  echo "$ip"
}

# Cloudflare's published ranges (www.cloudflare.com/ips-v4, ips-v6).
# A customer behind the CDN (WS over the CDN) reaches this server from many
# edge addresses at once (seen: one account, about 200 in a minute), so an
# IP limit counts them as one.
AS_CDN4="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
  108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17
  162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
AS_CDN6="2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32
  2a06:98c0::/29 2c0f:f248::/32"
# awk functions for the same test: is_cdn(ADDR) is 1 for a Cloudflare
# address. Use: awk -v cdn4="$AS_CDN4" -v cdn6="$AS_CDN6" "${AS_CDN_AWK}"'...'
# (every IPv6 range is /32 or wider, so the first 32 bits decide; no {n,m}
# in the regexes: older mawk has no intervals).
AS_CDN_AWK='
function cdn_hex(s,   i, v) { v = 0; s = tolower(s)
  for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
  return v }
function cdn_v4(a,   o) { if (split(a, o, ".") != 4) return -1
  return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
function cdn_v6(a,   h) { if (a !~ /^[0-9a-fA-F]+:[0-9a-fA-F]*:/) return -1
  split(a, h, ":"); if (length(h[1]) > 4 || length(h[2]) > 4) return -1
  return cdn_hex(h[1]) * 65536 + cdn_hex(h[2]) }
function cdn_load(list, v6,   p, i, n, q) { n = split(list, p, /[ \t\n,]+/)
  for (i = 1; i <= n; i++) { if (p[i] == "" || split(p[i], q, "/") != 2) continue
    cdn_n++; cdn_net[cdn_n] = v6 ? cdn_v6(q[1]) : cdn_v4(q[1]); cdn_blk[cdn_n] = 2 ^ (32 - q[2]); cdn_six[cdn_n] = v6 } }
function is_cdn(a,   x, v6, i) {
  if (!cdn_ready) { cdn_ready = 1; cdn_load(cdn4, 0); cdn_load(cdn6, 1) }
  sub(/^::ffff:/, "", a)
  if (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { v6 = 0; x = cdn_v4(a) }
  else if (a ~ /:/) { v6 = 1; x = cdn_v6(a) } else return 0
  if (x < 0) return 0
  for (i = 1; i <= cdn_n; i++)
    if (cdn_six[i] == v6 && int(x / cdn_blk[i]) == int(cdn_net[i] / cdn_blk[i])) return 1
  return 0 }
'

# --- Validation ---
valid_username() { [[ "$1" =~ ^[a-zA-Z0-9_]{3,32}$ ]]; }
valid_prefix()   { [[ "$1" =~ ^[a-zA-Z0-9_]{1,16}$ ]]; }
valid_number()   { [[ "$1" =~ ^[0-9]+$ ]]; }
# 10#: a leading zero must not make bash read the value as octal ("010" was
# 8 days, "08" was an error).
valid_days()     { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 3650 )); }
valid_duration() { [[ "$1" =~ ^[0-9]{1,6}[mhd]$ ]] && (( 10#${1%?} > 0 )); }
# Rule for a NEW password (create, trial). The character set keeps it safe
# in chpasswd, JSON, HTML, URLs and HTTP Custom's "host:port@user:pass".
# Secrets already stored in the database are not re-checked against it.
valid_password() { [[ "$1" =~ ^[A-Za-z0-9._-]{3,64}$ ]]; }
export PASSWORD_RULE="3-64 characters: letters, numbers, . _ -"
valid_domain()   { [[ "$1" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; }

gen_pass() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-10}"; }

# Trial accounts, as on Potato: "trial" and 5 letters/digits,
# an 8-character password. Main menu 8 (SET BRAND NAME) switches in
# ${AS_ETC}/brand.conf change that: WITH_USER=on puts the brand in place
# of "trial", BRAND_NAME=on makes the password the brand and 4 digits.
brand_conf() { echo "${AS_ETC}/brand.conf"; }
brand_opt() { [[ "$(sed -n "s/^${1}=//p" "$(brand_conf)" 2>/dev/null | tail -1)" == on ]]; }
# brand_set KEY on|off
brand_set() {
  local f t; f=$(brand_conf)
  t=$(mktemp "${f}.XXXXXX") || return 1
  { grep -v "^${1}=" "$f" 2>/dev/null; echo "${1}=${2}"; } >"$t" && chmod 644 "$t" && mv -f "$t" "$f"
}
# The brand as letters and digits only, at most N (default 12) of them.
brand_word() { local b; b=$(get_brand | tr -dc 'A-Za-z0-9'); echo "${b:0:${1:-12}}"; }
trial_user() {
  local p=trial w
  w=$(brand_word 10)
  brand_opt WITH_USER && (( ${#w} >= 2 )) && p="${w,,}"
  printf '%s%s\n' "$p" "$(tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 5)"
}
trial_pass() {
  local w; w=$(brand_word 12)
  if brand_opt BRAND_NAME && (( ${#w} >= 2 )); then
    printf '%s%s\n' "$w" "$(tr -dc '0-9' </dev/urandom 2>/dev/null | head -c 4)"
  else
    gen_pass 8; echo
  fi
}

# Known sha256 of the third-party binaries downloaded at install time; they
# run as root. udp-custom: http-custom/udp-custom commit fcf8392 (the
# Potato's UDP Custom server, amd64 only). dnstt-server:
# upstream v1.20260501.0 built by this project (bin/dnstt/README.md),
# used on arm64 (amd64 build kept for rollback); amd64 runs ePro's SlowDNS
# server (bin/epro/README.md).
# A file that no longer matches is refused: a changed upload needs a new
# release of this project, not a silent swap. (Same table in install.sh.)
asset_sha256() {
  case "$1" in
    udp-custom-linux-amd64)   echo "2a1b5584c7947feb5a02e847e09795751024f63ce7137a353c2b9c2a4282d636" ;;
    # ePro Dev Team's SlowDNS server for HTTP Custom 8.1.5.942 (bin/epro/README.md)
    slowdns-epro-linux-amd64) echo "4a455c89e219cc7d045beaf425f3870a023056bbe593aeb9be55f2f2948f98b7" ;;
    dnstt-server-linux-amd64) echo "5d8cbd72abf12bd04a50649204d9013605eb35213ffc508c8909d5254d349493" ;;
    dnstt-server-linux-arm64) echo "463e5f56bbb21c74028bbd32b9c22f9a3a5e52a3120f92e51a8c5dd6e6bff2d2" ;;
    # vpnauto/sshws commit 700acbd: the wild-HTTP engine (pure C), amd64
    ssh-ws-wild-amd64)        echo "44fa934d1c5dc147f243cae35332aeb3ebb24e792d6c58b7b292b29238ad081a" ;;
    *) return 1 ;;
  esac
}
# True when FILE has the known checksum of release asset NAME.
asset_ok() {
  local want
  want=$(asset_sha256 "$2") || return 1
  [[ "$(sha256sum <"$1" 2>/dev/null | cut -c1-64)" == "$want" ]]
}

ensure_nologin_shell() {
  local sh=""
  if [[ -x /usr/sbin/nologin ]]; then sh=/usr/sbin/nologin
  elif [[ -x /sbin/nologin ]]; then sh=/sbin/nologin
  fi
  [[ -z "$sh" ]] && { echo ""; return 1; }
  touch /etc/shells 2>/dev/null
  grep -qxF "$sh" /etc/shells 2>/dev/null || echo "$sh" >> /etc/shells
  if [[ "$sh" == /usr/sbin/nologin ]] && [[ -e /sbin/nologin ]]; then
    grep -qxF "/sbin/nologin" /etc/shells 2>/dev/null || echo "/sbin/nologin" >> /etc/shells
  fi
  echo "$sh"
  return 0
}

duration_to_seconds() {
  local v="${1%?}" u="${1: -1}"
  [[ "$v" =~ ^[0-9]+$ ]] || { echo 0; return; }
  case "$u" in
    m) echo $(( 10#$v * 60 ));;
    h) echo $(( 10#$v * 3600 ));;
    d) echo $(( 10#$v * 86400 ));;
    *) echo 0;;
  esac
}

# --- Telegram ---
tg_is_configured() {
  [[ -s "$AS_BOTKEY" && -s "$AS_CHATID" ]]
}

# Quote a value for a curl config file (curl --config -), so that tokens,
# passwords and message text go to curl on stdin instead of its command
# line, where any local process can read them in /proc.
curl_cfg_quote() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}

# The replacements are quoted: since bash 5.2 (patsub_replacement) an
# unquoted "&" there stands for the matched text, so "<" became "<lt;".
html_escape() {
  local s="$1"
  s=${s//&/"&amp;"}
  s=${s//</"&lt;"}
  s=${s//>/"&gt;"}
  printf '%s' "$s"
}

_tg_raw() {
  local body="$1" mode="$2" token chat
  token=$(cat "$AS_BOTKEY" 2>/dev/null)
  chat=$(cat "$AS_CHATID" 2>/dev/null)
  [[ -z "$token" || -z "$chat" ]] && return 1
  {
    printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${token}/sendMessage")"
    printf 'data = %s\n' "$(curl_cfg_quote "chat_id=${chat}")"
    printf 'data = "disable_web_page_preview=true"\n'
    [[ -n "$mode" ]] && printf 'data = %s\n' "$(curl_cfg_quote "parse_mode=${mode}")"
    printf 'data-urlencode = %s\n' "$(curl_cfg_quote "text=${body}")"
  } | curl -s --connect-timeout 5 --max-time 15 -X POST --config - 2>/dev/null
}

# Capped: the minute jobs send these, and a flood wait of many minutes
# would hold back every job after them (expiry, quota, locks).
_tg_retry_after() {
  local n; n=$(printf '%s' "$1" | grep -o '"retry_after":[0-9]\+' | grep -o '[0-9]\+')
  [[ "$n" =~ ^[0-9]+$ ]] || n=2
  (( 10#$n > 30 )) && n=30
  echo "$n"
}

# Telegram refuses a message over 4096 characters. A longer one (an Xray
# account with a link per transport) goes out in parts, split between lines:
# every line of these messages closes the HTML tags it opens.
tg_send() {
  local text="$1" chunk="" line rc=0
  tg_is_configured || return 1
  text=${text//%0A/$'\n'}
  if (( ${#text} <= 3800 )); then _tg_send_one "$text"; return; fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$chunk" ]] && (( ${#chunk} + ${#line} + 1 > 3800 )); then
      _tg_send_one "$chunk" || rc=1
      chunk=""
    fi
    chunk+="${line}"$'\n'
  done <<<"$text"
  if [[ -n "$chunk" ]]; then _tg_send_one "$chunk" || rc=1; fi
  return "$rc"
}

# No answer at all (Telegram unreachable): no plain-text retry, and the rest
# of this run's messages are skipped, so a minute job that reports many
# expired accounts is not held up 15 s for each of them.
_tg_send_one() {
  local text="$1" resp
  [[ -n "${_TG_DOWN:-}" ]] && return 1
  resp=$(_tg_raw "$text" "HTML")
  [[ -n "$resp" ]] || { _TG_DOWN=1; return 1; }
  if [[ "$resp" == *'"error_code":429'* ]]; then
    sleep "$(_tg_retry_after "$resp")"
    resp=$(_tg_raw "$text" "HTML")
  fi
  [[ "$resp" == *'"ok":true'* ]] && return 0

  local plain; plain=$(printf '%s' "$text" | sed -e 's/<[^>]*>//g')
  resp=$(_tg_raw "$plain" "")
  if [[ "$resp" == *'"error_code":429'* ]]; then
    sleep "$(_tg_retry_after "$resp")"
    resp=$(_tg_raw "$plain" "")
  fi
  [[ "$resp" == *'"ok":true'* ]]
}

require_root() {
  if [[ $EUID -ne 0 ]]; then err "This must be run as root."; exit 1; fi
}

# Safety net: a menu that keeps asking with no usable terminal (stdin closed,
# piped, or no tty) would otherwise loop and spawn copies of itself until the
# host cannot fork any more - that is what left an SSH host unable to start a
# session. Each entry through the menu counts; past a small depth with no tty
# the menu stops instead of looping.
menu_depth_guard() {
  local d="${MENU_DEPTH:-0}"
  (( d >= 3 )) && ! [[ -t 0 ]] && return 1
  export MENU_DEPTH=$(( d + 1 ))
  return 0
}

# --- Log trimming (fixlog hourly, clean daily) ---
# log_trim FILE MAX_BYTES KEEP_LINES: when FILE is bigger than MAX_BYTES it
# keeps its last KEEP_LINES lines (at most half of MAX_BYTES), in place: the
# owner, the mode and the writers' open descriptors stay (they append).
# True when it was trimmed.
# Logs sit in folders a service (xray, squid) or a group (Ubuntu's /var/log
# is root:syslog 775) can write to: the file could be swapped for a symlink
# between a check and root's write, and root would cut any file on the
# system, or open a device (/dev/watchdog). So no part of the path is
# followed through a symlink, the file is opened without blocking (a FIFO),
# and only a regular file with one link is cut, through that descriptor.
log_trim() {
  python3 -I - "$1" "$2" "$3" 2>/dev/null <<'PY'
import os, stat, sys
path, limit, keep = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
parts = path.split("/")[1:]
if not path.startswith("/") or not all(parts) or ".." in parts or "." in parts:
    sys.exit(2)
fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
try:
    for p in parts[:-1]:
        nfd = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        os.close(fd)
        fd = nfd
    lfd = os.open(parts[-1], os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY, dir_fd=fd)
except OSError:
    sys.exit(1)
finally:
    os.close(fd)
st = os.fstat(lfd)
if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_size <= limit:
    sys.exit(1)
cap, pos, buf = max(limit // 2, 4096), st.st_size, b""
while pos > 0 and buf.count(b"\n") <= keep and len(buf) < cap:
    n = min(1 << 16, pos)
    pos -= n
    buf = os.pread(lfd, n, pos) + buf
if pos > 0 or len(buf) > cap:
    buf = buf[-cap:]
    buf = buf[buf.find(b"\n") + 1:]      # starts on a whole line
data = b"".join(buf.splitlines(keepends=True)[-keep:]) if keep > 0 else b""
os.ftruncate(lfd, 0)
os.pwrite(lfd, data, 0)
sys.exit(0)
PY
}
