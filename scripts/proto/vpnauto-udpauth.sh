#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Login check of ZiVPN ("auth: command")
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Run by the server itself (as its own unprivileged user) for each new
# client, with the arguments ADDR AUTH TX; VPNAUTO_PROTO (zivpn) is set in the server's unit. Exit 0 and the username on stdout: accepted
# (the server then knows the client by that name); anything else: refused.
#
# The accounts are in UA_DIR/PROTO.users, written by the panel at each sync
# (one active account per line: AUTH<TAB>USERNAME; ZiVPN's AUTH is the
# password). Each accepted login is added
# to UA_DIR/PROTO.seen (USERNAME<TAB>EPOCH<TAB>IP): the panel reads it for
# the online list and Limit IP, and empties it.
#
# Not sourced by the panel: no library is loaded here, so it stays small
# and cannot reach the database.
# ========================================================
UA_DIR="/var/lib/vpnauto-udpauth"
proto="${VPNAUTO_PROTO:-}"
[[ "$proto" == zivpn ]] || exit 1
addr="${1:-}" auth="${2:-}"
[[ -n "$auth" && ${#auth} -le 200 ]] || exit 1
while IFS=$'\t' read -r a u; do
  if [[ "$a" == "$auth" && "$u" =~ ^[A-Za-z0-9_]{3,32}$ ]]; then
    ip="${addr%:*}"; ip="${ip#[}"; ip="${ip%]}"
    [[ "$ip" =~ ^[0-9A-Fa-f.:]{2,45}$ ]] || ip="-"
    printf '%s\t%s\t%s\n' "$u" "$(printf '%(%s)T' -1)" "$ip" >>"${UA_DIR}/${proto}.seen" 2>/dev/null
    printf '%s' "$u"
    exit 0
  fi
done <"${UA_DIR}/${proto}.users"
exit 1
