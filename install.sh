#!/bin/bash
# ========================================================
# Project: vpnauto
# Description: AutoScript SSH & Tunneling Management System
# Developed for Debian 11/12/13 and Ubuntu 22.04/24.04/26.04
# Version: 2.1.0
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Run with sh (dash): the rest needs bash.
if [ -z "${BASH_VERSION:-}" ]; then
  if [ -f "$0" ]; then exec /bin/bash "$0" "$@"; fi
  echo "Run this installer with bash, e.g.: bash install" >&2
  exit 1
fi
AS_VERSION="2.1.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
[[ -z "$SCRIPT_DIR" ]] && SCRIPT_DIR="$(pwd)"
# Resolved now: the install changes directory, and "./install.sh" read
# later would name a file in /root.
INSTALLER_SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null)"

# --- Color Definitions ---
NC='\033[0m'
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
LIGHT='\033[0;37m'

# --- UI Helpers ---
# clear(1) prints "TERM environment variable not set." when the installer runs
# without a terminal (screen -dm, nohup, output sent to a log). Clear only a
# real terminal; a log has nothing to clear.
clear_screen() { [[ -t 1 ]] && clear 2>/dev/null; return 0; }

print_header() {
  clear_screen
  echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "${PURPLE}         ◎ vpnauto - INSTALLER ◎              ${NC}"
  echo -e "${PURPLE}                    version ${AS_VERSION}                     ${NC}"
  echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

print_success() { echo -e "${GREEN}[OK]${NC} $1"; }
print_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
print_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# A service that is running but not enabled comes back dead after the first
# reboot, which looks like a broken install. Everything this script starts
# must also be enabled; this keeps that in one place.
ensure_enabled() {
  local svc="$1"
  systemctl enable "$svc" >/dev/null 2>&1
  case "$(systemctl is-enabled "$svc" 2>/dev/null || echo unknown)" in
    enabled|enabled-runtime|static|indirect|alias)
      return 0 ;;
    *)
      print_warn "Service '$svc' could not be enabled; it will not start on boot."
      return 1 ;;
  esac
}

check_service() {
  local svc="$1"
  local fatal="${2:-}"
  if systemctl is-active --quiet "$svc"; then
    print_success "Service '$svc' is active."
    return 0
  fi
  print_error "Service '$svc' failed to start."
  systemctl status "$svc" --no-pager -l 2>/dev/null | head -n 15
  if [[ "$fatal" == "fatal" ]]; then
    print_error "Critical service '$svc' is not running. Aborting installation."
    exit 1
  fi
  return 1
}

# --- Resource detection & auto-tuning ---
detect_resources() {
  CPU_CORES=$(nproc 2>/dev/null)
  [[ "$CPU_CORES" =~ ^[0-9]+$ ]] || CPU_CORES=1
  RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [[ "$RAM_MB" =~ ^[0-9]+$ ]] || RAM_MB=1024

  if ((RAM_MB <= 1280)); then
    TIER="1GB"
    NGX_CONN=4096
    HA_MAXCONN=8192
    NET_BUF=16777216
  elif ((RAM_MB <= 2560)); then
    TIER="2GB"
    NGX_CONN=16384
    HA_MAXCONN=32768
    NET_BUF=33554432
  elif ((RAM_MB <= 5120)); then
    TIER="4GB"
    NGX_CONN=65535
    HA_MAXCONN=100000
    NET_BUF=67108864
  else
    TIER="8GB+"
    NGX_CONN=131072
    HA_MAXCONN=200000
    NET_BUF=134217728
  fi

  NGX_RLIMIT=$((NGX_CONN + 1024))
  FILE_MAX=$(((NGX_CONN * CPU_CORES) + 100000))
  ((FILE_MAX < 262144)) && FILE_MAX=262144

  TCP_RMEM_MAX=$NET_BUF
  TCP_WMEM_MAX=$NET_BUF
}

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Error: This script must be run as root!${NC}"
  exit 1
fi

# --- OS check: supported releases ---
#   Debian 11 (bullseye), 12 (bookworm), 13 (trixie)
#   Ubuntu 22.04, 24.04, 26.04 (LTS). Not 20.04: its HAProxy 2.0 lacks
#   "http-request return", so the Xray, API and OpenVPN routes never load.
. /etc/os-release 2>/dev/null
OS_OK=0
case "${ID:-}" in
  debian) case "${VERSION_ID:-}" in 11|12|13) OS_OK=1 ;; esac ;;
  ubuntu) case "${VERSION_ID:-}" in 22.04|24.04|26.04) OS_OK=1 ;; esac ;;
esac
# Escape hatch for anything else (derivatives, newer point releases):
#   VPNAUTO_ALLOW_OS=1 ./install.sh
[[ "${VPNAUTO_ALLOW_OS:-0}" == "1" ]] && OS_OK=1
if [[ "$OS_OK" -ne 1 ]]; then
  echo -e "${RED}Error: supported OS: Debian 11/12/13 or Ubuntu 22.04/24.04/26.04.${NC}"
  echo -e "${YELLOW}Detected: ${PRETTY_NAME:-unknown}${NC}"
  echo -e "${YELLOW}To force it anyway: VPNAUTO_ALLOW_OS=1 ./install.sh${NC}"
  exit 1
fi
OS_RELEASE_NOTE="${PRETTY_NAME:-Debian/Ubuntu}"
print_info "OS: ${OS_RELEASE_NOTE} (supported)"

# A fresh VPS often runs apt-daily / unattended-upgrades for minutes after its
# first boot. apt-get then failed at once on the lock, silently (its output
# goes to /dev/null here), and parts of the install were simply missing.
# Every apt-get of this run (and of the helpers it starts) waits instead.
APT_CONFIG_FILE=/run/vpnauto-apt.conf
# Acquire::Retries: a slow provider mirror drops downloads now and then.
printf 'DPkg::Lock::Timeout "600";\nAcquire::Retries "5";\n' >"$APT_CONFIG_FILE" 2>/dev/null && export APT_CONFIG="$APT_CONFIG_FILE"

# One-command install (README, "Install"): the installer downloaded alone
# ("install") has none of the repository's other files (scripts, binaries).
# It fetches the repository into /root/scvpn, the checkout "git
# clone" makes and menu-update updates from, and runs the installer from
# there. A server installed before the repository was renamed (script-v1 ->
# scvpn, 2026-12-11) keeps its old directory: an existing
# checkout is used as it is rather than a second one being made. In
# a terminal and not already in screen or tmux, that run happens in the
# screen session "vpnauto": after a lost connection, "screen -r vpnauto" goes
# back to it. VPNAUTO_NO_SCREEN=1 runs it in this terminal instead.
if [[ -z "${VPNAUTO_SRC:-}" ]]; then
  for _d in /root/scvpn /opt/scvpn /root/script-v1 /opt/script-v1; do
    [[ -d "${_d}/.git" ]] && { VPNAUTO_SRC="$_d"; break; }
  done
  VPNAUTO_SRC="${VPNAUTO_SRC:-/root/scvpn}"
fi
VPNAUTO_GIT_URL="https://github.com/vpnauto/scvpn.git"
bootstrap_checkout() {
  [[ -d "$SCRIPT_DIR/scripts/lib" ]] && return 0
  local self="" src="${BASH_SOURCE[0]:-}" tty_in=""
  # Removed afterwards: only a downloaded copy of this installer (piped into
  # bash, there is no file).
  if [[ -f "$src" ]] && grep -q '^bootstrap_checkout() {' "$src" 2>/dev/null; then
    self=$(readlink -f "$src" 2>/dev/null)
  fi
  # Piped into bash (curl ... | bash), stdin is the rest of this script: the
  # installer's questions read the terminal instead.
  if [[ ! -t 0 ]] && { : </dev/tty; } 2>/dev/null; then tty_in=/dev/tty; fi
  if [[ -z "${STY:-}${TMUX:-}" ]] && command -v screen >/dev/null 2>&1 \
     && screen -ls 2>/dev/null | grep -qE '[0-9]+\.vpnauto[[:space:]]'; then
    print_error "An installer is already running in screen: screen -r vpnauto"
    exit 1
  fi
  print_info "Downloading vpnauto from GitHub into ${VPNAUTO_SRC}..."
  if ! command -v git >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y git >/dev/null 2>&1 \
      || { apt-get update >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get install -y git >/dev/null 2>&1; }
    command -v git >/dev/null 2>&1 || { print_error "git could not be installed: run apt update, then this again."; exit 1; }
  fi
  if [[ -d "${VPNAUTO_SRC}/.git" ]]; then
    git -C "$VPNAUTO_SRC" pull --ff-only -q \
      || { print_error "Could not update ${VPNAUTO_SRC} (git pull): fix or move it away, then run again."; exit 1; }
  elif [[ -e "$VPNAUTO_SRC" ]]; then
    print_error "${VPNAUTO_SRC} exists and is not a git checkout: move it away, then run again."
    exit 1
  else
    git clone -q --depth 1 "$VPNAUTO_GIT_URL" "$VPNAUTO_SRC" \
      || { print_error "Could not download from github.com (git clone): check the connection, then run again."; exit 1; }
  fi
  [[ -f "${VPNAUTO_SRC}/install.sh" && -d "${VPNAUTO_SRC}/scripts/lib" ]] \
    || { print_error "${VPNAUTO_SRC} is incomplete: move it away, then run again."; exit 1; }
  # The downloaded copy is not needed any more.
  [[ -n "$self" && "$self" != "$(readlink -f "${VPNAUTO_SRC}/install.sh")" ]] && rm -f "$self"
  chmod +x "${VPNAUTO_SRC}/install.sh"
  cd "$VPNAUTO_SRC" || exit 1
  local inner='bash ./install.sh; rc=$?; echo; read -rp "Installer finished (exit ${rc}). Press Enter to close this screen... " _; exit $rc'
  if [[ -z "${STY:-}${TMUX:-}" && "${VPNAUTO_NO_SCREEN:-0}" != 1 && -t 1 ]] \
     && [[ -t 0 || -n "$tty_in" ]] && command -v screen >/dev/null 2>&1; then
    print_info "The installer runs in screen session \"vpnauto\" (connection lost? log in again: screen -r vpnauto)."
    sleep 2
    [[ -n "$tty_in" ]] && exec screen -S vpnauto bash -c "$inner" </dev/tty
    exec screen -S vpnauto bash -c "$inner"
  fi
  [[ -n "$tty_in" ]] && exec bash ./install.sh </dev/tty
  exec bash ./install.sh
}
bootstrap_checkout
export DEBIAN_FRONTEND=noninteractive

detect_resources

# Preparation: no interactive passwords.
# The root password is left as-is on purpose: changing it over SSH can lock
# you out, and this installer may be running from a phone or panel session.
print_header
echo -e "${LIGHT}Preparation: Security Hardening${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

mkdir -p /usr/sbin/vpnauto
chmod 700 /usr/sbin/vpnauto

# Backups are plain zips without a password. A backup.pass from an
# earlier install is kept: restore opens the older encrypted backups with it.
sleep 1

# Preflight: fail here, clearly, instead of continuing and printing
# "INSTALLATION COMPLETE" while half the services are missing. The usual
# causes on a fresh VPS are DNS not being ready yet, a provider mirror that
# is down, or no internet at all.
print_info "Preflight: checking DNS and the package mirror..."
if ! getent hosts deb.debian.org >/dev/null 2>&1 && \
   ! getent hosts archive.ubuntu.com >/dev/null 2>&1; then
  print_error "DNS resolution failed; cannot reach any package mirror."
  print_info "Check: cat /etc/resolv.conf   and   ping -c1 1.1.1.1"
  exit 1
fi

APT_LOG=/var/log/vpnauto-apt.log

# apt_install [--no-install-recommends] PKG...: apt-get install, tried three
# times (an apt-get update before each retry), then checked with dpkg. On an
# Ubuntu 22.04 VPS whose mirror ran at ~16 kB/s, "apt-get install nginx" and
# "openvpn" failed silently (output went to /dev/null), the install went on
# without them and ended with no nginx and no OpenVPN. Output: $APT_LOG.
apt_installed() {
  local p
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q ' installed$' || return 1
  done
}
apt_install() {
  local try a opts=() pkgs=()
  for a in "$@"; do if [[ "$a" == -* ]]; then opts+=("$a"); else pkgs+=("$a"); fi; done
  # Installed already: no download (a re-run on a flaky mirror stopped here,
  # and an upgrade of HAProxy restarts it, which drops every customer).
  apt_installed "${pkgs[@]}" && return 0
  for try in 1 2 3; do
    echo "=== $(date '+%F %T') apt-get install $* (try ${try})" >>"$APT_LOG"
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y "${opts[@]}" "${pkgs[@]}" \
      >>"$APT_LOG" 2>&1 && apt_installed "${pkgs[@]}" && return 0
    (( try < 3 )) || break
    print_warn "apt-get install ${pkgs[*]} failed (try ${try}/3); retrying in 10 s..."
    sleep 10
    apt-get update -y >>"$APT_LOG" 2>&1
  done
  return 1
}
# apt_need PKG...: as apt_install, and stops the install when it fails:
# going on without nginx, HAProxy or OpenVPN leaves a half-working server.
apt_need() {
  apt_install "$@" && return 0
  print_error "Could not install: $*"
  tail -n 8 "$APT_LOG" 2>/dev/null | sed 's/^/    /'
  print_error "The package mirror failed (full log: ${APT_LOG})."
  print_info "Check the VPS's internet and DNS (apt-get update), then run the installer again: a re-run keeps what is done and goes on."
  exit 1
}

print_info "Updating system repositories..."
if ! apt-get update -y >"$APT_LOG" 2>&1; then
  print_warn "apt-get update reported errors; the provider mirror may be down."
  tail -n 5 "$APT_LOG" 2>/dev/null | sed 's/^/    /'
  print_warn "Continuing with the existing package cache (details: ${APT_LOG})."
fi

# Ubuntu needs the 'universe' component for vnstat and a few helpers.
if [ "${ID:-}" = "ubuntu" ]; then
  apt_install software-properties-common
  add-apt-repository -y universe >/dev/null 2>&1
  apt-get update -y >/dev/null 2>&1
fi

print_info "Installing core dependencies..."
# conntrack-tools is not optional: health-guard frees the oldest short-lived
# flows when the table fills up (a full table drops every new connection
# while the host still answers a ping, see health-guard).
apt_install --no-install-recommends \
  wget curl openssl sudo binutils coreutils gnupg bc vnstat htop lsof jq \
  sqlite3 tar gzip zip unzip xz-utils python3 iproute2 conntrack \
  ca-certificates socat bind9-dnsutils net-tools

systemctl enable vnstat --now >/dev/null 2>&1
systemctl restart vnstat >/dev/null 2>&1

# The rest of the installer assumes these exist. Report the missing ones now
# instead of failing later with a confusing message deep inside a step.
# Each entry is "package:command": the package name and the binary it provides
# are not always the same (iproute2 gives "ip", net-tools gives "netstat"), so
# testing the package name directly would fail on a healthy system.
MISSING_PKGS=""
for pair in wget:wget curl:curl openssl:openssl sqlite3:sqlite3 python3:python3 \
            iproute2:ip jq:jq; do
  pkg="${pair%%:*}"
  cmd="${pair##*:}"
  command -v "$cmd" >/dev/null 2>&1 || MISSING_PKGS="${MISSING_PKGS} ${pkg}"
done
if [[ -n "$MISSING_PKGS" ]]; then
  print_error "Essential package(s) still missing:${MISSING_PKGS}"
  print_info "Run 'apt-get update && apt-get install -y${MISSING_PKGS}' and start again."
  exit 1
fi
print_success "Core packages installed."

print_info "Optimizing DNS resolution..."
# Debian 13 uses systemd-resolved/dhclient; pin a stable static /etc/resolv.conf.
# Remember whether resolved was in use, once, so uninstall can put it back.
if [[ ! -f /usr/sbin/vpnauto/resolved-was-enabled ]]; then
  mkdir -p /usr/sbin/vpnauto
  systemctl is-enabled systemd-resolved 2>/dev/null >/usr/sbin/vpnauto/resolved-was-enabled || true
fi
systemctl disable --now systemd-resolved >/dev/null 2>&1
mkdir -p /etc/NetworkManager/conf.d 2>/dev/null
if [ -d /etc/NetworkManager/conf.d ]; then
  printf '[main]\ndns=none\n' >/etc/NetworkManager/conf.d/90-dns-none.conf
  systemctl restart NetworkManager >/dev/null 2>&1
fi
chattr -i /etc/resolv.conf 2>/dev/null
# The resolver setup from before the first install, for uninstall (a link
# is kept as a link).
[[ -e /usr/sbin/vpnauto/resolv.conf.orig || -L /usr/sbin/vpnauto/resolv.conf.orig ]] \
  || cp -P /etc/resolv.conf /usr/sbin/vpnauto/resolv.conf.orig 2>/dev/null
rm -f /etc/resolv.conf 2>/dev/null
printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf
printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf.head 2>/dev/null
OUTIFACE=$(ip -4 route ls 2>/dev/null | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
[[ -n "$OUTIFACE" ]] && echo "$OUTIFACE" >/usr/sbin/vpnauto/iface 2>/dev/null
print_success "DNS configured (static /etc/resolv.conf)."

print_info "Configuring SSH Access..."
cd /etc/ssh || exit 1

# Repository coordinates: used by install_ssh_guard just below to fetch the
# guard when the installer runs standalone, and by the menu install step
# further down. Defined here so no later step depends on the order.
REPO_OWNER="vpnauto"
REPO_NAME="scvpn"
REPO_BRANCH="main"
REPO_TARBALL="https://github.com/${REPO_OWNER}/${REPO_NAME}/archive/refs/heads/${REPO_BRANCH}.tar.gz"

# /run is a tmpfs and is wiped on every boot. Debian/Ubuntu sshd needs
# /run/sshd to exist before it can start ("Missing privilege separation
# directory: /run/sshd"). sshd.service normally creates it through
# RuntimeDirectory, but that only happens when the unit is actually
# started by systemd: on images where sshd runs outside systemd the
# directory is missing, and every restart fails from then on.
# Create it now, and make it come back on every boot.
mkdir -p /run/sshd 2>/dev/null
chmod 0755 /run/sshd 2>/dev/null
if ! grep -qs "^d /run/sshd" /usr/lib/tmpfiles.d/sshd.conf /etc/tmpfiles.d/sshd.conf 2>/dev/null; then
  echo "d /run/sshd 0755 root root -" >/etc/tmpfiles.d/sshd.conf
fi
systemd-tmpfiles --create /etc/tmpfiles.d/sshd.conf >/dev/null 2>&1 || true

# Keep the FIRST known-good config forever. On a reinstall this file is not
# overwritten, so there is always a working sshd_config to fall back to.
[[ -f /etc/ssh/sshd_config.vpnauto.bak ]] || cp -f sshd_config /etc/ssh/sshd_config.vpnauto.bak 2>/dev/null
cp -f sshd_config "sshd_config.bak-vpnauto" 2>/dev/null

# Rescue guard: if ssh is not running a couple of minutes after we restart
# it, restore the known-good config and start it again. This is the safety
# net for the case "installer finished but the VPS is unreachable".
# The guard lives in the repo (scripts/system/ssh-guard.sh) so there is one
# version of it, not a copy embedded here. Run from a checkout it is a plain
# file copy; run standalone it is fetched from raw.githubusercontent.
install_ssh_guard() {
  local dest=/usr/sbin/ssh-guard
  local src=""
  for c in "$SCRIPT_DIR/scripts/system/ssh-guard.sh" \
           "$(pwd)/scripts/system/ssh-guard.sh"; do
    [[ -f "$c" ]] && { src="$c"; break; }
  done
  if [[ -n "$src" ]]; then
    install -m 0755 "$src" "$dest"
  else
    local url="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/scripts/system/ssh-guard.sh"
    if curl -fsSL "$url" -o "$dest" 2>/dev/null || wget -qO "$dest" "$url" 2>/dev/null; then
      chmod 0755 "$dest"
    else
      print_warn "Could not install ssh-guard (offline?); SSH rescue stays manual."
      return 1
    fi
  fi
  print_success "SSH rescue guard installed ($dest)."
  return 0
}
install_ssh_guard || true

chmod 0755 /usr/sbin/ssh-guard

# Run the guard again shortly after every boot. If the ssh unit on this host
# is not usable, this is what brings port 22 back after a reboot, without
# anyone logging in first.
cat >/etc/systemd/system/ssh-guard.service <<'EOF'
[Unit]
Description=SSH rescue guard (restores sshd if it is not listening)
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/ssh-guard
EOF

cat >/etc/systemd/system/ssh-guard.timer <<'EOF'
[Unit]
Description=Run the SSH rescue guard 30s after boot

[Timer]
OnBootSec=30
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload 2>/dev/null
systemctl enable --now ssh-guard.timer >/dev/null 2>&1 || true
sed -i 's/#Port 22/Port 22/g' sshd_config
sed -i 's/#PermitRootLogin.*/PermitRootLogin yes/g' sshd_config
sed -i 's/#PasswordAuthentication.*/PasswordAuthentication yes/g' sshd_config
sed -i 's/PasswordAuthentication no/PasswordAuthentication yes/g' sshd_config
# Cloud images ship /etc/ssh/sshd_config.d/50-cloud-init.conf with
# "PasswordAuthentication no". sshd keeps the first value it reads and the
# Include is at the top of sshd_config, so that file won over the line above
# and every customer's password login on OpenSSH was refused. This one sorts
# first. Root keeps whatever PermitRootLogin says (prohibit-password: keys).
if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' sshd_config; then
  mkdir -p sshd_config.d
  printf '%s\n' '# vpnauto: customers log in with a password.' 'PasswordAuthentication yes' \
    >sshd_config.d/00-vpnauto.conf
fi

# Keepalive: stops long-lived tunnels from being dropped by NAT/idle timeouts.
# Same values the vpnauto/sshws project uses.
grep -qE '^ClientAliveInterval' sshd_config || echo 'ClientAliveInterval 30' >>sshd_config
grep -qE '^ClientAliveCountMax'  sshd_config || echo 'ClientAliveCountMax 3'  >>sshd_config
grep -qE '^TCPKeepAlive'         sshd_config || echo 'TCPKeepAlive yes'       >>sshd_config
# Banner: only reference /etc/issue.net when the file exists. sshd refuses to
# start if the Banner file is missing ("Unable to open ... No such file"),
# so pointing at a file that is written later in the install would break the
# restart and lock the operator out.
if [[ -f /etc/issue.net ]]; then
  grep -qE '^Banner[[:space:]]' sshd_config || echo "Banner /etc/issue.net" >>sshd_config
else
  printf '%s\n' '<p>vpnauto</p>' >/etc/issue.net
  chmod 0644 /etc/issue.net
  grep -qE '^Banner[[:space:]]' sshd_config || echo "Banner /etc/issue.net" >>sshd_config
fi

# Extra SSH ports. Ports 80 and 443 are NOT listed because HAProxy already
# owns them (SSH over WS/TLS is served there through the proxy).
# Ports already used by other services are skipped: 109 (Dropbear),
# 8888 (WS), 7100-7600 (BadVPN), 1194 (OpenVPN), 8081 (API), 53/5300 (SlowDNS).
#
# HARD LIMIT: sshd accepts at most 16 listening sockets (MAX_LISTEN_SOCKS),
# and every "Port" line costs TWO of them - one IPv4 and one IPv6. Nine Port
# lines are already 18 sockets and sshd refuses to start with "fatal: Too many
# listen sockets. Enlarge MAX_LISTEN_SOCKS". "sshd -t" does NOT catch this, it
# only shows up when sshd really runs, which is why it looked like the config
# was fine. The limit is measured with a real sshd below, and the ports that
# fit are chosen, so the daemon can always start.
# 2222 second, like Potato (OpenSSH 22, 2222, 444): it must fit
# under the cap below, which the last of these do not always.
SSH_PORTS="22 2222 3303 222 2269 777 444 555 999 1000"

# How many Port lines may be used in total (IPv4-only lines count as one).
ssh_port_budget() {
  local probe; probe=$(mktemp); local key; key=$(ls /etc/ssh/ssh_host_ed25519_key 2>/dev/null || ls /etc/ssh/ssh_host_rsa_key 2>/dev/null)
  local n sockets=16
  if [[ -n "$key" ]]; then
    for n in 9 8; do
      { echo "PidFile /tmp/.vpnauto-probe.pid"; echo "HostKey $key"
        local i=53000
        while (( i < 53000 + n )); do echo "Port $i"; i=$(( i + 1 )); done; } >"$probe"
      local plog="$probe.log"; : >"$plog"
      /usr/sbin/sshd -f "$probe" -E "$plog" -D >/dev/null 2>&1 &
      local pid=$!
      sleep 1
      kill "$pid" >/dev/null 2>&1; wait "$pid" >/dev/null 2>&1
      if ! grep -q "Too many listen sockets" "$plog" 2>/dev/null; then
        sockets=$(( n * 2 ))
        break
      fi
    done
  fi
  rm -f "$probe" "$probe.log"
  echo $(( sockets / 2 ))   # Port lines that fit (each worth two sockets)
}

PORT_BUDGET=$(ssh_port_budget)
MAX_PORT_LINES=$(( PORT_BUDGET < 8 ? PORT_BUDGET : 8 ))   # <=8 lines: 16 sockets

# Count the lines that are already there (from a previous install or by hand).
# grep -c already prints 0 when nothing matches (exit 1); "|| echo 0" made it
# "0<newline>0", the (( )) test below then errored and the cap never applied.
existing_lines=$(cat sshd_config sshd_config.d/*.conf 2>/dev/null | grep -cE '^[[:space:]]*Port[[:space:]]')
existing_lines=${existing_lines:-0}
added_lines=0

for p in $SSH_PORTS; do
  # 22/3303 belong to sshd itself, so the "in use" test must not skip them.
  if [[ "$p" != "22" && "$p" != "3303" ]] && ss -tlnH 2>/dev/null | grep -qE "[:.]${p} "; then
    print_warn "Port ${p} already in use by another service, skipping."
    continue
  fi
  # Already present: it costs sockets but is not a new line.
  if grep -qE "^Port[[:space:]]+${p}\$" sshd_config; then
    continue
  fi
  if (( existing_lines + added_lines >= MAX_PORT_LINES )); then
    print_warn "Skipping port ${p}: sshd allows only ${MAX_PORT_LINES} Port lines (${PORT_BUDGET}x2 sockets)."
    print_info "Ports already in sshd_config: $(grep -E '^Port[[:space:]]' sshd_config | awk '{print $2}' | tr '\n' ' ')"
    continue
  fi
  echo "Port ${p}" >>sshd_config
  added_lines=$(( added_lines + 1 ))
done

# Safety: never leave a broken sshd_config behind.
# Note: 'sshd -t' can fail for reasons that have nothing to do with our edit,
# most commonly a missing /run/sshd (Debian/Ubuntu store the privilege
# separation directory there and it is gone after a reboot). Create it first,
# and only roll back when the file itself is at fault.
mkdir -p /run/sshd 2>/dev/null
chmod 0755 /run/sshd 2>/dev/null
# Make sure the banner file exists BEFORE sshd is asked to validate/start.
[[ -f /etc/issue.net ]] || { printf '%s\n' '<p>vpnauto</p>' >/etc/issue.net; chmod 0644 /etc/issue.net; }

if command -v sshd >/dev/null 2>&1; then
  if ! sshd_err=$(sshd -t 2>&1); then
    if echo "$sshd_err" | grep -qiE "missing privilege separation|/run/sshd|/var/empty"; then
      # Runtime directory only: not caused by our edit, do not undo anything.
      print_warn "sshd -t needs a runtime directory; created it (not a config error)."
    else
      print_error "sshd_config rejected:"
      echo "$sshd_err" | head -n 3 | sed 's/^/    /'
      # Targeted repairs for the two most common real causes.
      if echo "$sshd_err" | grep -qiE "banner|issue.net"; then
        print_info "Banner file was the problem; removing the Banner directive."
        sed -i '/^Banner[[:space:]]/d' sshd_config
      fi
      if echo "$sshd_err" | grep -qE "AcceptEnv|backslash"; then
        print_info "Fixing a broken AcceptEnv line (stray backslash)."
        sed -i '/^AcceptEnv/d' sshd_config
        echo 'AcceptEnv LANG LC_*' >>sshd_config
      fi
      # Re-check, and only roll back when it is still broken.
      if ! sshd -t >/dev/null 2>&1; then
        print_warn "Still invalid; restoring the previous sshd_config."
        [[ -f sshd_config.bak-vpnauto ]] && cp -f sshd_config.bak-vpnauto sshd_config
      else
        print_success "Config fixed without a rollback."
      fi
    fi
  fi
else
  print_warn "sshd binary not found; skipping the config check."
fi
rm -f sshd_config.bak-vpnauto
# Port 22 must always exist, whatever else this script does.
grep -qE '^Port[[:space:]]+22$' sshd_config || echo 'Port 22' >>sshd_config

# Arm the rescue guard (fires 2 minutes from now) BEFORE touching ssh, so it
# can restore access even if this installer session is killed right after.
# Its own unit name: "ssh-guard" is taken by the persistent service/timer
# above, so systemd refused it and the rescue was never armed.
if command -v systemd-run >/dev/null 2>&1; then
  systemctl stop ssh-guard-postinstall.timer >/dev/null 2>&1
  systemd-run --on-active=2min --unit=ssh-guard-postinstall --collect /usr/sbin/ssh-guard >/dev/null 2>&1 || true
fi
# Fallback that does not need systemd-run (e.g. inside containers).
# (list-timers exits 0 even for a timer that does not exist; is-active does not.)
if ! systemctl is-active --quiet ssh-guard-postinstall.timer 2>/dev/null; then
  ( sleep 120; /usr/sbin/ssh-guard ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
fi

cd /root || exit 1
# A re-run (often after a failed update) must not race the post-update the
# minute job starts when .commit and .post-update differ: both would run
# haproxy-cfg, slowdns-setup upgrade, net-guard ... at once. Marked as done
# for the time of the install; the end of this script sets both again (and
# leaves .post-update behind when a step failed, so it runs then).
# An install that stops before its end (apt failure, Ctrl-C, dropped SSH)
# puts the old .post-update back (inst_exit), so a post-update that was
# still pending (or failed and waits for its retry) is not lost.
PU_SAVED="" PU_HELD=0 PU_DONE=0
if [[ -s /usr/sbin/vpnauto/.commit ]] && ! cmp -s /usr/sbin/vpnauto/.commit /usr/sbin/vpnauto/.post-update; then
  PU_SAVED=$(cat /usr/sbin/vpnauto/.post-update 2>/dev/null)
  cp -f /usr/sbin/vpnauto/.commit /usr/sbin/vpnauto/.post-update 2>/dev/null && PU_HELD=1
fi
# Our "no service starts" policy-rc.d (nginx_install_logic) and the
# operator's own one it set aside.
POLICY_RC=/usr/sbin/policy-rc.d
POLICY_SAVED=/usr/sbin/policy-rc.d.vpnauto-saved
POLICY_OURS=0
policy_restore() {
  if (( POLICY_OURS )) || [[ -e "$POLICY_SAVED" ]]; then
    rm -f "$POLICY_RC"
    [[ -e "$POLICY_SAVED" ]] && mv -f "$POLICY_SAVED" "$POLICY_RC"
  fi
  POLICY_OURS=0
}
inst_exit() {
  policy_restore
  if (( PU_HELD && ! PU_DONE )); then
    if [[ -n "$PU_SAVED" ]]; then
      printf '%s\n' "$PU_SAVED" >/usr/sbin/vpnauto/.post-update
    else
      rm -f /usr/sbin/vpnauto/.post-update
    fi
  fi
}
trap inst_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
# A run killed outright (SIGKILL, power) can have left our policy in place:
# every service start would then be skipped.
policy_restore
systemctl daemon-reload

# Never restart ssh on top of a config sshd itself rejects: that is exactly
# how an operator gets locked out. Validate first, fall back if needed.
# "Could not restart SSH" has two very different causes and must not be
# reported the same way:
#   1. the config is rejected        -> sshd -t prints a reason
#   2. the unit refused to start     -> sshd -t is silent (often the provider
#      image disabled ssh.service), and sshd may still be serving port 22
# So the reason is captured, written to a log file for later inspection, and
# the port is checked before telling the operator SSH is down.
RESTART_LOG=/var/log/vpnauto-restart.log
# Ubuntu 22.10+ starts sshd from ssh.socket, which listens on port 22 only:
# the Port lines written above were ignored and customers' SSH ports stayed
# closed. Switch back to the plain service (Ubuntu's documented way), which
# reads them. Debian's own ssh.socket is disabled by default and left alone.
ssh_socket_off() {
  [[ "$(. /etc/os-release 2>/dev/null; echo "${ID:-}")" == ubuntu ]] || return 0
  systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null || return 0
  systemctl disable --now ssh.socket >/dev/null 2>&1
  rm -f /etc/systemd/system/ssh.service.d/00-socket.conf /etc/systemd/system/ssh.socket.d/addresses.conf
  systemctl daemon-reload
  systemctl enable ssh.service >/dev/null 2>&1
}
restart_ssh() { ssh_socket_off; systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; }
ssh_on_22() { ss -tlnH 2>/dev/null | grep -qE '[:.]22([[:space:]]|$)'; }
# sshd can be serving other ports while 22 is gone, so "nothing on 22" does
# not mean "no SSH". Used to avoid a false alarm that sounds like a lockout.
ssh_anywhere() { ss -tlnH 2>/dev/null | grep -qE '[:.](22|2222|3303|222|2269|777|444|555|999|1000)([[:space:]]|$)'; }
# Last resort: on images where the ssh unit is unusable (masked, or sshd was
# running outside systemd) no systemctl call will ever bring SSH back, and the
# operator is one closed session away from being locked out. Starting sshd
# itself keeps port 22 up; the next boot uses the normal unit again.
start_sshd_direct() {
  mkdir -p /run/sshd 2>/dev/null
  chmod 0755 /run/sshd 2>/dev/null
  # No "pkill -x sshd" here: nothing is listening, so the only sshd processes
  # left are sessions, and before OpenSSH 9.8 they are named sshd too (Debian
  # 11/12, Ubuntu up to 24.04). Killing them ended this installer's session.
  setsid /usr/sbin/sshd >/dev/null 2>&1 || setsid sshd >/dev/null 2>&1
  sleep 1
  ssh_on_22 || ssh_anywhere
}

if ! sshd_check=$(sshd -t 2>&1) \
   && ! echo "$sshd_check" | grep -qiE "missing privilege separation|/run/sshd|/var/empty|too many listen sockets"; then
  print_warn "sshd_config does not validate; restoring the known-good copy before restarting."
  echo "$sshd_check" | head -n 3 | sed 's/^/    /'
  if [[ -f /etc/ssh/sshd_config.vpnauto.bak ]]; then
    cp -f /etc/ssh/sshd_config.vpnauto.bak /etc/ssh/sshd_config
  elif [[ -f /etc/ssh/sshd_config.dpkg-old ]]; then
    cp -f /etc/ssh/sshd_config.dpkg-old /etc/ssh/sshd_config
  fi
fi

if restart_ssh; then
  print_success "SSH active on ports: $(grep -E '^Port ' /etc/ssh/sshd_config | awk '{print $2}' | tr '\n' ' ')"
else
  {
    echo "=== $(date '+%Y-%m-%d %H:%M:%S') : ssh restart failed ==="
    echo "--- sshd -t ---";            sshd -t 2>&1
    echo "--- unit ssh ---";           systemctl status ssh  --no-pager -l 2>&1 | head -n 20
    echo "--- unit sshd ---";          systemctl status sshd --no-pager -l 2>&1 | head -n 20
    echo "--- enabled/active ---";     echo "ssh:  $(systemctl is-enabled ssh 2>/dev/null)/$(systemctl is-active ssh 2>/dev/null)"
    echo "--- sshd v2 ---";            echo "sshd: $(systemctl is-enabled sshd 2>/dev/null)/$(systemctl is-active sshd 2>/dev/null)"
    echo "--- listeners on 22 ---";    ss -tlnp 2>/dev/null | grep -E '[:.]22([[:space:]]|$)'
    echo "--- journal ---";            journalctl -u ssh -u sshd -n 20 --no-pager 2>&1
  } >>"$RESTART_LOG" 2>&1

  # Did sshd itself reject the file? sshd -t is not that test: it also reports
  # runtime directory and "Too many listen sockets" problems, and the latter is
  # caused by our own Port lines rather than by anything wrong in the file.
  too_many=$(journalctl -u ssh -u sshd -n 30 --no-pager 2>/dev/null | grep -c "Too many listen sockets")
  cfg_rejected=0
  if command -v sshd >/dev/null 2>&1; then
    err_txt=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>&1 >/dev/null) || cfg_rejected=1
  fi

  if (( too_many > 0 )); then
    print_error "sshd refused the port list: too many listen sockets."
    print_info "sshd allows at most ${PORT_BUDGET} Port lines (each one costs an IPv4 and an IPv6 socket)."
    cur=$(grep -E '^Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
    print_info "Currently: ${cur}"
    print_info "Fix: keep at most ${MAX_PORT_LINES} Port lines, then: systemctl restart ssh"
  elif ssh_on_22; then
    print_warn "The ssh unit did not restart, but sshd is already listening on port 22."
    print_info "Config is valid, so your access is not at risk. Unit: $(systemctl is-enabled ssh 2>/dev/null)/$(systemctl is-active ssh 2>/dev/null)"
    print_info "Full details written to ${RESTART_LOG}."
  elif ssh_anywhere; then
    print_warn "Port 22 is not listening, but sshd is serving another SSH port:"
    print_info "  $(ss -tlnp 2>/dev/null | grep -E '[:.](2222|3303|222|2269|777|444|555|999|1000)([[:space:]]|$)' | awk '{print $4}' | tr '\n' ' ')"
    print_info "Your access is still fine. This is why the earlier wording was wrong."
  elif (( cfg_rejected == 0 )); then
    # Nothing on any port, but the file is accepted: keep it. Reverting a
    # healthy config is what silently dropped the extra ports and the Banner.
    print_error "ssh did not start and no SSH port is listening."
    print_info "The config itself is accepted, so it is kept as is."
    print_warn "From the provider console run: mkdir -p /run/sshd && /usr/sbin/sshd -D -e"
    print_warn "Detail: cat ${RESTART_LOG}"
  else
    print_error "Could not restart SSH and nothing is listening on port 22."
    echo "$err_txt" | head -n 5 | sed 's/^/    /'
    print_info "Restoring the known-good config and retrying..."
    for bak in /etc/ssh/sshd_config.vpnauto.bak /etc/ssh/sshd_config.dpkg-old; do
      if [[ -f "$bak" ]]; then
        cp -f "$bak" /etc/ssh/sshd_config
        restart_ssh
        break
      fi
    done
    if ssh_on_22 || ssh_anywhere || systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; then
      print_success "SSH restored from the known-good config."
    else
      print_warn "ssh could not be restarted through systemd; starting sshd directly as a fallback..."
      if start_sshd_direct; then
        print_success "SSH is listening on port 22 again (started directly; the ssh unit is not usable on this host)."
      else
        print_error "SSH is NOT running. Your current session stays up; do not close it."
        print_warn "From the provider console run: mkdir -p /run/sshd && /usr/sbin/sshd"
        print_warn "If more detail is needed: cat ${RESTART_LOG}"
      fi
    fi
    print_info "Full details written to ${RESTART_LOG}."
  fi
fi

# The privilege separation directory must exist after every boot: without it
# sshd refuses to start. sshd.service normally creates it, but not always.
if [[ -d /etc/systemd/system/ssh.service.d ]] || [[ -f /etc/systemd/system/ssh.service ]]; then
  mkdir -p /etc/systemd/system/ssh.service.d
  cat >/etc/systemd/system/ssh.service.d/10-run-sshd.conf <<'EOF'
[Service]
RuntimeDirectory=sshd
RuntimeDirectoryMode=0755
EOF
  systemctl daemon-reload
fi

print_info "Registering nologin shell in /etc/shells..."
touch /etc/shells
for s in /usr/sbin/nologin /sbin/nologin /bin/false; do
  [[ -e "$s" ]] && { grep -qxF "$s" /etc/shells || echo "$s" >>/etc/shells; }
done
print_success "nologin shell registered."

print_info "Configuring rsyslog for /var/log/auth.log..."
apt_install rsyslog
# Debian writes authpriv to /var/log/auth.log by default; also keep a
# /var/log/secure copy for scripts that expect the RHEL-style path.
if ! grep -rqs '00-vpnauto-secure' /etc/rsyslog.d/ 2>/dev/null; then
  echo 'authpriv.*    /var/log/secure' >/etc/rsyslog.d/00-vpnauto-secure.conf
fi
systemctl enable rsyslog --now >/dev/null 2>&1
systemctl restart rsyslog >/dev/null 2>&1
print_success "rsyslog active (authpriv -> /var/log/auth.log + secure)."

print_info "Preparing system directories..."
# The panel's folder, laid out like the panel this copies: certificate,
# each account's IP limit, SlowDNS, UDP Custom, the scripts' libraries.
mkdir -p /usr/sbin/vpnauto/cert /usr/sbin/vpnauto/limit_ip/{ssh,vmess,vless,trojan} \
         /usr/sbin/vpnauto/slowdns /usr/sbin/vpnauto/udp /usr/sbin/vpnauto/lib /usr/sbin/vpnauto/recovery/ssh
chmod 700 /usr/sbin/vpnauto/cert
print_success "Directories created."

# Copy Menu & Scripts Logic (Supports local git clone or manual folder upload out-of-the-box!)
# REPO_OWNER/REPO_NAME/REPO_BRANCH/REPO_TARBALL are defined at the top of the
# SSH step, before install_ssh_guard needs them.

menu_install_logic() {
  print_info "Installing vpnauto management scripts & libraries..."

  local srcdir=""
  local tmpdir=""

  if [[ -n "$SCRIPT_DIR" && -d "$SCRIPT_DIR/scripts" ]]; then
    srcdir="$SCRIPT_DIR"
    print_success "Detected local installation files from: $srcdir"
  elif [[ -d "$(pwd)/scripts" ]]; then
    srcdir="$(pwd)"
    print_success "Detected local installation files from: $srcdir"
  elif [[ -d "./scripts" ]]; then
    srcdir="$(pwd)"
    print_success "Detected local installation files from: $srcdir"
  else
    tmpdir=$(mktemp -d)
    print_info "Downloading management package from GitHub..."
    wget -qO "$tmpdir/repo.tar.gz" "$REPO_TARBALL" || curl -fsSL "$REPO_TARBALL" -o "$tmpdir/repo.tar.gz"
    tar -xzf "$tmpdir/repo.tar.gz" -C "$tmpdir" >/dev/null 2>&1
    srcdir="$tmpdir/${REPO_NAME}-${REPO_BRANCH}"
    [[ ! -d "$srcdir" ]] && srcdir=$(find "$tmpdir" -maxdepth 1 -type d ! -path "$tmpdir" | head -1)
  fi

  if [[ -z "$srcdir" || ! -d "$srcdir" ]]; then
    print_error "Failed to locate installation scripts directory."
    exit 1
  fi

  mkdir -p /usr/sbin/vpnauto/lib

  if [[ -d "$srcdir/scripts/lib" ]]; then
    install -m 0644 "$srcdir/scripts/lib/"*.sh /usr/sbin/vpnauto/lib/ 2>/dev/null
  fi

  # Install command scripts into /usr/sbin (strip .sh extension). A name a
  # Debian package already uses there is never overwritten.
  if [[ -d "$srcdir/scripts" ]]; then
    find "$srcdir/scripts" -type f -name '*.sh' ! -path '*/lib/*' | while read -r file; do
      name=$(basename "$file" .sh)
      if [[ -e "/usr/sbin/$name" ]] && dpkg -S "/usr/sbin/$name" >/dev/null 2>&1; then
        print_warn "Not installing /usr/sbin/$name: a system package owns that file."; continue
      fi
      install -m 0755 "$file" "/usr/sbin/$name"
    done
  fi

  # Install main menu command
  if [[ -f "$srcdir/scripts/menu/menu.sh" ]]; then
    install -m 0755 "$srcdir/scripts/menu/menu.sh" /usr/sbin/menu
  fi

  # Install uninstaller command
  [[ -f "$srcdir/uninstall.sh" ]] && install -m 0755 "$srcdir/uninstall.sh" /usr/sbin/uninstall

  # The commit these files came from, for .commit at the end (menu-update
  # and the main menu read it). Only from a clean git checkout: a tarball
  # or local edits are no known commit.
  INSTALLED_SHA=""
  if git -C "$srcdir" rev-parse --git-dir >/dev/null 2>&1 \
     && [[ -z "$(git -C "$srcdir" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    INSTALLED_SHA=$(git -C "$srcdir" rev-parse HEAD 2>/dev/null)
  fi

  [[ -n "$tmpdir" && -d "$tmpdir" ]] && rm -rf "$tmpdir"
  print_success "Menu scripts and libraries integrated."
}
INSTALLED_SHA=""

if [[ -f "/usr/sbin/menu" ]]; then
  print_warn "Menu scripts already exist."
  echo -e "1) Skip\n2) Update Menu (default)"
  read -rp "Select [1-2]: " menu_choice
  if [[ "$menu_choice" == "1" ]]; then
    # This installer calls these helpers further down; an older install may
    # not have them, so skipping would leave the API open or Squid unchanged.
    for helper in net-guard cert-deploy udp-custom-setup slowdns-setup squid-rules haproxy-cfg xray-setup udpgw-setup sys-tune fixlog ovpn-net api-setup api-exec ohp-setup ovpn-profiles bot-notify \
                  anti-abuse \
                  zivpn-setup xp-proto vpnauto-udpauth menu-proto extra-domain old-proto-cleanup vpnauto/lib/proto.sh; do
      if [[ ! -e "/usr/sbin/${helper}" ]]; then
        print_warn "${helper} is missing; updating the menu scripts anyway."
        menu_install_logic
        break
      fi
    done
  else
    menu_install_logic
  fi
else
  menu_install_logic
fi

print_info "Initializing account database (SQLite)..."
if [[ -f /usr/sbin/vpnauto/lib/db.sh ]]; then
  . /usr/sbin/vpnauto/lib/db.sh
  db_init
  print_success "Database initialized at /usr/sbin/vpnauto/vpnauto.db."
else
  print_error "Database library missing; menu may not function."
fi

# --- Firewall: intentionally NOT touched ---
# Earlier versions wrote an nftables input filter here (policy drop) and even
# overwrote /etc/nftables.conf. That can lock you out of your own VPS, so this
# installer leaves the provider's firewall alone. The one exception is
# net-guard (installed at the end): its own nftables table keeps the API
# (8081) and UDPGW (7300) local and routes SlowDNS's udp/5300 to udp/53.
print_info "Provider firewall left untouched (net-guard only adds its own table)."

print_info "Applying network tuning for ${TIER} tier (${RAM_MB} MB RAM, ${CPU_CORES} CPU)..."
# Use a dedicated drop-in: survives unrelated packages that rewrite /etc/sysctl.conf.
cat >/etc/sysctl.d/99-vpnauto.conf <<EOF
net.ipv4.ip_forward = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = ${TCP_RMEM_MAX}
net.core.wmem_max = ${TCP_WMEM_MAX}
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_rmem = 4096 87380 ${TCP_RMEM_MAX}
net.ipv4.tcp_wmem = 4096 65536 ${TCP_WMEM_MAX}
net.ipv4.tcp_low_latency = 1
net.ipv4.tcp_max_syn_backlog = 8192
fs.file-max = ${FILE_MAX}
EOF
sysctl --system >/dev/null 2>&1
print_success "Network stack optimized."

print_header
echo -e "${LIGHT}Step 2: Server Identification${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
# VPNAUTO_DOMAIN=vpn.example.com sets it without asking. The domain is not
# required: Enter alone skips it, and the server goes by its IPv4 address
# (accounts, links and OpenVPN profiles show the IP) with a self-signed
# certificate until a domain is set in menu -> FEATURES -> 17 Change Domain
# VPS, which also gets its Let's Encrypt certificate. On a re-run, Enter
# keeps the current one (a typo here used to replace it, and the renewals of
# its certificate then stopped reaching HAProxy).
is_ipv4() {
  local o IFS=.
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $1; do (( 10#$o <= 255 )) || return 1; done
}
server_ipv4() {
  local ip
  ip=$(curl -4 -s --max-time 6 ifconfig.me 2>/dev/null | tr -d '[:space:]')
  is_ipv4 "$ip" || ip=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)
  is_ipv4 "$ip" && echo "$ip"
}
cur_domain=""
[[ -f /usr/sbin/vpnauto/domain ]] && cur_domain=$(tr -d '[:space:]' </usr/sbin/vpnauto/domain)
NO_DOMAIN=0
while true; do
  no_input=0
  if [[ -n "${VPNAUTO_DOMAIN:-}" ]]; then
    domain="$VPNAUTO_DOMAIN"; VPNAUTO_DOMAIN=""
  elif ! read -rp "Input Domain Name${cur_domain:+ [${cur_domain}]} (Enter = skip, use the IP): " domain; then
    # No input at all (stdin closed): as Enter.
    domain=""; no_input=1
  fi
  [[ -z "$domain" && -n "$cur_domain" ]] && domain="$cur_domain"
  domain="${domain// /}"; domain="${domain,,}"
  if [[ -z "$domain" ]]; then
    domain=$(server_ipv4)
    if [[ -z "$domain" ]]; then
      print_error "This server's IPv4 address was not found: enter a domain instead."
      (( no_input )) && exit 1
      continue
    fi
  fi
  # No domain (skipped, or an address typed in): the IPv4 address.
  if is_ipv4 "$domain"; then NO_DOMAIN=1; break; fi
  if [[ "$domain" =~ ^[0-9.]+$ ]]; then
    print_error "${domain} is not an IPv4 address (each part 0-255)."
    (( no_input )) && exit 1
    continue
  fi
  # A pasted URL ("https://vpn.example.com/") broke the certificate step and
  # left 80/443 down; odd characters would also reach nginx and HAProxy.
  if [[ "$domain" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then break; fi
  print_error "Enter a domain name only, e.g. vpn.example.com (no http://, no slash), or just Enter."
  (( no_input )) && exit 1
done
echo -e "$domain" >/usr/sbin/vpnauto/domain
if (( NO_DOMAIN )); then
  print_success "No domain for now: the server uses its IP, ${domain}."
  print_info "Set a domain later: menu -> FEATURES -> 17 Change Domain VPS."
else
  print_success "Domain set to: $domain"
fi

# SlowDNS's nameserver (NS), asked here so SlowDNS for SSH, VMess, VLESS and
# Trojan runs as soon as the install ends; Enter leaves it for menu ->
# FEATURES -> 19 -> Start SlowDNS. VPNAUTO_NS=dns.example.com sets it
# without asking. It needs a domain: the NS record points to it. A server
# that has one already keeps it (Change Nameserver in the same menu).
SD_NS=""
if grep -qs '^NSDOMAIN=.' /usr/sbin/vpnauto/slowdns/slowdns.conf; then
  :
elif (( NO_DOMAIN )); then
  print_info "SlowDNS needs a domain: set one, then its nameserver in menu -> FEATURES -> 19."
else
  echo -e "${CYAN}SlowDNS nameserver: a subdomain whose NS record points to ${domain}${NC}"
  while true; do
    no_input=0
    if [[ -n "${VPNAUTO_NS:-}" ]]; then
      SD_NS="$VPNAUTO_NS"; VPNAUTO_NS=""
    elif ! read -rp "Input SlowDNS Nameserver, e.g. dns.example.com (Enter = later): " SD_NS; then
      SD_NS=""; no_input=1
    fi
    SD_NS="${SD_NS// /}"; SD_NS="${SD_NS,,}"
    [[ -z "$SD_NS" ]] && break
    if [[ "$SD_NS" == "$domain" ]]; then
      print_error "The nameserver must be another name than the domain, e.g. dns.${domain#*.}"
    elif [[ "$SD_NS" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
      break
    else
      print_error "Enter a name only, e.g. dns.example.com (no http://, no slash), or just Enter."
    fi
    (( no_input )) && { SD_NS=""; break; }
  done
  if [[ -n "$SD_NS" ]]; then
    print_success "SlowDNS nameserver: ${SD_NS} (DNS: NS record ${SD_NS} -> ${domain})"
  else
    print_info "SlowDNS left for later: menu -> FEATURES -> 19 -> Start SlowDNS."
  fi
fi
sleep 1

# Known sha256 of the third-party binaries downloaded at install time; they
# run as root. udp-custom: http-custom/udp-custom commit fcf8392 (the
# Potato's UDP Custom server, amd64 only). dnstt-server:
# upstream v1.20260501.0 built by this project (bin/dnstt/README.md),
# used on arm64 (amd64 build kept for rollback); amd64 runs ePro's SlowDNS
# server (bin/epro/README.md).
# A file that no longer matches is refused: a changed upload needs a new
# release of this project, not a silent swap. (Same table in lib/common.sh.)
asset_sha256() {
  case "$1" in
    udp-custom-linux-amd64)   echo "2a1b5584c7947feb5a02e847e09795751024f63ce7137a353c2b9c2a4282d636" ;;
    # ePro Dev Team's SlowDNS server for HTTP Custom 8.1.5.942 (bin/epro/README.md)
    slowdns-epro-linux-amd64) echo "4a455c89e219cc7d045beaf425f3870a023056bbe593aeb9be55f2f2948f98b7" ;;
    dnstt-server-linux-amd64) echo "5d8cbd72abf12bd04a50649204d9013605eb35213ffc508c8909d5254d349493" ;;
    dnstt-server-linux-arm64) echo "463e5f56bbb21c74028bbd32b9c22f9a3a5e52a3120f92e51a8c5dd6e6bff2d2" ;;
    # risqinf/websocket-proxy v1.3.1 (the Go fallback engine; GitHub's digests)
    ssh-ws-v1.3.1-linux-amd64.tar.gz) echo "df261d8b3f558292e9d3138c5ac9bc7b981921cfaf7084313e5128660fd63dda" ;;
    ssh-ws-v1.3.1-linux-arm64.tar.gz) echo "b34e872b996ea91b30ee995ff2ee2fce847c6c2e159c68b2f0fdc5ba257aa9ec" ;;
    ssh-ws-v1.3.1-linux-armv7.tar.gz) echo "14563ab24c7a657e1de6a8d5ff5d04b4ac7a516c6252341763542205fc8f6cf0" ;;
    # vpnauto/sshws commit 85f8f0f: the wild-HTTP engine (pure C), amd64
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

# Install Dropbear 2019.78 (the version this project pins; do not change it,
# it is the build the VPN apps were tested against).
DROPBEAR_VERSION="2019.78"
# The release tarball (the same from both mirrors and as Debian's
# dropbear_2019.78.orig.tar.bz2).
DROPBEAR_SHA256="525965971272270995364a0eb01f35180d793182e63dd0b0c3eb0292291644a4"
dropbear_installed_version() {
  [[ -x /usr/sbin/dropbear ]] || { echo ""; return; }
  /usr/sbin/dropbear -V 2>&1 | head -1 | grep -oE '[0-9]{4}\.[0-9]+' | head -1
}

# Compile-time limits (localoptions.h, read by the 2019.78 build). Every
# customer behind HAProxy, ssh-ws or SlowDNS reaches Dropbear from 127.0.0.1,
# so its cap on connections still logging in per address (5) was one cap for
# all of them: 5 slow or idle handshakes refused every other login.
dropbear_localoptions() {
  cat >localoptions.h <<'EOF'
/* vpnauto: customers behind HAProxy and ssh-ws share 127.0.0.1. */
#define MAX_UNAUTH_PER_IP 64
#define MAX_UNAUTH_CLIENTS 128
EOF
}

dropbear_install_logic() {
  print_info "Compiling Dropbear ${DROPBEAR_VERSION} for Debian 13..."
  if ! apt_install build-essential zlib1g-dev wget bzip2; then
    print_error "build-essential/zlib1g-dev could not be installed (log: ${APT_LOG}); Dropbear not built."
    return 1
  fi
  cd /usr/local/src || exit 1
  # -O: a partial file an interrupted run left would otherwise stay (wget
  # saves the new one as .1) and fail the checksum.
  if ! wget -qO "dropbear-${DROPBEAR_VERSION}.tar.bz2" "https://matt.ucc.asn.au/dropbear/releases/dropbear-${DROPBEAR_VERSION}.tar.bz2" &&
     ! wget -qO "dropbear-${DROPBEAR_VERSION}.tar.bz2" "https://dropbear.nl/mirror/releases/dropbear-${DROPBEAR_VERSION}.tar.bz2"; then
    rm -f "dropbear-${DROPBEAR_VERSION}.tar.bz2"
    print_error "Could not download Dropbear ${DROPBEAR_VERSION}."
    print_warn "The running Dropbear was left untouched."
    return 1
  fi
  if ! echo "${DROPBEAR_SHA256}  dropbear-${DROPBEAR_VERSION}.tar.bz2" | sha256sum -c --quiet >/dev/null 2>&1; then
    print_error "The Dropbear download does not match its known checksum; not installed."
    print_warn "The running Dropbear was left untouched."
    rm -f "dropbear-${DROPBEAR_VERSION}.tar.bz2"
    return 1
  fi
  if ! tar xjf "dropbear-${DROPBEAR_VERSION}.tar.bz2" >/dev/null 2>&1; then
    print_error "Could not unpack the Dropbear source archive."
    rm -f "dropbear-${DROPBEAR_VERSION}.tar.bz2"
    return 1
  fi
  cd "dropbear-${DROPBEAR_VERSION}" || exit 1
  dropbear_localoptions
  # Debian's dropbear-bin (FEATURES 5 > Default System) owns /usr/sbin/dropbear:
  # removed once the build is ready, so an apt upgrade cannot put it back.
  if ! { ./configure --prefix=/usr --sysconfdir=/etc/dropbear >/dev/null 2>&1 &&
         make -j"$(nproc)" >/dev/null 2>&1 &&
         { ! dpkg-query -W -f='${Status}' dropbear-bin 2>/dev/null | grep -q 'ok installed' ||
           dpkg -r dropbear-bin >/dev/null 2>&1 || true; } &&
         make install >/dev/null 2>&1; }; then
    cd .. && rm -fr "dropbear-${DROPBEAR_VERSION}" "dropbear-${DROPBEAR_VERSION}.tar.bz2"
    print_error "Dropbear ${DROPBEAR_VERSION} did not build; see build-essential and zlib1g-dev."
    print_warn "The running Dropbear (if any) was left untouched."
    return 1
  fi
  cd ..
  rm -fr "dropbear-${DROPBEAR_VERSION}" "dropbear-${DROPBEAR_VERSION}.tar.bz2"

  cat >/etc/systemd/system/dropbear.service <<'EOF'
[Unit]
Description=Dropbear SSH Server
After=network.target rsyslog.service

[Service]
Type=simple
ExecStart=/usr/sbin/dropbear -g -k -F -R -p 109 -p 143 -p 90 -p 69 -b /etc/issue.net -r /etc/dropbear/dropbear_rsa_host_key -W 65536
Restart=always

[Install]
WantedBy=multi-user.target
EOF

  mkdir -p /etc/dropbear
  [ -f /etc/dropbear/dropbear_rsa_host_key ] || dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1
  # The default banner only on a server without one of the operator's own
  # (menu-banner, a restore): a Dropbear rebuild on a re-run replaced it.
  if [[ ! -s /etc/issue.net ]] || [[ "$(cat /etc/issue.net)" == "<p>vpnauto</p>" ]] \
     || ! grep -q '<' /etc/issue.net; then
  cat >/etc/issue.net <<'ISSUE_EOF'
<p>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<b><font color="#00FF66">🇲🇨 TERHUBUNG KE SERVER 🇲🇨</font></b><br>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<br>
<small><font color="#FFA500">⚡ <b>KONEKSI LEMOT / SERING DC?</b> ⚡</font></small><br>
<font color="#444444"><small>Upgrade ke akun VIP Premium<br>agar full speed &amp; stabil!</small></font><br>
<br>
<font color="#00D2FF">👥 <b>Grup Diskusi Telegram:</b></font><br>
<small>👉 <b>https://t.me/Vpnauto_Chat</b></small><br>
<br>
<font color="#00D2FF">📢 <b>Channel Info &amp; Update:</b></font><br>
<small>👉 <b>https://t.me/channel_Vpnauto</b></small><br>
<br>
<font color="#FF5555">🛒 <b>Web Resmi Pembelian:</b></font><br>
<small>👉 <b>https://www.vpnauto.web.id/login</b></small><br>
<br>
<font color="#3DDC84">📲 <b>Download Aplikasi Play Store:</b>&nbsp;👇</font><br>
<small><b>https://play.google.com/store/apps/details?id=com.vpnauto</b></small><br>
<br>
<font color="#00FF88"><b>━━━━━━━━━━━━━━━━━━━━━</b></font><br>
<small><font color="#888888"><i>Terima kasih telah berlangganan</i></font></small>
</p>
ISSUE_EOF
  fi
  systemctl daemon-reload
  # restart, not "enable --now": on a rebuild the old binary is still running
  # and "--now" leaves it running. A restart ends the Dropbear sessions.
  systemctl enable dropbear >/dev/null 2>&1
  systemctl restart dropbear >/dev/null 2>&1
  ensure_enabled dropbear
  check_service dropbear
  # Report the version that actually runs. The binary lives in /usr/sbin, so a
  # distro package (2018.76 on Debian 13) can shadow the freshly built one and
  # the install would otherwise look fine while running the wrong build.
  local got; got="$(dropbear_installed_version)"
  if [[ "$got" == "$DROPBEAR_VERSION" ]]; then
    print_success "Dropbear ${got} running on ports 90, 109, 143 and 69."
  else
    print_warn "Dropbear ${got:-tidak diketahui} is running, expected ${DROPBEAR_VERSION}."
    print_info "Check: /usr/sbin/dropbear -V   and   which -a dropbear"
    print_info "Rebuild it from the menu: FEATURES -> 5 (Change Dropbear Version)."
  fi
}

print_header
echo -e "${LIGHT}Step 3: Component Installation${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

# "already running" is not good enough: the version has to be the pinned one,
# otherwise a distro build keeps running forever because the step is skipped.
DB_WANT="${DROPBEAR_VERSION}"
DB_HAVE="$(dropbear_installed_version)"
if systemctl is-active dropbear &>/dev/null && [[ "$DB_HAVE" == "$DB_WANT" ]]; then
  print_success "Dropbear ${DB_HAVE} is already running (target version)."
elif systemctl is-active dropbear &>/dev/null; then
  print_warn "Dropbear ${DB_HAVE:-?} is running but this project pins ${DB_WANT}; rebuilding."
  print_info "The service keeps serving during the build; Dropbear customers reconnect once it restarts."
  dropbear_install_logic
else
  # No Dropbear running: SSH over WS/SSL (ssh-ws, HAProxy) and SlowDNS all
  # end at 127.0.0.1:109, so the install cannot go on without it.
  if ! dropbear_install_logic || ! systemctl is-active --quiet dropbear; then
    print_error "Dropbear is required (SSH WS/SSL and SlowDNS use it). Check the VPS's internet, then run the installer again."
    exit 1
  fi
fi
cd /root || exit 1

# Install SSH-over-WebSocket proxy: GO-TUNNEL PRO
SSHWS_VERSION="v1.3.1"
# The unit for either engine (Go or wild-HTTP C): same flags. Written by
# both install paths, so the C engine is never left without one when the Go
# download failed.
sshws_write_unit() {
  cat >/etc/systemd/system/ssh-ws.service <<'EOF'
[Unit]
Description=SSH WebSocket Proxy
After=network.target dropbear.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/sbin/ssh-ws -b 0.0.0.0 -p 8888 -t 127.0.0.1:109 -logs /var/log/ssh-ws.log --auth-log /var/log/auth.log --api-port 8081
Restart=always
RestartSec=5
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

sshws_install_logic() {
  print_info "Installing SSH-WebSocket proxy (GO-TUNNEL PRO ${SSHWS_VERSION})..."

  local arch asset
  case "$(uname -m)" in
  x86_64) arch="linux-amd64" ;;
  aarch64) arch="linux-arm64" ;;
  armv7l) arch="linux-armv7" ;;
  *)
    print_error "Unsupported architecture: $(uname -m)"
    return 1
    ;;
  esac
  asset="ssh-ws-${SSHWS_VERSION}-${arch}.tar.gz"

  # Upstream fallback engine (Go). This is the only URL in the project that
  # still points at another owner: there is no vpnauto mirror of
  # websocket-proxy yet, so rewriting it here would make the fallback download
  # fail. Create vpnauto/websocket-proxy with the same release assets first,
  # then change this line.
  local base="https://github.com/risqinf/websocket-proxy/releases/download/${SSHWS_VERSION}"
  local tmp
  tmp="$(mktemp -d)"

  if ! wget -qO "${tmp}/ssh-ws.tar.gz" "${base}/${asset}"; then
    print_error "Failed to download ${asset}."
    rm -rf "$tmp"
    return 1
  fi
  # The .sha256 inside the archive proves nothing about the archive itself.
  if ! asset_ok "${tmp}/ssh-ws.tar.gz" "$asset"; then
    print_error "${asset}: the download does not match its known checksum; not installed."
    rm -rf "$tmp"
    return 1
  fi

  tar -xzf "${tmp}/ssh-ws.tar.gz" -C "$tmp" >/dev/null 2>&1
  local bin
  bin=$(find "$tmp" -maxdepth 1 -type f -name 'ssh-ws-*' ! -name '*.tar.gz' ! -name '*.sha256' | head -1)
  [[ -z "$bin" ]] && bin=$(find "$tmp" -maxdepth 1 -type f -name 'ssh-ws' | head -1)

  if [[ -z "$bin" ]]; then
    print_error "ssh-ws binary not found in archive."
    rm -rf "$tmp"
    return 1
  fi
  # Keep the previous binary so a bad upgrade can be undone automatically.
  [[ -x /usr/sbin/ssh-ws ]] && cp -f /usr/sbin/ssh-ws /usr/sbin/ssh-ws.prev 2>/dev/null
  install -m 0755 "$bin" /usr/sbin/ssh-ws
  rm -rf "$tmp"

  sshws_write_unit
  systemctl enable ssh-ws --now >/dev/null 2>&1
  ensure_enabled ssh-ws
  sleep 2

  # Self-heal: if the new binary does not run, restore the previous one.
  if ! systemctl is-active --quiet ssh-ws 2>/dev/null && [[ -x /usr/sbin/ssh-ws.prev ]]; then
    print_warn "ssh-ws did not start; restoring the previous binary..."
    cp -f /usr/sbin/ssh-ws.prev /usr/sbin/ssh-ws
    systemctl restart ssh-ws >/dev/null 2>&1
  fi
  if systemctl is-active --quiet ssh-ws 2>/dev/null; then
    print_success "SSH-WebSocket proxy running on port 8888 (-> SSH 109)."
  else
    print_error "ssh-ws failed to start. Last log lines:"
    journalctl -u ssh-ws -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
    print_warn "If a library is missing: apt-get install -y libidn2-0"
  fi
}

if systemctl is-active ssh-ws &>/dev/null; then
  print_success "SSH-WebSocket proxy already running."
else
  sshws_install_logic
fi

# --- Wild-HTTP engine (pure-C ssh-ws from vpnauto/sshws) ---
# Accepts any method, path and HTTP version (e.g. 'GET /cdn-cgi/trace HTTP/69')
# and always answers 200 OK / 101, which is what makes odd payloads and picky
# ISPs work. amd64 only. It is the one engine on amd64 (the Go build stays
# only as the fallback below).
wildhttp_install_logic() {
  if [[ "$(uname -m)" != "x86_64" ]]; then
    print_warn "Wild-HTTP engine is amd64 only; skipping on $(uname -m)."
    return 0
  fi
  if [[ -x /usr/sbin/ssh-ws ]] && strings /usr/sbin/ssh-ws 2>/dev/null | grep -q "Pure C"; then
    # Installed, but maybe not running: no unit (the Go step failed) or
    # stopped.
    [[ -f /etc/systemd/system/ssh-ws.service ]] || sshws_write_unit
    systemctl is-active --quiet ssh-ws 2>/dev/null || systemctl enable ssh-ws --now >/dev/null 2>&1
    print_success "Wild-HTTP engine already installed."
    return 0
  fi

  print_info "Installing the wild-HTTP WS engine (pure C)..."
  apt_install libidn2-0

  local tmp; tmp=$(mktemp)
  # A fixed commit and its checksum: it runs as root and faces the internet.
  if ! curl -fsSL --proto '=https' "https://raw.githubusercontent.com/vpnauto/sshws/700acbd607105eed7b43f09b714b3d7b4583c0cd/bin/amd64/ssh-ws" -o "$tmp"; then
    print_warn "Could not download the wild-HTTP engine; keeping the stock one."
    rm -f "$tmp"; return 0
  fi
  if ! asset_ok "$tmp" ssh-ws-wild-amd64; then
    print_warn "The wild-HTTP engine download does not match its checksum; keeping the stock engine."
    rm -f "$tmp"; return 0
  fi

  # The Go engine stays on disk only as this function's fallback below; the
  # C copy in ssh-ws.wild is a spare that needs no download.
  [[ -x /usr/sbin/ssh-ws ]] && cp -f /usr/sbin/ssh-ws /usr/sbin/ssh-ws.go
  install -m 0755 "$tmp" /usr/sbin/ssh-ws
  install -m 0755 "$tmp" /usr/sbin/ssh-ws.wild
  rm -f "$tmp"

  [[ -f /etc/systemd/system/ssh-ws.service ]] || sshws_write_unit
  systemctl enable ssh-ws >/dev/null 2>&1
  systemctl restart ssh-ws >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet ssh-ws 2>/dev/null; then
    print_success "Wild-HTTP engine active (any payload -> 200 OK)."
  else
    print_warn "Wild engine did not start; restoring the Go engine."
    if [[ -x /usr/sbin/ssh-ws.go ]]; then
      cp -f /usr/sbin/ssh-ws.go /usr/sbin/ssh-ws
      systemctl restart ssh-ws >/dev/null 2>&1
    fi
    journalctl -u ssh-ws -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
  fi
}

# Allow skipping with VPNAUTO_WILD=0 (e.g. on a host you do not trust).
if [[ "${VPNAUTO_WILD:-1}" == "1" ]]; then
  wildhttp_install_logic
else
  print_info "Wild-HTTP engine skipped (VPNAUTO_WILD=0)."
fi

print_info "Checking security module (AppArmor)..."
if command -v aa-status >/dev/null 2>&1 && aa-status --enabled >/dev/null 2>&1; then
  print_success "AppArmor enabled (nginx/haproxy profiles are not enforced by default)."
else
  print_info "AppArmor not active; continuing."
fi

# --- BadVPN UDPGW (UDP gateway on 7100-7600, for games/VoIP over SSH) ---
# udpgw-setup (scripts/system/udpgw-setup.sh) builds BadVPN once and runs one
# instance per port on 127.0.0.1. A port something else already serves is
# left to it: the wild-HTTP WS engine (installed above) runs its own UDPGW on
# 7300, and two servers on one port only crash-loop and fill the journal.
print_info "Setting up BadVPN UDPGW (7100-7600)..."
if /usr/sbin/udpgw-setup install; then
  print_success "UDPGW ready on 127.0.0.1:7100-7600."
else
  print_warn "UDPGW is not complete (see above); the rest of the install continues."
fi

print_info "Obtaining SSL Certificates (Let's Encrypt)..."
apt_need socat lsof certbot

# Certificate issuance. Let's Encrypt validates HTTP-01 on port 80 only.
#  - On a re-run, HAProxy already holds port 80 and sends
#    /.well-known/acme-challenge/ to nginx, which serves it from the webroot:
#    certbot --webroot then needs nothing stopped, and its renewals neither.
#  - On a first install (HAProxy not configured yet), or when the webroot
#    route does not answer, certbot answers the challenge itself
#    (--standalone) and HAProxy is stopped for those few seconds.
# A DNS-01 setup with the Cloudflare API is documented in the README.
mkdir -p /var/www/html/vpnauto/.well-known/acme-challenge
LE_EMAIL="admin@${domain}"
LE_OK=0
certbot_issue() {
  local how="$1" extra="$2"
  # shellcheck disable=SC2086 # $how and $extra hold several arguments
  certbot certonly $how --preferred-challenges http \
    --agree-tos --email "$LE_EMAIL" -d "$domain" $extra \
    --non-interactive --keep-until-expiring >>/var/log/vpnauto-certbot.log 2>&1
}
le_webroot_ready() {
  systemctl is-active --quiet haproxy 2>/dev/null && systemctl is-active --quiet nginx 2>/dev/null &&
    grep -qs 'is_acme req.payload(0,0)' /etc/haproxy/haproxy.cfg
}

if (( NO_DOMAIN )); then
  # Let's Encrypt certifies domain names only.
  print_info "No domain: the certificate is self-signed until one is set (FEATURES -> 17)."
elif openssl x509 -noout -checkend 2592000 -in "/etc/letsencrypt/live/${domain}/fullchain.pem" >/dev/null 2>&1; then
  # A re-run must not touch a certificate that is still good.
  print_success "Let's Encrypt certificate for ${domain} is valid for 30+ days; keeping it."
  LE_OK=1
else
  if le_webroot_ready; then
    print_info "Requesting the certificate through nginx's webroot (nothing is stopped)..."
    if certbot_issue "--webroot -w /var/www/html/vpnauto" "" ||
       certbot_issue "--webroot -w /var/www/html/vpnauto" "-d www.${domain}"; then
      LE_OK=1
    fi
  fi
  if [[ "$LE_OK" -eq 0 ]]; then
    # Was HAProxy running before? Only stop what is actually holding port 80.
    HAPROXY_WAS_ACTIVE=0
    systemctl is-active --quiet haproxy 2>/dev/null && HAPROXY_WAS_ACTIVE=1
    if (( HAPROXY_WAS_ACTIVE == 1 )); then
      print_info "Freeing port 80 for the ACME challenge (HAProxy stops for a few seconds)..."
      # If this session dies while HAProxy is down (the admin may be
      # connected through it), bring it back in 3 minutes anyway.
      systemd-run --quiet --unit=vpnauto-haproxy-guard --on-active=180 \
        /bin/systemctl start haproxy >/dev/null 2>&1
      systemctl stop haproxy
    fi
    if certbot_issue "--standalone" "" || certbot_issue "--standalone" "-d www.${domain}"; then
      LE_OK=1
    fi
    if (( HAPROXY_WAS_ACTIVE == 1 )); then
      systemctl start haproxy
      systemctl stop vpnauto-haproxy-guard.timer >/dev/null 2>&1
      sleep 2
      if ss -tlnH 2>/dev/null | grep -qE '[:.]443([[:space:]]|$)'; then
        print_success "HAProxy back on 80/443."
      else
        print_error "HAProxy did not come back on 443."
        print_warn "Check: systemctl status haproxy --no-pager -l"
      fi
    fi
  fi
fi
# Renewals: copy each renewed certificate into HAProxy, and free port 80
# for standalone renewals. Without these the HAProxy copy expired at day 90.
/usr/sbin/cert-deploy --hooks >/dev/null 2>&1 || print_warn "Could not write the certbot renewal hooks."
if [[ "$LE_OK" -eq 1 ]]; then
  # certbot runs the deploy hook on renewals only, not on certonly: install
  # this certificate into HAProxy now (a re-run that skips the HAProxy step
  # kept serving the old or self-signed one).
  /usr/sbin/cert-deploy >/dev/null 2>&1 || true
  print_success "Let's Encrypt certificate obtained."
elif (( ! NO_DOMAIN )); then
  print_info "certbot did not finish; see /var/log/vpnauto-certbot.log"
fi

if (( ! NO_DOMAIN )) && [[ -f /etc/letsencrypt/live/$domain/fullchain.pem && -f /etc/letsencrypt/live/$domain/privkey.pem ]]; then
  cp "/etc/letsencrypt/live/$domain/fullchain.pem" /usr/sbin/vpnauto/cert/cert.crt
  cp "/etc/letsencrypt/live/$domain/privkey.pem" /usr/sbin/vpnauto/cert/cert.key
  chmod 644 /usr/sbin/vpnauto/cert/cert.crt
  chmod 600 /usr/sbin/vpnauto/cert/cert.key
  print_success "Let's Encrypt certificates issued."
elif (( NO_DOMAIN )); then
  # A re-run keeps the certificate that is still valid for this address:
  # the TLS links customers have pin it (pcs=).
  _crt=/usr/sbin/vpnauto/cert/cert.crt _key=/usr/sbin/vpnauto/cert/cert.key
  if [[ -s "$_crt" && -s "$_key" ]] \
     && openssl x509 -in "$_crt" -noout -ext subjectAltName 2>/dev/null \
          | tr ',' '\n' | tr -d ' ' | grep -qxF "IPAddress:${domain}" \
     && openssl x509 -in "$_crt" -noout -checkend 2592000 >/dev/null 2>&1 \
     && [[ "$(openssl x509 -in "$_crt" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in "$_key" -pubout 2>/dev/null)" ]]; then
    print_success "Self-signed certificate for ${domain} kept."
  elif openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
         -keyout "${_key}.new" -out "${_crt}.new" \
         -subj "/C=ID/ST=Jakarta/L=Jakarta/O=vpnauto/CN=${domain}" \
         -addext "subjectAltName=IP:${domain}" >/dev/null 2>&1; then
    chmod 600 "${_key}.new"; chmod 644 "${_crt}.new"
    mv -f "${_key}.new" "$_key"; mv -f "${_crt}.new" "$_crt"
    print_success "Self-signed certificate created for ${domain}."
  else
    rm -f "${_key}.new" "${_crt}.new"
    print_error "Could not create a self-signed certificate for ${domain} (openssl failed)."
  fi
  unset _crt _key
else
  print_warn "Let's Encrypt failed for ${domain} (DNS not pointing here yet?)."
  print_info "Detail: tail -n 20 /var/log/vpnauto-certbot.log"
  print_info "Needed: an A record for ${domain} -> this server, and port 80 reachable."
  resolved=$(getent hosts "$domain" 2>/dev/null | awk '{print $1}' | head -1)
  if [[ -z "$resolved" ]]; then
    print_warn "${domain} does not resolve yet (no A record)."
  else
    myip=$(curl -s --max-time 5 ifconfig.me 2>/dev/null)
    print_info "${domain} resolves to ${resolved}${myip:+, this server is ${myip}}."
  fi
  _crt=/usr/sbin/vpnauto/cert/cert.crt _key=/usr/sbin/vpnauto/cert/cert.key
  if [[ -s "$_crt" && -s "$_key" ]] \
     && openssl x509 -in "$_crt" -noout -subject -nameopt RFC2253 2>/dev/null | grep -qF "CN=${domain},O=vpnauto," \
     && openssl x509 -in "$_crt" -noout -checkend 2592000 >/dev/null 2>&1 \
     && [[ "$(openssl x509 -in "$_crt" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in "$_key" -pubout 2>/dev/null)" ]]; then
    print_info "Keeping the self-signed certificate for ${domain} (the links customers have pin it)."
  else
    print_info "Generating a self-signed certificate instead so TLS keeps working..."
    if openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
         -keyout "${_key}.new" -out "${_crt}.new" \
         -subj "/C=ID/ST=Jakarta/L=Jakarta/O=vpnauto/CN=${domain}" >/dev/null 2>&1; then
      chmod 600 "${_key}.new"; chmod 644 "${_crt}.new"
      mv -f "${_key}.new" "$_key"; mv -f "${_crt}.new" "$_crt"
      print_success "Self-signed certificate created."
    else
      rm -f "${_key}.new" "${_crt}.new"
      print_error "Could not create a self-signed certificate (openssl failed)."
    fi
  fi
  unset _crt _key
  print_info "Later, enter the same domain in FEATURES -> 17 (Change Domain VPS) for a real one."
fi

# HAProxy reads cert.pem. On a re-run the HAProxy step may be skipped (Enter
# = Skip), so a certificate written above goes into it here; a reload keeps
# customers connected, and the previous file comes back if HAProxy refuses it.
_pem=/usr/sbin/vpnauto/cert/cert.pem
if [[ -f "$_pem" && -s /usr/sbin/vpnauto/cert/cert.crt && -s /usr/sbin/vpnauto/cert/cert.key ]] \
   && ! cmp -s <(cat /usr/sbin/vpnauto/cert/cert.crt /usr/sbin/vpnauto/cert/cert.key) "$_pem"; then
  cp -p "$_pem" "${_pem}.prev"
  ( umask 077; cat /usr/sbin/vpnauto/cert/cert.crt /usr/sbin/vpnauto/cert/cert.key >"${_pem}.new" ) \
    && chmod 600 "${_pem}.new" && mv -f "${_pem}.new" "$_pem"
  if systemctl is-active --quiet haproxy; then
    if haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1 && systemctl reload haproxy >/dev/null 2>&1; then
      print_success "HAProxy now serves the new certificate."
    else
      mv -f "${_pem}.prev" "$_pem"
      print_warn "HAProxy refused the new certificate; it keeps the previous one."
    fi
  fi
  rm -f "${_pem}.prev"
fi
unset _pem

nginx_install_logic() {
  print_info "Configuring Nginx Enterprise Node..."
  # A kernel without IPv6 (ipv6.disable=1): the packaged default site listens
  # on [::]:80, nginx cannot start, its postinst fails and dpkg leaves nginx
  # half-configured, so the install stopped here (103.134.154.48, 2026-12-10).
  # Install it without starting it (policy-rc.d), and drop the stock site a
  # failed earlier run left enabled; our own config below has no [::] listen.
  if [[ ! -e /proc/net/if_inet6 ]] && ! apt_installed nginx; then
    print_warn "IPv6 is disabled on this VPS: installing nginx without its IPv6 default site."
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null
    # Ours even when the image ships one (often "exit 0", which lets the
    # start happen): that one is set aside and put back right after, also
    # when the install is stopped meanwhile (inst_exit).
    [[ -e "$POLICY_RC" ]] && mv -f "$POLICY_RC" "$POLICY_SAVED"
    POLICY_OURS=1
    printf '#!/bin/sh\nexit 101\n' >"$POLICY_RC" && chmod 755 "$POLICY_RC"
    apt_install nginx
    local rc=$?
    # Never leave it behind: it would stop every later service from starting.
    policy_restore
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null
    (( rc == 0 )) || apt_need nginx
  fi
  apt_need nginx
  # Keep the packaged file only: copying ours over it on a re-install left
  # uninstall (and the validation fallback below) nothing clean to restore.
  if [[ -f /etc/nginx/nginx.conf ]] && ! grep -q "vpnauto.conf" /etc/nginx/nginx.conf; then
    cp -f /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig 2>/dev/null
  fi

  mkdir -p /var/www/html/vpnauto
  chmod 755 /var/www/html/vpnauto

  # A plain landing page so port 80/443 answer normal HTTP requests too.
  # Without it the catch-all 'return 444' makes any non-WebSocket test look
  # like the port is dead, which is misleading when diagnosing.
  cat >/var/www/html/vpnauto/index.html <<'HTML'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>vpnauto</title>
<style>
  body{background:#0d1117;color:#c9d1d9;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;
       margin:0;display:flex;min-height:100vh;align-items:center;justify-content:center}
  .box{max-width:560px;padding:32px;text-align:center}
  h1{color:#00ff88;font-size:22px;margin:0 0 8px}
  p{color:#8b949e;font-size:14px;margin:6px 0}
  a{color:#00d2ff;text-decoration:none}
  .ok{display:inline-block;margin-top:16px;padding:6px 14px;border:1px solid #00ff88;
      border-radius:20px;color:#00ff88;font-size:13px}
</style>
</head>
<body>
  <div class="box">
    <h1>vpnauto</h1>
    <p>Server aktif dan siap melayani.</p>
    <span class="ok">HTTP port 80 OK</span>
    <p style="margin-top:20px">
      Telegram: <a href="https://t.me/channel_Vpnauto">Channel</a> &middot;
      <a href="https://t.me/Vpnauto_Chat">Grup</a><br>
      Web: <a href="https://www.vpnauto.web.id/login">vpnauto.web.id</a>
    </p>
  </div>
</body>
</html>
HTML

  # Essential: nginx's stock site also does "listen 80" and would fight
  # HAProxy for port 80 (HAProxy could not bind -> 80/WS dead). Remove it,
  # and set an explicit limit so nothing (e.g. badvpn's huge fd count)
  # consumes all file descriptors at once.
  rm -f /etc/nginx/sites-enabled/default 2>/dev/null

  cat >/etc/nginx/nginx.conf <<EOF
user www-data;
worker_processes auto;
worker_rlimit_nofile ${NGX_RLIMIT};

events {
    worker_connections ${NGX_CONN};
    multi_accept on;
    use epoll;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 300;
    keepalive_requests 10000;
    server_tokens off;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    access_log off;
    error_log /var/log/nginx/error.log crit;

    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    include /etc/nginx/vpnauto.conf;
}
EOF

  cat >/etc/nginx/vpnauto.conf <<EOF
upstream ssh_ws {
    server 127.0.0.1:8888;
    keepalive 32;
}

map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    # Bind on all interfaces, NOT 127.0.0.1. HAProxy listens on 0.0.0.0:80 and
    # a wildcard bind loses to a specific-address bind, so nginx on loopback
    # made HAProxy fail its whole "bind *:80 ... bind *:443" block: 80 went to
    # nginx and 443/447/8443/2083 were not listening at all. Port 81 is never
    # published to clients, it only has to be reachable from HAProxy.
    listen 0.0.0.0:81 default_server proxy_protocol;
    server_name ${domain} www.${domain};

    location /ssh {
        if (\$http_upgrade != "websocket") { return 444; }
        proxy_pass http://ssh_ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
        proxy_buffering off;
    }

    location /vpnauto/ {
        alias /var/www/html/vpnauto/;
        autoindex on;
    }

    # Static files for an HTTP-01 challenge: HAProxy sends
    # /.well-known/acme-challenge/ on port 80 here, so certbot --webroot
    # issues and renews certificates without stopping anything.
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html/vpnauto;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        # Serve the site from its real document root. "root" was missing here,
        # so try_files resolved \$uri against nginx's compiled-in default and
        # both the landing page and the ACME files answered 404.
        root /var/www/html/vpnauto;
        # Normal HTTP: serve the landing page (root of the site) or the file.
        try_files \$uri \$uri/ /index.html =404;

        # WebSocket upgrade (SSH over WS): tunnel to the proxy.
        proxy_pass http://ssh_ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
        proxy_buffering off;
    }
}
EOF
  # Validate before restarting: a broken nginx.conf would take 80/443 down too.
  if ! nginx -t >/dev/null 2>&1; then
    print_error "Nginx config failed validation; showing the reason:"
    nginx -t 2>&1 | tail -n 5 | sed 's/^/    /'
    print_warn "Restoring the packaged default nginx.conf so nginx can start."
    [[ -f /etc/nginx/nginx.conf.orig ]] && cp -f /etc/nginx/nginx.conf.orig /etc/nginx/nginx.conf
  fi
  systemctl daemon-reload
  systemctl enable nginx --now >/dev/null 2>&1
  # enable --now does nothing to a unit that is already running, so an
  # "Overwrite" on a re-install was reported as done but never loaded.
  systemctl reload-or-restart nginx >/dev/null 2>&1
  ensure_enabled nginx
  check_service nginx
  print_success "Nginx configuration complete."
}

if [[ -f "/etc/nginx/vpnauto.conf" ]]; then
  print_warn "Nginx is already configured."
  echo -e "1) Skip\n2) Overwrite"
  read -rp "Select [1-2]: " nginx_choice
  [[ "$nginx_choice" == "2" ]] && nginx_install_logic
else
  nginx_install_logic
fi

haproxy_install_logic() {
  print_info "Configuring HAProxy Enterprise Balancing (with SNI)..."
  apt_need haproxy

  mkdir -p /etc/haproxy
  ( umask 077; cat /usr/sbin/vpnauto/cert/cert.crt /usr/sbin/vpnauto/cert/cert.key >/usr/sbin/vpnauto/cert/cert.pem )
  chmod 600 /usr/sbin/vpnauto/cert/cert.pem
  cp -f /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak-hap 2>/dev/null

  # haproxy-cfg (scripts/system/haproxy-cfg.sh) writes the routing for SSH,
  # and for Xray once xray-setup has installed it. It validates the new file
  # with "haproxy -c" and keeps the old one if that fails, so a broken config
  # never takes 443 down.
  mkdir -p /run/haproxy
  if ! HA_MAXCONN="${HA_MAXCONN}" /usr/sbin/haproxy-cfg --no-reload; then
    print_error "HAProxy config failed validation; restoring the previous one."
    if [[ -f /etc/haproxy/haproxy.cfg.bak-hap ]]; then
      cp -f /etc/haproxy/haproxy.cfg.bak-hap /etc/haproxy/haproxy.cfg
    fi
  fi
  rm -f /etc/haproxy/haproxy.cfg.bak-hap
  systemctl enable haproxy --now >/dev/null 2>&1
  # Same as nginx: load the new config on a running HAProxy (a reload keeps
  # connected customers).
  systemctl reload-or-restart haproxy >/dev/null 2>&1
  ensure_enabled haproxy
  check_service haproxy

  # HAProxy is the only thing that can serve 443/447/8443/2083 and it must win
  # the race for port 80 against nginx. If its binds did not take, every TLS
  # port is dead while the unit still reports "active", so verify the ports
  # themselves and say what to check instead of claiming success.
  local missing_ports="" p
  for p in 80 443; do
    ss -tlnH 2>/dev/null | grep -qE "[:.]${p}([[:space:]]|$)" || missing_ports="${missing_ports} ${p}"
  done
  if [[ -n "$missing_ports" ]]; then
    print_error "HAProxy did not bind:${missing_ports}"
    print_info "Check what holds those ports: ss -tlnp | grep -E ':(80|443)'"
    print_info "Most common cause: another web server (nginx/apache) already on 80."
    journalctl -u haproxy -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
  else
    print_success "HAProxy Balancing complete (80/443/447/8443/2083)."
  fi
}

# Configured = our file, its certificate, and HAProxy set to start. After
# uninstall the package's stock haproxy.cfg is back and HAProxy disabled:
# "Skip" (Enter) then left 80/443/447/8443/2083 down after a reinstall.
if grep -qs '^# Written by haproxy-cfg' /etc/haproxy/haproxy.cfg \
   && [[ -s /usr/sbin/vpnauto/cert/cert.pem ]] && systemctl is-enabled --quiet haproxy 2>/dev/null; then
  print_warn "HAProxy is already configured."
  echo -e "1) Skip\n2) Overwrite"
  read -rp "Select [1-2]: " haproxy_choice
  [[ "$haproxy_choice" == "2" ]] && haproxy_install_logic
else
  haproxy_install_logic
fi

# Timers
cat >/etc/systemd/system/autoexpire.service <<'EOF'
[Unit]
Description=Auto-expire accounts (SSH)
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/expire-all
EOF

cat >/etc/systemd/system/autoexpire.timer <<'EOF'
[Unit]
Description=Run account auto-expire every minute

[Timer]
# OnActiveSec: a timer (re)started long after boot, whose service has not
# run since, would otherwise never fire again (OnBootSec has passed and
# OnUnitActiveSec has nothing to count from).
OnActiveSec=60
OnBootSec=60
OnUnitActiveSec=60
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat >/etc/systemd/system/limit-ip-ssh.service <<'EOF'
[Unit]
Description=SSH IP-limit enforcement
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/limit-ip-ssh
EOF

cat >/etc/systemd/system/limit-ip-ssh.timer <<'EOF'
[Unit]
Description=Run SSH IP-limit enforcement every 2 minutes

[Timer]
OnActiveSec=90
OnBootSec=90
OnUnitActiveSec=120
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat >/etc/systemd/system/backup.service <<'EOF'
[Unit]
Description=Account/database backup

[Service]
Type=oneshot
ExecStart=/usr/sbin/backup
EOF

# The first install's backup timer (every hour). Once SETUP BOT's bot.conf
# exists, bot-notify owns it (below): a re-run rewrote and enabled it here,
# which turned backups the operator had switched off back on and, with an
# old Persistent stamp, sent one at once.
BOOT_TIMERS=(autoexpire.timer limit-ip-ssh.timer fixlog.timer clean.timer)
if [[ ! -f /usr/sbin/vpnauto/bot.conf ]]; then
  BOOT_TIMERS+=(backup.timer)
  cat >/etc/systemd/system/backup.timer <<'EOF'
[Unit]
Description=Run backup hourly

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF
fi

# Connection tracking sized for a VPN server (sys-tune explains why).
/usr/sbin/sys-tune >/dev/null 2>&1 || print_warn "sys-tune failed; conntrack keeps the kernel defaults."

# Log size caps (hourly), the journal's caps and the quiet per-minute jobs:
# fixlog writes them (menu-update runs the same).
/usr/sbin/fixlog --install >/dev/null 2>&1 || { print_warn "fixlog --install failed; logs are not capped."; INST_FAIL=1; }

# A conntrack table that fills up drops every new connection while the host
# still answers a ping (that is what a "dead" VPS looked like on
# 2026-12-11), and a service that crashed stays down. health-guard watches
# both every 2 minutes.
/usr/sbin/health-guard install >/dev/null 2>&1 || { print_warn "health-guard install failed; a full conntrack table or a dead service will not be noticed."; INST_FAIL=1; }

cat >/etc/systemd/system/clean.service <<'EOF'
[Unit]
Description=Cache & log cleaner (vpnauto)

[Service]
Type=oneshot
ExecStart=/usr/sbin/clean --auto
EOF

cat >/etc/systemd/system/clean.timer <<'EOF'
[Unit]
Description=Run cache & log cleaner daily

[Timer]
OnCalendar=daily
OnBootSec=15min
Persistent=true
RandomizedDelaySec=10min

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now "${BOOT_TIMERS[@]}" >/dev/null 2>&1
for t in "${BOOT_TIMERS[@]}"; do
  ensure_enabled "$t" || true
done
# Setup BOT's timers (main menu 5): the report (off until switched on) and
# the backup interval (bot.conf; every hour to start with, as above).
/usr/sbin/bot-notify install >/dev/null 2>&1 || print_warn "Bot timers not written; run: bot-notify install"

# Extra utilities
# Ookla repo may not carry the newest release yet; fall back to the distro one.
if ! command -v speedtest >/dev/null 2>&1; then
  curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | bash >/dev/null 2>&1
  apt-get install -y speedtest >/dev/null 2>&1
fi
if ! command -v speedtest >/dev/null 2>&1; then
  apt-get install -y speedtest-cli >/dev/null 2>&1 || true
fi
if command -v speedtest >/dev/null 2>&1; then
  print_success "speedtest available."
else
  print_warn "speedtest not installed (repo unavailable for this release)."
fi

clear_screen

# SSH logins run a login shell, which reads ~/.profile and not ~/.bashrc.
# A bare "clear ; menu" here drops everything ~/.bashrc sets, such as PATH
# entries for tools in ~/.local/bin, so they are gone after the next login.
# Load ~/.bashrc first, then open the panel only in interactive shells.
install_login_profile() {
  cat >/root/.profile <<'PROFILE_EOF'
# ~/.profile: read by login shells (SSH). Written by vpnauto.

# Load ~/.bashrc so PATH and aliases set there also apply to SSH logins.
if [ -n "$BASH_VERSION" ] && [ -f "$HOME/.bashrc" ]; then
  . "$HOME/.bashrc"
fi

# Open the panel only in interactive shells.
case $- in
  *i*) clear ; menu ;;
esac
PROFILE_EOF
}
install_login_profile

# Dynamic Swap Management
swap_install_logic() {
  echo -e "-------------------------------------------------------"
  echo -e "            CONFIGURING DYNAMIC SWAP (RAM-aware)"
  echo -e "-------------------------------------------------------"

  FREE_DISK=$(df -k / | awk 'NR==2 {print $4}')
  if ((RAM_MB <= 1280)); then
    SWAP_SIZE_GB=2
  elif ((RAM_MB <= 2560)); then
    SWAP_SIZE_GB=2
  elif ((RAM_MB <= 5120)); then
    SWAP_SIZE_GB=4
  else
    SWAP_SIZE_GB=4
  fi

  NEED_KB=$(((SWAP_SIZE_GB * 1024 * 1024) + (5 * 1024 * 1024)))
  while ((SWAP_SIZE_GB > 0)) && ((FREE_DISK < NEED_KB)); do
    SWAP_SIZE_GB=$((SWAP_SIZE_GB - 1))
    NEED_KB=$(((SWAP_SIZE_GB * 1024 * 1024) + (5 * 1024 * 1024)))
  done

  if [ "$SWAP_SIZE_GB" -gt 0 ]; then
    echo -e "\e[32m[INFO]\e[0m RAM ${RAM_MB} MB -> creating ${SWAP_SIZE_GB}GB swapfile..."
    # Only our own /swapfile: other swap (a partition, zram) stays as it is.
    swapoff /swapfile >/dev/null 2>&1
    sed -i '\#^/swapfile[[:space:]]#d' /etc/fstab >/dev/null 2>&1
    rm -f /swapfile >/dev/null 2>&1

    if command -v fallocate >/dev/null 2>&1; then
      fallocate -l ${SWAP_SIZE_GB}G /swapfile
    else
      dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_SIZE_GB * 1024))
    fi

    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1
    swapon /swapfile >/dev/null 2>&1
    echo "/swapfile none swap defaults 0 0" >>/etc/fstab

    if ((RAM_MB <= 1280)); then SWAPPINESS=60; else SWAPPINESS=15; fi
    sysctl -w vm.swappiness=${SWAPPINESS} >/dev/null 2>&1
    # Own drop-in: 99-vpnauto.conf is rewritten on every run and lost this.
    echo "vm.swappiness=${SWAPPINESS}" >/etc/sysctl.d/99-vpnauto-swap.conf

    echo -e "\e[32m[OK]\e[0m ${SWAP_SIZE_GB}GB swap active (swappiness=${SWAPPINESS})."
  fi
  echo -e "-------------------------------------------------------"
}

if [[ -f "/swapfile" ]]; then
  echo -e "\e[32m[SKIP]\e[0m Swapfile is already configured."
else
  swap_install_logic
fi

# Setup OpenVPN TCP
WEB_DIR="/var/www/html/vpnauto/openvpn"
EASYRSA_DIR="/etc/openvpn/easy-rsa"
# OpenVPN logins go through PAM. The "login" service it used accepted root
# and every system account, with no rate limit (fail2ban watches sshd only).
# Its own service admits customer accounts only: uid 1000-59999 with a
# nologin shell, refused before any password is checked.
ovpn_pam_setup() {
  cat >/etc/pam.d/openvpn <<'EOF'
# vpnauto: OpenVPN accepts customer accounts only.
auth     optional   pam_faildelay.so delay=2000000
auth     requisite  pam_succeed_if.so quiet uid >= 1000
auth     requisite  pam_succeed_if.so quiet uid < 60000
auth     requisite  pam_succeed_if.so quiet shell in /usr/sbin/nologin:/sbin/nologin
@include common-auth
account  requisite  pam_succeed_if.so quiet uid >= 1000
@include common-account
EOF
  local f unit
  for f in /etc/openvpn/server/server-tcp-1194.conf /etc/openvpn/server/server-udp-25000.conf; do
    [[ -f "$f" ]] || continue
    grep -q 'openvpn-plugin-auth-pam\.so login$' "$f" || continue
    sed -i 's/\(openvpn-plugin-auth-pam\.so\) login$/\1 openvpn/' "$f"
    unit="openvpn-server@$(basename "$f" .conf)"
    systemctl is-active --quiet "$unit" && systemctl restart "$unit" >/dev/null 2>&1
    print_success "OpenVPN ($(basename "$f" .conf)): customer accounts only."
  done
}

# Domain changed on an existing install: point the client profiles at it.
# Re-running ovpn_install_logic would rebuild the PKI (new CA and ta.key)
# and break every profile customers already imported.
ovpn_profiles_match() {
  awk -v d="$domain" '$1 == "remote" && $2 == d { f = 1 } END { exit !f }' "$WEB_DIR/tcp.ovpn" 2>/dev/null
}
ovpn_update_remote() {
  local f
  for f in "$WEB_DIR/tcp.ovpn" "$WEB_DIR/udp.ovpn"; do
    [[ -f "$f" ]] && sed -i -E "s/^remote [^ ]+ ([0-9]+)$/remote ${domain} \1/" "$f"
  done
  print_success "OpenVPN profiles now point at ${domain}."
}

ovpn_install_logic() {
  print_info "Installing OpenVPN TCP..."
  apt_need openvpn easy-rsa iptables
  mkdir -p "$WEB_DIR" "$EASYRSA_DIR" /etc/openvpn/server
  cp -R /usr/share/easy-rsa/. "$EASYRSA_DIR"/
  cd "$EASYRSA_DIR" || exit 1

  export EASYRSA_BATCH=1
  export EASYRSA_REQ_CN="vpnautoCA"
  export EASYRSA_REQ_COUNTRY="ID"
  export EASYRSA_REQ_PROVINCE="Jakarta"
  export EASYRSA_REQ_CITY="Jakarta"
  export EASYRSA_REQ_ORG="vpnauto"
  export EASYRSA_REQ_EMAIL="admin@${domain}"
  export EASYRSA_REQ_OU="VPN"
  export EASYRSA_ALGO="rsa"
  export EASYRSA_KEY_SIZE=2048

  ./easyrsa init-pki >/dev/null 2>&1
  ./easyrsa --batch build-ca nopass >/dev/null 2>&1
  ./easyrsa --batch gen-req server nopass >/dev/null 2>&1
  ./easyrsa --batch sign-req server server >/dev/null 2>&1
  ./easyrsa gen-dh >/dev/null 2>&1
  # OpenVPN 2.5+ syntax first, then 2.4's (Ubuntu 20.04).
  openvpn --genkey secret ta.key >/dev/null 2>&1 || openvpn --genkey --secret ta.key >/dev/null 2>&1

  cp pki/ca.crt pki/issued/server.crt pki/private/server.key pki/dh.pem ta.key /etc/openvpn/server/

  # The PAM plugin's path has the architecture in it (x86_64, aarch64, ...):
  # take it from the package instead of assuming x86_64.
  PLUGIN_PAM=$(dpkg -L openvpn 2>/dev/null | grep -m1 '/openvpn-plugin-auth-pam\.so$')
  [[ -n "$PLUGIN_PAM" ]] || PLUGIN_PAM=$(find /usr/lib -name openvpn-plugin-auth-pam.so 2>/dev/null | head -1)
  [[ -n "$PLUGIN_PAM" ]] || PLUGIN_PAM="/usr/lib/x86_64-linux-gnu/openvpn/plugins/openvpn-plugin-auth-pam.so"
  # "data-ciphers" is 2.5+; OpenVPN 2.4 (Ubuntu 20.04) stops on it.
  OVPN_CIPHERS="data-ciphers"
  [[ "$(openvpn --version 2>/dev/null | head -1 | awk '{print $2}')" == 2.4.* ]] && OVPN_CIPHERS="ncp-ciphers"

  cat >/etc/openvpn/server/server-tcp-1194.conf <<EOF
port 1194
proto tcp
dev tun
ca ca.crt
cert server.crt
key server.key
dh dh.pem
tls-auth ta.key 0
topology subnet
server 10.9.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 8.8.8.8"
push "dhcp-option DNS 1.1.1.1"
socket-flags TCP_NODELAY
push "socket-flags TCP_NODELAY"
keepalive 10 120
cipher AES-128-GCM
${OVPN_CIPHERS} AES-128-GCM:AES-256-GCM
auth SHA256
plugin $PLUGIN_PAM openvpn
verify-client-cert none
username-as-common-name
persist-key
persist-tun
status openvpn-status-tcp.log
management /run/openvpn-server/server-tcp-1194.sock unix
management-client-user root
verb 3
EOF

  CA_DATA=$(cat /etc/openvpn/server/ca.crt)
  TA_DATA=$(cat /etc/openvpn/server/ta.key)

  cat >$WEB_DIR/tcp.ovpn <<EOF
client
dev tun
proto tcp
remote $domain 1194
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
key-direction 1
setenv CLIENT_CERT 0
setenv FRIENDLY_NAME "OpenVPN TCP"
socket-flags TCP_NODELAY
cipher AES-128-GCM
auth SHA256
auth-user-pass
verb 3
<ca>
$CA_DATA
</ca>
<tls-auth>
$TA_DATA
</tls-auth>
EOF

  echo 1 >/proc/sys/net/ipv4/ip_forward
  sed -i 's/#net.ipv4.ip_forward=1/net.ipv4.ip_forward=1/g' /etc/sysctl.d/99-vpnauto.conf 2>/dev/null
  sysctl --system >/dev/null 2>&1

  # --- OpenVPN UDP on 25000 (same keys, separate instance) ---
  # TCP_NODELAY and the "push socket-flags" line only make sense for proto tcp;
  # sending them to a UDP server is invalid, so they are stripped here.
  sed -e 's/^proto tcp$/proto udp/' \
      -e 's/^port 1194$/port 25000/' \
      -e 's/openvpn-status-tcp.log/openvpn-status-udp.log/' \
      -e 's#/server-tcp-1194\.sock #/server-udp-25000.sock #' \
      -e '/^socket-flags /d' \
      -e '/^push "socket-flags /d' \
      -e 's/^server 10\.9\.0\.0 /server 10.9.1.0 /' \
      /etc/openvpn/server/server-tcp-1194.conf \
      >/etc/openvpn/server/server-udp-25000.conf

  cat >$WEB_DIR/udp.ovpn <<EOF
client
dev tun
proto udp
remote $domain 25000
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
key-direction 1
setenv CLIENT_CERT 0
setenv FRIENDLY_NAME "OpenVPN UDP"
cipher AES-128-GCM
auth SHA256
auth-user-pass
verb 3
<ca>
$CA_DATA
</ca>
<tls-auth>
$TA_DATA
</tls-auth>
EOF

  systemctl enable openvpn-server@server-tcp-1194 >/dev/null 2>&1
  systemctl restart openvpn-server@server-tcp-1194 >/dev/null 2>&1
  ensure_enabled openvpn-server@server-tcp-1194 || true
  check_service "openvpn-server@server-tcp-1194" || print_warn "OpenVPN TCP not active."

  systemctl enable openvpn-server@server-udp-25000 >/dev/null 2>&1
  systemctl restart openvpn-server@server-udp-25000 >/dev/null 2>&1
  ensure_enabled openvpn-server@server-udp-25000 || true
  check_service "openvpn-server@server-udp-25000" || print_warn "OpenVPN UDP not active."
}

if [[ -f "/etc/openvpn/server/server-tcp-1194.conf" && -f /etc/openvpn/server/ca.crt ]]; then
  if ovpn_profiles_match; then
    echo -e "\e[32m[SKIP]\e[0m OpenVPN is already installed."
  else
    ovpn_update_remote
  fi
else
  ovpn_install_logic
fi
ovpn_pam_setup
# Customers' internet through NAT, kept off this server and private networks
# (ovpn-net explains); also moves an old UDP server off the TCP server's subnet.
/usr/sbin/ovpn-net install || { print_warn "ovpn-net failed: OpenVPN customers have no internet."; INST_FAIL=1; }

# --- OHP (HTTP puncher): SSH on 9080, OpenVPN on 9088 ---
print_info "Setting up OHP (SSH 9080, OpenVPN 9088)..."
if systemctl is-active --quiet vpnauto-ohp 2>/dev/null; then ohp_cmd=refresh; else ohp_cmd=install; fi
if /usr/sbin/ohp-setup "$ohp_cmd"; then
  print_success "OHP ready: any HTTP payload, then SSH (9080) or OpenVPN (9088)."
else
  print_warn "OHP not started; retry later with: ohp-setup install"
fi
# The other OpenVPN profiles (TCP 80, SSL 443, OHP) and config.zip.
/usr/sbin/ovpn-profiles || print_warn "OpenVPN profiles (80/443/OHP) not written; run: ovpn-profiles"

# --- SlowDNS (DNSTT, udp/53 + 5300) and UDP Custom (udp-custom) ---
# The README lists both as part of the stack, so they are installed here
# instead of being left for someone to trigger by hand (SlowDNS: FEATURES ->
# 19). Both are optional: a failure is reported and the install carries on.
arch_go() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "" ;;
  esac
}

# fetch_binary URL DEST: only a file with the known checksum of its asset
# (the URL's last part) is installed.
fetch_binary() {
  local url="$1" dest="$2"
  local tmp; tmp=$(mktemp)
  if ! curl -fsSL "$url" -o "$tmp" 2>/dev/null && ! wget -qO "$tmp" "$url" 2>/dev/null; then
    rm -f "$tmp"; return 1
  fi
  if ! asset_ok "$tmp" "${url##*/}"; then
    print_error "${url##*/}: the download does not match its known checksum; not installed."
    rm -f "$tmp"; return 1
  fi
  install -m 0755 "$tmp" "$dest"
  rm -f "$tmp"
  return 0
}

slowdns_auto_install() {
  local arch; arch="$(arch_go)"
  [[ -z "$arch" ]] && { print_warn "SlowDNS skipped: unsupported architecture $(uname -m)."; return 0; }

  mkdir -p /usr/sbin/vpnauto/slowdns; chmod 755 /usr/sbin/vpnauto/slowdns
  # Already set up (a re-run): the upgrade path, which checks that a new
  # server stays up, rolls back if not, and does not retry an upgrade that
  # failed before. Installing the binary and unit directly here put a
  # rolled-back server back and left SlowDNS down.
  if [[ -f /etc/systemd/system/slowdns.service && -f /usr/sbin/vpnauto/slowdns/slowdns.conf \
        && -f /usr/sbin/vpnauto/slowdns/server.key ]]; then
    SLOWDNS_SRC="$SCRIPT_DIR" /usr/sbin/slowdns-setup upgrade >/dev/null 2>&1 \
      || print_warn "SlowDNS: the new server did not stay up; the previous one is kept."
    systemctl enable slowdns >/dev/null 2>&1
    systemctl is-active --quiet slowdns || systemctl restart slowdns >/dev/null 2>&1
    sleep 1
    if systemctl is-active --quiet slowdns; then
      print_success "SlowDNS running on udp/53, with udp/5300 redirected to it."
    else
      print_warn "SlowDNS did not start; check: journalctl -u slowdns -n 20"
    fi
    return 0
  fi
  # slowdns-setup: ePro Dev Team's SlowDNS server on amd64 (HTTP Custom 8.x
  # needs it), upstream dnstt on arm64, from this checkout when it has it
  # (bin/epro, bin/dnstt), checksums pinned; keys made with openssl.
  local bin_before; bin_before=$(sha256sum /usr/sbin/dnstt-server 2>/dev/null)
  if ! SLOWDNS_SRC="$SCRIPT_DIR" /usr/sbin/slowdns-setup binary; then
    print_warn "SlowDNS: server not installed; install it later from FEATURES -> 19."
    return 0
  fi
  # Keys are needed before the unit can ever start.
  if [[ ! -f /usr/sbin/vpnauto/slowdns/server.key ]]; then
    if /usr/sbin/slowdns-setup keys >/dev/null; then
      print_success "SlowDNS: key pair generated (public key is shown with each account)."
    else
      print_warn "SlowDNS: key generation failed."
      return 0
    fi
  fi

  # The nameserver given at Step 2: slowdns.conf as Start SlowDNS writes it
  # (SSH, VMess, VLESS and Trojan through HAProxy's dns_mux), and the unit.
  local sd_conf=/usr/sbin/vpnauto/slowdns/slowdns.conf sd_fwd=127.0.0.1:109
  if [[ -n "${SD_NS:-}" ]] && ! grep -qs '^NSDOMAIN=.' "$sd_conf"; then
    grep -qs '^frontend dns_mux' /etc/haproxy/haproxy.cfg && sd_fwd=127.0.0.1:10022
    { echo "# SlowDNS (DNSTT) configuration"
      echo "# NSDOMAIN is the zone that must delegate its NS record to this server."
      echo "NSDOMAIN=${SD_NS}"
      echo "FORWARD=${sd_fwd}"
      echo "PORT=53"
      echo "PORT2=5300"
    } >"$sd_conf"
    chmod 644 "$sd_conf"
    /usr/sbin/slowdns-setup unit >/dev/null || { print_warn "SlowDNS unit not written; finish it from menu -> 6 FEATURES -> 19 -> 2."; return 0; }
  fi

  # The zone (NSDOMAIN) is something only the operator owns; it cannot be
  # guessed. Without it the service cannot work, so it is not started and the
  # menu asks for it instead of running with a made-up zone.
  local zone=""
  [[ -f /usr/sbin/vpnauto/slowdns/slowdns.conf ]] && zone=$(grep -E '^NSDOMAIN=' /usr/sbin/vpnauto/slowdns/slowdns.conf | cut -d= -f2-)
  if [[ -z "$zone" ]]; then
    print_warn "SlowDNS not started: no NS zone set yet."
    print_info "Set it once with: menu -> 6 FEATURES -> 19 (SlowDNS) -> 2 (Start SlowDNS)."
    return 0
  fi

  # The unit is written by the SlowDNS menu script; without it there is
  # nothing to start, so say what to run instead of failing silently.
  if [[ ! -f /etc/systemd/system/slowdns.service ]]; then
    print_warn "SlowDNS not started: finish it from menu -> 6 FEATURES -> 19 -> 2 (Start SlowDNS)."
    return 0
  fi

  # The current unit (sandboxed; older ones ran the server as root, and
  # some passed "-udp :53 -udp :5300", of which only the last is kept).
  local unit_fixed=0 before
  before=$(sha256sum /etc/systemd/system/slowdns.service 2>/dev/null)
  /usr/sbin/slowdns-setup unit
  [[ "$(sha256sum /etc/systemd/system/slowdns.service 2>/dev/null)" != "$before" ]] && unit_fixed=1
  # A new server build takes effect at the restart too.
  [[ "$(sha256sum /usr/sbin/dnstt-server 2>/dev/null)" != "$bin_before" ]] && unit_fixed=1
  # SSH mode (Dropbear) moves to HAProxy's dns_mux (set up above), so VMess,
  # VLESS and Trojan ride on SlowDNS too; it takes effect at the restart.
  before=$(sha256sum /usr/sbin/vpnauto/slowdns/slowdns.conf 2>/dev/null)
  /usr/sbin/slowdns-setup forward --no-restart
  [[ "$(sha256sum /usr/sbin/vpnauto/slowdns/slowdns.conf 2>/dev/null)" != "$before" ]] && unit_fixed=1

  # A re-run restarted it every time, cutting every SlowDNS customer: only
  # when it is down or its unit just changed.
  systemctl enable slowdns >/dev/null 2>&1
  if (( unit_fixed )) || ! systemctl is-active --quiet slowdns; then
    systemctl restart slowdns >/dev/null 2>&1
  fi
  sleep 1
  if systemctl is-active --quiet slowdns; then
    print_success "SlowDNS running on udp/53, with udp/5300 redirected to it (zone: ${zone})."
  else
    print_warn "SlowDNS did not start; check: journalctl -u slowdns -n 20"
    if ss -ulnH 2>/dev/null | grep -qE '[:.]53([[:space:]]|$)'; then
      print_warn "udp/53 is held by: $(ss -ulnpH 2>/dev/null | grep -E '[:.]53([[:space:]]|$)' | head -1)"
    fi
  fi
}

# UDP Custom on 1-65535 as on Potato: udp-custom by ePro Dev.
# Team, which logs customers in with their SSH account (udp-custom-setup
# downloads it, checks its sha256 and writes its unit; amd64 only).
udpcustom_auto_install() {
  # Running already (a re-run): restarted only when its unit or exclude list changed.
  if systemctl is-active --quiet udp-custom 2>/dev/null; then
    /usr/sbin/udp-custom-setup refresh || { print_warn "UDP Custom not refreshed; retry: udp-custom-setup refresh"; INST_FAIL=1; }
    return 0
  fi
  /usr/sbin/udp-custom-setup install || { print_warn "UDP Custom not installed; retry: udp-custom-setup install"; INST_FAIL=1; }
}

print_info "Installing SlowDNS (DNSTT) and UDP Custom (udp-custom)..."
slowdns_auto_install
udpcustom_auto_install

# --- Xray: VMess, VLESS, Trojan (WS, HTTPUpgrade, gRPC), one process each ---
# xray-setup (scripts/xray/xray-setup.sh) downloads the pinned release and
# checks its sha256, runs Xray unprivileged on 127.0.0.1 and rewrites the
# HAProxy routes (haproxy-cfg), dns_mux included: SlowDNS carries Xray too.
# Optional like SlowDNS: a failure is reported and the install carries on.
print_info "Installing Xray (VMess, VLESS, Trojan)..."
if /usr/sbin/xray-setup install; then
  print_success "Xray ready: accounts in menu 2-4."
else
  print_warn "Xray not installed; retry: xray-setup install"; INST_FAIL=1
fi

# --- ZiVPN (menu 10) ---
# As on Potato: from its own setup (pinned download, sha256 checked),
# optional like Xray: a failure is reported and the install carries on.
# NoobzVPN, Hysteria2, L2TP and WireGuard (2026-12-08, taken out
# 2026-12-09) are removed from a server being installed again.
[[ -x /usr/sbin/old-proto-cleanup ]] && /usr/sbin/old-proto-cleanup
print_info "Installing ZiVPN..."
if /usr/sbin/zivpn-setup install; then
  print_success "ZiVPN ready."
else
  print_warn "ZiVPN not installed; retry: zivpn-setup install"
fi

# --- Squid Proxy (3128) ---
# Customers use 3128 to reach the SSH services on THIS server (payloads).
# squid-rules (scripts/system/squid-rules.sh) writes the rules: this server's
# own addresses and customer ports only. The old "acl vpnauto_all src all" made
# it an open proxy that anyone could relay web traffic through.
squid_install_logic() {
  print_info "Installing Squid proxy (3128)..."
  apt_need squid
  [[ -f /etc/squid/squid.conf ]] && cp -f /etc/squid/squid.conf /etc/squid/squid.conf.bak-vpnauto 2>/dev/null

  # Listen on 3128, keeping the rest of the default file intact. No mode
  # given: a login mode set with "squid-rules login" survives a re-install
  # (a fresh Squid has none, so it starts open).
  if /usr/sbin/squid-rules; then
    systemctl enable squid >/dev/null 2>&1
    systemctl restart squid >/dev/null 2>&1
    ensure_enabled squid
    check_service squid || print_warn "Squid not active."
    print_success "Squid proxy running on 3128."
  else
    print_error "Squid config failed validation; restoring the previous one."
    [[ -f /etc/squid/squid.conf.bak-vpnauto ]] && cp -f /etc/squid/squid.conf.bak-vpnauto /etc/squid/squid.conf
  fi
  rm -f /etc/squid/squid.conf.bak-vpnauto
}

if systemctl is-active squid &>/dev/null; then
  # Rewrite the rules (closes an open proxy left by an older install and adds
  # the port limit); login mode is kept. Connected clients stay connected.
  /usr/sbin/squid-rules || { print_warn "Squid: rules left as they were."; INST_FAIL=1; }
else
  squid_install_logic
fi

# The website API (/vps/, token auth), always on as on Potato. A
# re-install keeps the token; "api-setup token-show" prints the key.
if /usr/sbin/api-setup install >/dev/null 2>&1; then
  print_success "Website API ready: https://$(cat /usr/sbin/vpnauto/domain 2>/dev/null)/vps/docs/index.html (key: api-setup token-show)"
else
  print_warn "Website API not installed; retry: api-setup install"; INST_FAIL=1
fi

# --- net-guard: keep the API (8081) and UDPGW (7100-7600) local ---
# The ssh-ws engine binds both on every interface. The API needs no key and
# can create/delete accounts and disconnect customers.
command -v nft >/dev/null 2>&1 || apt_install nftables
if /usr/sbin/net-guard install >/dev/null 2>&1; then
  print_success "net-guard: 8081 (API) and 7100-7600 (UDPGW) reachable from this server only."
else
  print_warn "net-guard could not load its rules: journalctl -u net-guard -n 20"; INST_FAIL=1
fi

# --- anti-abuse: scans, floods and spam leaving the box ---
# BitTorrent is allowed by default: this plan's bandwidth is unlimited and
# peer-to-peer traffic is wanted. Change it in the menu (Features ->
# Anti-Abuse) or with "anti-abuse torrent block".
if /usr/sbin/anti-abuse install >/dev/null 2>&1; then
  print_success "anti-abuse: port scans, floods and spam blocked (torrent allowed)."
else
  print_warn "anti-abuse could not load its rules: journalctl -u vpnauto-anti-abuse -n 20"; INST_FAIL=1
fi

# OpenSSH: customers get tunnels only, no root password login from this
# server itself (ssh-guard explains it; it runs again at every boot).
/usr/sbin/ssh-guard >/dev/null 2>&1 || true

# A certificate that had to be issued --standalone renews through the
# webroot from now on, if a dry run proves it works: renewals then never
# stop HAProxy (and every customer with it).
[[ -x /usr/sbin/cert-deploy ]] && /usr/sbin/cert-deploy --to-webroot >/dev/null 2>&1

# The installed commit: without it the menu showed the old one and Auto
# Update deployed the same files again. .post-update too: this installer
# did everything a post-update does. Not when one of its steps failed
# (INST_FAIL: net-guard, API, Xray, Squid rules, UDP Custom, ovpn-net,
# fixlog): then the minute job runs the post-update, which retries the
# failed step every 30 minutes up to 5 times, as after an update.
# From a checkout with uncommitted changes (no INSTALLED_SHA) only a failed
# step leaves the old .post-update back (inst_exit), so it is retried.
(( ${INST_FAIL:-0} )) && [[ ! "$INSTALLED_SHA" =~ ^[0-9a-f]{40}$ ]] || PU_DONE=1
if [[ "$INSTALLED_SHA" =~ ^[0-9a-f]{40}$ ]]; then
  (( ${INST_FAIL:-0} )) || echo "$INSTALLED_SHA" >/usr/sbin/vpnauto/.post-update
  echo "$INSTALLED_SHA" >/usr/sbin/vpnauto/.commit
  chmod 644 /usr/sbin/vpnauto/.commit
  [[ -f /usr/sbin/vpnauto/.post-update ]] && chmod 644 /usr/sbin/vpnauto/.post-update
  (( ${INST_FAIL:-0} )) && print_warn "A step failed: it is retried automatically within a minute (post-update)."
fi

clear_screen
echo ""
echo -e "\e[0;42;30m              INSTALLATION COMPLETE                        \e[0m"
echo ""
echo -e " Run 'menu' to open the SSH management panel."
echo -e " Tip: configure Telegram (menu -> 5 SETUP BOT) for notifications."
echo ""

cd /root || exit 1

# Remove a copy of the installer that was dropped in /root, but never the one
# inside a git checkout: deleting it leaves "git status" dirty with a missing
# file, so the next "git pull" of the update/reinstall flow stops working.
cleanup_installer() {
  local self="$INSTALLER_SELF"
  local dir; dir="$(dirname "$self" 2>/dev/null)"
  local in_git=0
  if [[ -n "$dir" ]] && git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    in_git=1
    print_info "Installer kept in its git checkout ($self)."
  fi
  if [[ -f /root/install.sh && "$(readlink -f /root/install.sh)" != "$self" ]]; then
    rm -f /root/install.sh
  fi
  # Only this project's uninstaller (its header line), never another
  # program's script of that name.
  if [[ -f /root/uninstall.sh ]] && grep -qF 'Description: System Uninstaller for vpnauto' /root/uninstall.sh; then
    rm -f /root/uninstall.sh
  fi
  if [[ "$in_git" -eq 0 && -n "$self" && -f "$self" ]]; then
    rm -f "$self" 2>/dev/null
  fi
}
cleanup_installer
exit 0
