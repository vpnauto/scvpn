#!/usr/bin/env bash
# shellcheck disable=SC2034  # constants used by zivpn-setup
# ========================================================
# Project: vpnauto
# Description: ZiVPN backend of proto.sh
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# ZiVPN (zahidbd2/udp-zivpn, a closed-source Hysteria fork; pinned release,
# sha256 checked) listens on UDP ZV port (5667); the app connects to any
# port of ZV range (6000-19999), which nftables table ZV_TABLE redirects
# there before UDP Custom's NAT rules see it. It runs as the unprivileged
# user zivpn and may not connect to this server or private networks
# (IPAddressDeny in its unit).
#
# The app sends only a password, so two accounts never share one. Logins:
#   AUTH=passwords the passwords in config.json (the default: the format
#                  ZiVPN's own installer writes): every change of the list
#                  restarts ZiVPN (its users reconnect; nobody else).
#   AUTH=command   vpnauto-udpauth looks the password up in the list zv_sync
#                  writes, without restarts. Not the default: on 2026-12-08
#                  it could not be verified (the binary's client mode is
#                  locked), so set it only after a test with the app shows
#                  a wrong password refused.
# Include ZIVPN to SSH (INCLUDE_SSH=on, Potato's /etc/.allowzivpn): the
# usernames of the active SSH accounts log in to ZiVPN as passwords, as on
# Potato (the selling website sells a ZiVPN account as an SSH account and
# tells the buyer: password = the account's username). Off by default. In the
# passwords mode only; xp-proto syncs every minute, so an SSH account
# change reaches ZiVPN within a minute (and restarts it when the list
# changed). ZiVPN knows passwords only: quota and Limit IP of the SSH
# account do not apply there.
#
# Online: the addresses with a ZiVPN flow in conntrack, named by the last
# login from that address (AUTH=command only: in passwords mode ZiVPN tells
# nobody who logged in, so there is no online list and no Limit IP). ZiVPN gives no traffic counts: quota is not
# enforced for ZiVPN.
# ========================================================
[[ -n "${__AS_ZV_LOADED:-}" ]] && return 0
__AS_ZV_LOADED=1

. "$(dirname "${BASH_SOURCE[0]}")/account.sh"

ZV_VERSION="1.4.9"
ZV_URL="https://github.com/zahidbd2/udp-zivpn/releases/download/udp-zivpn_${ZV_VERSION}"
ZV_SHA256_AMD64="df6658c195882ff2f6cefb44050e8cb2c238ceb2b6e3fbefb931698f4f0519cb"
ZV_SHA256_ARM64="1bc3f0a46db2b4a4771dd08e68e2134c55d7c48874334ed7bba512d983bfa83a"
ZV_BIN="/usr/sbin/zivpn"
ZV_DIR="/etc/zivpn"
ZV_CONF="${ZV_DIR}/config.json"
ZV_SERVICE="zivpn"
ZV_UNIT="/etc/systemd/system/${ZV_SERVICE}.service"
ZV_USER="zivpn"
ZV_TABLE="vpnauto_zivpn"
ZV_SETTINGS="${AS_ETC}/zivpn.conf"     # PORT=5667 RANGE=6000-19999 AUTH=passwords INCLUDE_SSH=off
ZV_DEFAULT_PORT=5667
ZV_DEFAULT_RANGE="6000-19999"

zv_installed() { [[ -x "$ZV_BIN" && -f "$ZV_UNIT" && -f "$ZV_CONF" ]]; }
zv_running() { systemctl is-active --quiet "$ZV_SERVICE"; }
# ZiVPN logs in with the password alone, so a new one has at least 8
# characters (3 was easy to guess). Existing shorter passwords keep working:
# only new or changed passwords are checked.
zv_valid_secret() { valid_password "$1" && (( ${#1} >= 8 )); }
zv_new_secret() { tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 8; }
zv_secret_rule() { echo "8-64 of A-Z a-z 0-9 . _ -, not used by another ZiVPN account"; }
zv_on_insert() { return 0; }
zv_on_purge() { return 0; }

zv_setting() { grep -E "^$1=" "$ZV_SETTINGS" 2>/dev/null | tail -1 | cut -d= -f2-; }
zv_port() { local p; p=$(zv_setting PORT); [[ "$p" =~ ^[0-9]{1,5}$ ]] || p=$ZV_DEFAULT_PORT; echo "$p"; }
zv_range() { local r; r=$(zv_setting RANGE); [[ "$r" =~ ^[0-9]{1,5}-[0-9]{1,5}$ || "$r" == none ]] || r=$ZV_DEFAULT_RANGE; echo "$r"; }
zv_auth() { [[ "$(zv_setting AUTH)" == command ]] && echo command || echo passwords; }
zv_include_ssh() { [[ "$(zv_setting INCLUDE_SSH)" == on ]]; }

# zv_set KEY VALUE: one line of ZV_SETTINGS replaced (the others kept).
zv_set() {
  local tmp
  tmp=$(mktemp "${ZV_SETTINGS}.XXXXXX") || return 1
  { grep -v "^$1=" "$ZV_SETTINGS" 2>/dev/null; echo "$1=$2"; } >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$ZV_SETTINGS"
}

# config.json for AUTH (the passwords mode lists the active accounts'
# passwords; one that cannot be guessed when there are none).
zv_config_text() {
  local auth
  if [[ "$(zv_auth)" == command ]]; then
    auth='{"mode": "command", "command": "/usr/sbin/vpnauto-udpauth"}'
  else
    local ssh="0"
    zv_include_ssh && ssh="1"
    # ZiVPN's own passwords first, then (Include ZIVPN to SSH) the SSH
    # usernames; a password listed once.
    # A failed read is not "no accounts" (a placeholder list would lock
    # every customer out and restart ZiVPN): the read is checked on its own.
    local rows
    rows=$(db_query "SELECT CASE protocol WHEN 'ssh' THEN username ELSE secret END FROM accounts
                     WHERE status='active' AND (protocol='zivpn' OR (protocol='ssh' AND ${ssh}=1))
                     ORDER BY protocol='ssh', id;") || return 1
    auth=$(printf '%s\n' "$rows" \
             | jq -Rnc '[inputs | select(length > 0)] | reduce .[] as $p ([]; if index([$p]) then . else . + [$p] end)
                        | if length == 0 then ["~" + ($ENV.ZV_NONE // "none")] else . end
                        | if length == 1 then . + . else . end | {mode: "passwords", config: .}') || return 1
  fi
  # The passwords by stdin, not on jq's command line (ps would show them).
  jq --arg l ":$(zv_port)" --arg c "${ZV_DIR}/cert.pem" --arg k "${ZV_DIR}/key.pem" \
    '{listen: $l, cert: $c, key: $k, obfs: "zivpn", auth: .}' <<<"$auth"
}

zv_sync() {
  local rc
  if [[ "$(zv_auth)" == passwords ]]; then
    local t
    t=$(ZV_NONE=$(tr -dc 'a-z0-9' </dev/urandom | head -c 24) zv_config_text) || return 1
    # The placeholder password differs each time: compare without it.
    if ! cmp -s <(jq -S 'del(.auth.config | select(length == 2 and (.[0] | startswith("~"))))' <<<"$t") \
                <(jq -S 'del(.auth.config | select(length == 2 and (.[0] | startswith("~"))))' "$ZV_CONF" 2>/dev/null); then
      printf '%s\n' "$t" >"${ZV_CONF}.tmp" && chgrp "$ZV_USER" "${ZV_CONF}.tmp" && chmod 0640 "${ZV_CONF}.tmp" \
        && mv -f "${ZV_CONF}.tmp" "$ZV_CONF" || return 1
      zv_running && { systemctl restart "$ZV_SERVICE" || return 1; }
    fi
    return 0
  fi
  np_ua_write zivpn "$ZV_USER"; rc=$?
  (( rc == 2 )) && { echo "zv_sync: could not write the login list" >&2; return 1; }
  zv_running || return 0
  # An account that logged in since ZiVPN started and is not active now:
  # its session ends only with a restart.
  local since gone
  since=$(systemctl show -P ActiveEnterTimestamp "$ZV_SERVICE" 2>/dev/null)
  since=$(date -d "$since" +%s 2>/dev/null) || since=0
  gone=$(np_ua_seen zivpn 1440 | awk -F'\t' -v s="$since" '$2 >= s {print $1}' | sort -u \
           | comm -23 - <(db_query "SELECT username FROM accounts WHERE protocol='zivpn' AND status='active';" | sort -u))
  if [[ -n "$gone" ]]; then
    systemctl restart "$ZV_SERVICE" || return 1
  fi
  return 0
}

# Sources with a ZiVPN flow (conntrack), named by their last login.
zv_online() {
  local seen
  zv_running && command -v conntrack >/dev/null 2>&1 || return 0
  seen=$(np_ua_seen zivpn 1440)
  conntrack -L -p udp 2>/dev/null \
    | awk -v p="$(zv_port)" '{src = ""; n = 0
        for (i = 1; i <= NF; i++) if ($i ~ /^src=/) { n++; if (n == 1) src = substr($i, 5) }
        for (i = 1; i <= NF; i++) if ($i == "sport=" p) { print src; break }}' | sort -u \
    | while read -r ip; do
        awk -F'\t' -v ip="$ip" '$3 == ip {if ($2 > t) {t = $2; u = $1}} END {if (u != "") print u "\t" t "\t" ip}' <<<"$seen"
      done
}

zv_usage() { return 0; }

zv_host() {
  local d ip a
  d=$(get_domain); ip=$(get_ip)
  if valid_domain "$d"; then
    a=$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR == 1 {print $1}')
    [[ -n "$a" && "$a" == "$ip" ]] && { echo "$d"; return; }
  fi
  echo "$ip"
}

zv_details() {
  echo "Host|$(zv_host)"
  echo "Port|$([[ "$(zv_range)" == none ]] && zv_port || zv_range) (udp)"
  echo "Obfs|zivpn"
}

zv_fw_rules() {
  local r; r=$(zv_range)
  echo "table ip ${ZV_TABLE}"
  echo "delete table ip ${ZV_TABLE}"
  [[ "$r" == none ]] && return 0
  cat <<EOT
table ip ${ZV_TABLE} {
  chain prerouting {
    type nat hook prerouting priority dstnat - 10; policy accept;
    fib daddr type local udp dport ${r} redirect to :$(zv_port)
  }
}
EOT
}
