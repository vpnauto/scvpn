#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: The OpenVPN profiles customers download, besides tcp.ovpn
#              and udp.ovpn: TCP 80, SSL 443, OHP 9088, and a zip of all
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: ovpn-profiles      (installer, menu-update, domain change, restore)
#
# Potato gives one zip with a profile per way in. Here they are
# derived from tcp.ovpn (the installer writes it with the CA and tls-auth
# key), so they always carry the server's current keys and domain:
#   tcp-80.ovpn    OpenVPN TCP on port 80 (HAProxy hands it to 1194)
#   ssl-443.ovpn   the same on 443 (plain, or inside TLS from apps that wrap)
#   ohp.ovpn       through OHP (http-proxy <domain> 9088); "your_bug" is the
#                  host the app's CONNECT names, any host works
#   config.zip     all of them, with tcp.ovpn and udp.ovpn
# Safe to run again; writes nothing when tcp.ovpn is missing.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; warn() { echo "[WARN] $1"; }; }
[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

DIR="${OVPN_WEB_DIR:-/var/www/html/vpnauto/openvpn}"
BASE="${DIR}/tcp.ovpn"
[[ -s "$BASE" ]] || exit 0
domain=$(awk '$1 == "remote" { print $2; exit }' "$BASE")
[[ "$domain" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || { err "tcp.ovpn has no usable remote line."; exit 1; }

# put NAME CONTENT: written by a rename, so a download never gets half a file.
put() {
  local tmp; tmp=$(mktemp "${DIR}/.${1}.XXXXXX") || return 1
  printf '%s\n' "$2" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "${DIR}/$1"
}

# A profile from tcp.ovpn: its remote line, name and extra lines replaced.
# derive REMOTE NAME [EXTRA_LINES]
derive() {
  awk -v remote="$1" -v name="$2" -v extra="${3:-}" '
    $1 == "remote" { print "remote " remote; if (extra != "") print extra; next }
    /^setenv FRIENDLY_NAME / { print "setenv FRIENDLY_NAME \"" name "\""; next }
    { print }' "$BASE"
}

put tcp-80.ovpn "$(derive "${domain} 80" "OpenVPN TCP 80")" || { err "Could not write tcp-80.ovpn."; exit 1; }
put ssl-443.ovpn "$(derive "${domain} 443" "OpenVPN SSL 443")" || { err "Could not write ssl-443.ovpn."; exit 1; }
files=(tcp.ovpn udp.ovpn tcp-80.ovpn ssl-443.ovpn)
if [[ -f /etc/systemd/system/vpnauto-ohp.service ]]; then
  put ohp.ovpn "$(derive '"your_bug" 1194' "OHP + OpenVPN" "http-proxy ${domain} 9088")" \
    || { err "Could not write ohp.ovpn."; exit 1; }
  files+=(ohp.ovpn)
else
  rm -f "${DIR}/ohp.ovpn"
fi

# The zip (Python's zipfile: the zip tool is not always installed).
tmp=$(mktemp "${DIR}/.config.zip.XXXXXX") || exit 1
if ( cd "$DIR" && python3 -I -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    for f in sys.argv[2:]:
        try:
            z.write(f)
        except FileNotFoundError:
            pass
' "$tmp" "${files[@]}" ); then
  chmod 0644 "$tmp" && mv -f "$tmp" "${DIR}/config.zip"
else
  rm -f "$tmp"; warn "config.zip not written (python3?)."
fi
exit 0
