#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Change Dropbear Version (FEATURES 5): build one of
#              Potato's Dropbear versions from source, or put
#              Debian's packaged Dropbear back; restart Dropbear
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
require_root
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
pt_locale
pt_menu_start

DROPBEAR_BIN="/usr/sbin/dropbear"
DROPBEAR_BAK="/usr/sbin/dropbear.bak"
DROPBEAR_LIB="/usr/lib/dropbear"
DROPBEAR_CONFIG="/etc/dropbear"
DROPBEAR_URL="https://matt.ucc.asn.au/dropbear/releases"
DROPBEAR_MIRROR="https://dropbear.nl/mirror/releases"
# "Dropbear Default System": the Dropbear server Debian/Ubuntu package (the
# binaries only; the unit stays this project's, with its flags and ports).
DEB_PKG="dropbear-bin"

# The release tarballs: the same from both mirrors, as Debian's
# dropbear_<version>.orig.tar.bz2, and checked against the release
# signatures (Dropbear SSH Release Signing, F7347EF2EE2E07A267628CA944931494F29C6773).
db_sha() {
  case "$1" in
    2016.74) echo "2720ea54ed009af812701bcc290a2a601d5c107d12993e5d92c0f5f81f718891" ;;
    2017.75) echo "6cbc1dcb1c9709d226dff669e5604172a18cf5dbf9a201474d5618ae4465098c" ;;
    2018.76) echo "f2fb9167eca8cf93456a5fc1d4faf709902a3ab70dd44e352f3acbc3ffdaea65" ;;
    2019.78) echo "525965971272270995364a0eb01f35180d793182e63dd0b0c3eb0292291644a4" ;;
    2020.81) echo "48235d10b37775dbda59341ac0c4b239b82ad6318c31568b985730c788aac53b" ;;
    *) return 1 ;;
  esac
}

# The build folder, removed however the script ends.
BUILD_DIR=""
trap '[[ -n "$BUILD_DIR" ]] && rm -rf "$BUILD_DIR"' EXIT

# "Dropbear v2019.78"; empty when there is no working binary.
db_version() { "$DROPBEAR_BIN" -V 2>&1 | head -1 | grep -oE 'Dropbear v[0-9]+\.[0-9]+' | head -1; }

# (Re)start Dropbear and tell whether it stays up.
dropbear_up() {
  systemctl restart dropbear 2>/dev/null || return 1
  sleep 1
  systemctl is-active --quiet dropbear
}

# db_restore [keep]: the previous binary back, after a failed start (then
# restarted) or a failed install ("keep": the Dropbear still running is the
# previous one, left alone so nobody is disconnected).
db_restore() {
  [[ -f "$DROPBEAR_BAK" ]] && cp -f "$DROPBEAR_BAK" "$DROPBEAR_BIN"
  if { [[ "${1:-}" == keep ]] && systemctl is-active --quiet dropbear; } || dropbear_up; then
    warn "The previous Dropbear is back: $(db_version)."
  else
    err "Dropbear is still down: journalctl -u dropbear -n 20"
  fi
}

db_pkg_installed() { dpkg-query -W -f='${Status}' "$DEB_PKG" 2>/dev/null | grep -q 'ok installed'; }

# Once "Default System" was chosen the package owns /usr/sbin/dropbear, and
# its next update would put Debian's build back over a built one: removed
# (not purged) before a built version is installed.
db_unpackage() {
  db_pkg_installed || return 0
  if ! dpkg -r "$DEB_PKG" >/dev/null 2>&1; then
    warn "Debian's ${DEB_PKG} stays installed (another package needs it): an apt"
    warn "upgrade may replace this build. Check: apt-get remove dropbear"
  fi
}

# Host keys in /etc/dropbear are kept, so clients see no host key change;
# only missing ones are made.
db_keys() {
  local t k
  mkdir -p "$DROPBEAR_LIB" "$DROPBEAR_CONFIG"
  for t in rsa ecdsa; do
    k="$DROPBEAR_CONFIG/dropbear_${t}_host_key"
    [[ -s "$k" ]] || dropbearkey -t "$t" -f "$k" >/dev/null 2>&1
    chmod 600 "$k" 2>/dev/null
  done
}

# db_build VERSION SHA256 LOG: download, check and build in BUILD_DIR, then
# install over the running binary and restart. Each step that fails before
# the restart leaves the running Dropbear serving.
db_build() {
  local ver="$1" sha="$2" log="$3" tarball src cfg
  tarball="$BUILD_DIR/dropbear.tar.bz2"
  info "Downloading Dropbear ${ver}..."
  if ! wget -q -O "$tarball" "$DROPBEAR_URL/dropbear-$ver.tar.bz2" &&
     ! wget -q -O "$tarball" "$DROPBEAR_MIRROR/dropbear-$ver.tar.bz2"; then
    err "Download failed. The running Dropbear was not changed."; return 1
  fi
  if ! echo "${sha}  $tarball" | sha256sum -c --quiet >/dev/null 2>&1; then
    err "The download does not match its known checksum. The running Dropbear was not changed."; return 1
  fi
  src="$BUILD_DIR/dropbear-$ver"
  if ! tar -xjf "$tarball" -C "$BUILD_DIR" || [[ ! -d "$src" ]]; then
    err "Could not unpack the download. The running Dropbear was not changed."; return 1
  fi

  # Every customer behind HAProxy, ssh-ws or SlowDNS reaches Dropbear from
  # 127.0.0.1, so its cap on connections still logging in per address (5)
  # was one cap for all of them: 5 slow or idle handshakes refused every
  # other login. Raised at compile time: localoptions.h from 2018.76 on,
  # the compiler's defines before (options.h checks #ifndef).
  cfg=(--prefix=/usr --sysconfdir=/etc/dropbear)
  if [[ -f "$src/default_options.h" ]]; then
    cat >"$src/localoptions.h" <<'EOF'
/* vpnauto: customers behind HAProxy and ssh-ws share 127.0.0.1. */
#define MAX_UNAUTH_PER_IP 64
#define MAX_UNAUTH_CLIENTS 128
EOF
  else
    cfg+=("CPPFLAGS=-DMAX_UNAUTH_PER_IP=64 -DMAX_UNAUTH_CLIENTS=128")
  fi

  info "Building Dropbear ${ver} (a minute or two; Dropbear keeps serving)..."
  if ! ( cd "$src" && ./configure "${cfg[@]}" && make ) >>"$log" 2>&1; then
    err "Compilation failed. The running Dropbear was not changed:"
    tail -n 8 "$log" | sed 's/^/    /'
    return 1
  fi

  # The swap. "make install" replaces the file, so the running Dropbear
  # keeps serving until the restart below.
  info "Installing Dropbear ${ver} and restarting it..."
  [[ -f "$DROPBEAR_BIN" ]] && cp -f "$DROPBEAR_BIN" "$DROPBEAR_BAK"
  db_unpackage
  if ! ( cd "$src" && make install ) >>"$log" 2>&1; then
    err "Install failed; putting the previous Dropbear back."
    db_restore keep; return 1
  fi
  # Some releases install the server into /usr/bin.
  [[ -f /usr/bin/dropbear ]] && mv -f /usr/bin/dropbear "$DROPBEAR_BIN"
  db_keys
  if ! dropbear_up; then
    err "The new Dropbear did not start; putting the previous one back."
    journalctl -u dropbear -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
    db_restore; return 1
  fi
  ok "$(db_version) installed and running."
}

# 1-5: a version built from source.
db_switch() {
  local ver="$1" sha log
  sha=$(db_sha "$ver") || return 0
  echo ""
  [[ "$(db_version)" == "Dropbear v${ver}" ]] && info "Dropbear ${ver} is installed already: it is built again."
  warn "Installing Dropbear ${ver} restarts Dropbear: EVERY connected Dropbear,"
  warn "WS, TLS and SlowDNS customer is disconnected."
  if ! pt_yes " Continue? (y/N): "; then
    info "Cancelled. Dropbear was not changed."; sleep 1; return 0
  fi
  echo ""
  info "Installing the build tools..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q build-essential zlib1g-dev bzip2 wget >/dev/null 2>&1 \
    || warn "apt-get could not install the build tools; trying anyway."
  mkdir -p /usr/local/src
  if ! BUILD_DIR=$(mktemp -d /usr/local/src/dropbear-build.XXXXXX); then
    BUILD_DIR=""; err "Could not make a build folder. Dropbear was not changed."; pt_enter; return 0
  fi
  log="$BUILD_DIR/build.log"
  db_build "$ver" "$sha" "$log"
  rm -rf "$BUILD_DIR"; BUILD_DIR=""
  pt_enter
}

# 6: Debian's packaged Dropbear.
db_system() {
  local log
  echo ""
  warn "Debian's packaged Dropbear (${DEB_PKG}) replaces the built one, and"
  warn "Dropbear restarts: EVERY connected Dropbear, WS, TLS and SlowDNS customer"
  warn "is disconnected. Debian's build lets only 5 logins be in progress at once"
  warn "from one address, and every WS/TLS/SlowDNS customer comes from 127.0.0.1:"
  warn "a busy server is better off with a built version (1-5)."
  if ! pt_yes " Continue? (y/N): "; then
    info "Cancelled. Dropbear was not changed."; sleep 1; return 0
  fi
  echo ""
  log=$(mktemp) || { err "mktemp failed. Dropbear was not changed."; pt_enter; return 0; }
  [[ -f "$DROPBEAR_BIN" ]] && cp -f "$DROPBEAR_BIN" "$DROPBEAR_BAK"
  info "Installing ${DEB_PKG} from the package archive..."
  # --reinstall: a built version may have replaced the package's binary.
  local a=(-y -q --reinstall --no-install-recommends)
  if ! DEBIAN_FRONTEND=noninteractive apt-get install "${a[@]}" "$DEB_PKG" >"$log" 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -q >>"$log" 2>&1
    if ! DEBIAN_FRONTEND=noninteractive apt-get install "${a[@]}" "$DEB_PKG" >>"$log" 2>&1; then
      err "apt-get could not install ${DEB_PKG}. The running Dropbear was not changed:"
      tail -n 5 "$log" | sed 's/^/    /'
      # dpkg replaces files whole; a binary that no longer runs is put back.
      if [[ -z "$(db_version)" && -f "$DROPBEAR_BAK" ]]; then cp -f "$DROPBEAR_BAK" "$DROPBEAR_BIN"; fi
      rm -f "$log"; pt_enter; return 0
    fi
  fi
  rm -f "$log"
  db_keys
  if dropbear_up; then
    ok "$(db_version) (${DEB_PKG}) installed and running."
  else
    err "Debian's Dropbear did not start; putting the previous one back."
    journalctl -u dropbear -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
    dpkg -r "$DEB_PKG" >/dev/null 2>&1
    db_restore
  fi
  pt_enter
}

# 7: Restart Dropbear.
db_restart() {
  echo ""
  if ! pt_yes " Restart Dropbear? Its customers are disconnected. (y/N): "; then
    info "Cancelled."; sleep 1; return 0
  fi
  if dropbear_up; then
    ok "Dropbear restarted."; sleep 1
  else
    err "Dropbear did not start:"
    journalctl -u dropbear -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
    pt_enter
  fi
}

# "       1.) Dropbear 2016"
dopt() { printf '%8s.) %s\n' "$1" "$2"; }
draw() {
  local v
  clear
  echo ""
  pt_brand
  echo ""
  v=$(db_version)
  if [[ -n "$v" ]]; then printf '  Version : \033[0;33m%s\033[0m\n' "$v"
  else printf '  Version : \033[31m%s\033[0m\n' "Not installed"; fi
  if svc_active dropbear; then printf '  Service : \033[32mON\033[0m\n'
  else printf '  Service : \033[31mOFF\033[0m\n'; fi
  pt_line
  echo ""
  dopt 1 "Dropbear 2016"
  dopt 2 "Dropbear 2017"
  dopt 3 "Dropbear 2018"
  dopt 4 "Dropbear 2019"
  dopt 5 "Dropbear 2020"
  dopt 6 "Dropbear Default System"
  dopt 7 "Restart Dropbear"
  dopt 8 "Back to Menu"
  dopt x "Exit"
  echo ""
  pt_line
  echo ""
}

while true; do
  draw
  # This screen's prompt is lower case on Potato.
  pt_ask " Select from options [1-8 or x] : " REPLY_OPT
  REPLY_OPT="${REPLY_OPT//[[:space:]]/}"
  case "$REPLY_OPT" in
    1) db_switch 2016.74 ;;
    2) db_switch 2017.75 ;;
    3) db_switch 2018.76 ;;
    4) db_switch 2019.78 ;;
    5) db_switch 2020.81 ;;
    6) db_system ;;
    7) db_restart ;;
    # Back to FEATURES (or the menu that opened this screen).
    8) pt_back menu-features ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
