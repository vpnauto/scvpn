#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Backup (SQLite DB + config) as a plain zip, sent to Telegram
#              with a download link
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh

require_root

# Backups are restored from Telegram only (FEATURES 9): the Link of a
# backup message, or its file forwarded to the bot. The archive is sent to
# Telegram and served at its link (the newest $KEEP links work); no other
# copy is kept on this server.
KEEP=48

domain=$(get_domain)
ts=$(date +"%d-%m-%Y")
tm=$(date +"%H-%M-%S")
code=$(openssl rand -hex 4)

umask 077

# Failed runs, one "<epoch><TAB><reason>" line each, since the last backup
# that reached Telegram. A failure used to be only in the journal: with
# Telegram down for days, or the database unreadable, nobody knew the
# backups had stopped. The first failure in a row is reported to the bot
# chat at once (when Telegram answers); the next backup that goes through
# says how many failed and since when.
FAIL_FILE="${AS_ETC}/backup.failed"
bk_fail() {
  local msg="$1" first=0
  err "$msg"
  [[ -s "$FAIL_FILE" ]] || first=1
  printf '%s\t%s\n' "$(date +%s)" "$msg" >>"$FAIL_FILE"
  # Only the newest 200 runs (a week of 5-minute backups would be ~2000).
  if (( $(wc -l <"$FAIL_FILE") > 200 )); then
    tail -n 200 "$FAIL_FILE" >"${FAIL_FILE}.tmp" && mv -f "${FAIL_FILE}.tmp" "$FAIL_FILE"
  fi
  chmod 600 "$FAIL_FILE" 2>/dev/null
  if (( first )) && tg_is_configured; then
    tg_send "<b>[FAILED] Backup vpnauto</b>
Domain : $(html_escape "$domain")
Date   : $(date '+%d-%m-%Y %H:%M:%S')
Error  : $(html_escape "$msg")
The next backups keep trying; this is sent once until one goes through." >/dev/null 2>&1 \
      || warn "The failure could not be reported to Telegram either."
  fi
  exit 1
}

command -v zip >/dev/null 2>&1 || apt-get install -y zip >/dev/null 2>&1
work=$(mktemp -d /root/.backup_work.XXXXXX) || bk_fail "Cannot create a work directory."
trap 'rm -rf "$work" "${work}.out"' EXIT
mkdir -p "$work/etc" "${work}.out"
zip_file="${work}.out/backup-${ts}-${tm}-${code}.zip"

info "Preparing backup..."
# .backup takes a consistent copy of the live database, WAL included; a cp
# of the file could catch it in the middle of a write.
if ! sqlite3 -cmd ".timeout 8000" "$AS_DB" ".backup '${work}/etc/ssh.db'" 2>/dev/null; then
  bk_fail "Could not copy the account database."
fi
cp -f "$AS_DOMAIN_FILE" "$work/etc/" 2>/dev/null
# Extra domains (FEATURES 10): the list only; a restore offers to issue
# their certificates on the new server.
[[ -s "${AS_ETC}/extra-domains" ]] && cp -f "${AS_ETC}/extra-domains" "$work/etc/" 2>/dev/null
# The SSH banner (FEATURES 18): a new server otherwise showed the default.
[[ -s /etc/issue.net ]] && cp -f /etc/issue.net "$work/etc/banner" 2>/dev/null
cp -f "$AS_BOTKEY" "$AS_CHATID" "$work/etc/" 2>/dev/null
# The backup bot, when one is set apart from the report bot (API bot_config).
[[ -s "${AS_ETC}/bot-backup.key" ]] && cp -f "${AS_ETC}/bot-backup.key" "$work/etc/" 2>/dev/null
# SETUP BOT's switches and intervals, and the API's device presets: a
# move to a new server otherwise fell back to the defaults without a word.
for f in bot.conf api-device.conf; do
  [[ -s "${AS_ETC}/$f" ]] && cp -f "${AS_ETC}/$f" "$work/etc/" 2>/dev/null
done
# Website API token: the website keeps working after a restore on a new
# server.
if [[ -s /etc/vpnauto-api/token ]]; then
  mkdir -p "$work/etc/vpnauto-api"; cp -f /etc/vpnauto-api/token "$work/etc/vpnauto-api/" 2>/dev/null
fi
# SlowDNS key pair and nameserver: every SlowDNS client is set up with
# both, so a restore must take them together (the key alone, on another
# server's nameserver, matched no client).
if [[ -s /usr/sbin/vpnauto/slowdns/server.key && -s /usr/sbin/vpnauto/slowdns/server.pub ]]; then
  mkdir -p "$work/etc/slowdns"; cp -f /usr/sbin/vpnauto/slowdns/server.key /usr/sbin/vpnauto/slowdns/server.pub "$work/etc/slowdns/"
  sd_ns=$(grep -E '^NSDOMAIN=' /usr/sbin/vpnauto/slowdns/slowdns.conf 2>/dev/null | head -1 | cut -d= -f2-)
  [[ -n "$sd_ns" ]] && printf '%s\n' "$sd_ns" >"$work/etc/slowdns/nsdomain"
fi
# ZiVPN: its settings (port, range, login mode).
mkdir -p "$work/etc/proto"
[[ -s "${AS_ETC}/zivpn.conf" ]] && cp -f "${AS_ETC}/zivpn.conf" "$work/etc/proto/"
# OpenVPN's CA, server key and tls-auth key: every .ovpn given out embeds
# ca.crt and ta.key, so a new server needs the same ones.
if [[ -s /etc/openvpn/server/ca.crt && -s /etc/openvpn/server/ta.key ]]; then
  mkdir -p "$work/etc/openvpn"
  cp -f /etc/openvpn/server/{ca.crt,server.crt,server.key,ta.key,dh.pem} "$work/etc/openvpn/" 2>/dev/null
fi
# Xray's routing per protocol (outbounds.json, rules.json), which the
# operator may have edited; <protocol>.json is rebuilt from the database.
for p in vmess vless trojan; do
  for f in outbounds.json rules.json; do
    [[ -s "/etc/default/xray/${p}/${f}" ]] || continue
    mkdir -p "$work/etc/xray/${p}"; cp -f "/etc/default/xray/${p}/${f}" "$work/etc/xray/${p}/"
  done
  # The routing identity (routing-panel UUID) other servers log in with
  # when they route through this one (FEATURES 14): a new server restored
  # from this backup must keep it, like the SlowDNS key and OpenVPN CA.
  if [[ -s "/usr/sbin/vpnauto/xray/.routing${p}" ]]; then
    mkdir -p "$work/etc/xray/${p}"; cp -f "/usr/sbin/vpnauto/xray/.routing${p}" "$work/etc/xray/${p}/routing"
  fi
done
# /etc/passwd, shadow and group are deliberately left out: they carried
# root's password hash to Telegram every hour, and restoring them broke
# system users. restore rebuilds customer accounts from the database.

# A plain zip without a password (the operator's choice, 2026-12-08: no
# password to type on restore). Anyone who has the file or its link can
# read it, customer passwords and server keys included: keep the backup
# chat private and the links to yourself. Restore still opens the older
# encrypted backups (.enc, AES; .zip with a ZipCrypto password).
if ! ( cd "$work" && zip -rq "$zip_file" . ) \
   || ! unzip -tq "$zip_file" >/dev/null 2>&1; then
  rm -f "$zip_file"; bk_fail "Failed to create backup archive."
fi
chmod 600 "$zip_file"
ok "Backup made: ${zip_file##*/}"

# A download link to the archive (the same file), to
# paste into Restore on this server or a new one (while this server is
# up: the archive is served from here). Each archive is served from a
# directory with a random name under the web root. nginx lists /vpnauto/
# directories (autoindex on), so backup/ gets an index.html: the
# directory names cannot be listed, only fetched when known. The newest
# $KEEP links work.
PUB_DIR="/var/www/html/vpnauto/backup"
# Local users must not read the archives (they hold the API token, bot
# tokens and server keys): the directories are 0711, so no one but root
# lists them, and each archive is 0640 for nginx's group only. Before,
# 0755/0644 let any account on the server (the closed-source ZiVPN and
# SlowDNS daemons included) list backup/ and read the newest archive.
# Without a usable nginx group the archive stays 0644 (the link must work).
web_grp=$(awk '$1 == "user" { sub(/;.*/, "", $2); print $2; exit }' /etc/nginx/nginx.conf 2>/dev/null)
web_grp=$(id -gn "${web_grp:-www-data}" 2>/dev/null)
[[ "$web_grp" =~ ^[a-z_][a-z0-9_-]*$ && "$web_grp" != root ]] || web_grp=""
pub_lock() {
  chmod 0711 "$PUB_DIR" 2>/dev/null
  find "$PUB_DIR" -mindepth 1 -maxdepth 1 -type d -exec chmod 0711 {} + 2>/dev/null
  [[ -n "$web_grp" ]] || return 0
  find "$PUB_DIR" -mindepth 2 -maxdepth 2 -type f \
    -exec chown "root:${web_grp}" {} + -exec chmod 0640 {} + 2>/dev/null
  return 0
}
link=""
if valid_domain "$domain" && [[ -d /var/www/html/vpnauto ]]; then
  id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null)
  if [[ "$id" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] \
     && install -d -m 0711 "$PUB_DIR" "${PUB_DIR}/${id}" \
     && { [[ -f "${PUB_DIR}/index.html" ]] || install -m 0644 /dev/null "${PUB_DIR}/index.html"; } \
     && if [[ -n "$web_grp" ]]; then
          install -m 0640 -o root -g "$web_grp" "$zip_file" "${PUB_DIR}/${id}/"
        else
          install -m 0644 "$zip_file" "${PUB_DIR}/${id}/"
        fi; then
    link="https://${domain}/vpnauto/backup/${id}/${zip_file##*/}"
    ok "Link: ${link}"
  else
    warn "No download link made (web directory not writable)."
  fi
  find "$PUB_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | tail -n +$(( KEEP + 1 )) | cut -d' ' -f2- | xargs -r -d '\n' rm -rf --
  # Archives published by older versions (0755/0644) are locked too.
  [[ -d "$PUB_DIR" ]] && pub_lock
fi

# The backup bot (API bot_config "bot_backup") when set, else the one bot.
botToken=$(tr -d '[:space:]' 2>/dev/null <"${AS_ETC}/bot-backup.key")
[[ -n "$botToken" ]] || botToken=$(cat "$AS_BOTKEY" 2>/dev/null)
chatId=$(cat "$AS_CHATID" 2>/dev/null)
if [[ -z "$botToken" || -z "$chatId" ]]; then
  # Not an error while the link works: the hourly timer runs whether or
  # not Telegram is set up.
  if [[ -n "$link" ]]; then
    warn "Telegram not configured (main menu -> 5 SETUP BOT): this backup is only at the link above."
    exit 0
  fi
  bk_fail "Telegram not configured (main menu -> 5 SETUP BOT) and no download link: the backup went nowhere."
fi

ipsaya=$(curl -s --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]')
caption="[OK] Backup vpnauto
File   : $(basename "$zip_file")
Domain : ${domain}
IP     : ${ipsaya}
Date   : ${ts} ${tm}
Code   : ${code}${link:+
Link   : ${link}}
Restore: FEATURES -> 9, paste the Link or forward this file to the bot"
# Backups that failed since the last one that went through (bk_fail).
if [[ -s "$FAIL_FILE" ]]; then
  nf=$(wc -l <"$FAIL_FILE")
  f_since=$(head -n 1 "$FAIL_FILE" | cut -f1)
  [[ "$f_since" =~ ^[0-9]+$ ]] && f_since=$(date -d "@${f_since}" '+%d-%m-%Y %H:%M') || f_since="?"
  f_last=$(tail -n 1 "$FAIL_FILE" | cut -f2- | tr -cd '[:print:]' | head -c 200)
  caption+="
Note   : ${nf} backup(s) failed since ${f_since} (last: ${f_last})"
fi

info "Sending backup to Telegram..."
# Token and caption go to curl on stdin, not on
# its command line, where any local process could read them.
resp=$( {
  printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${botToken}/sendDocument")"
  printf 'form-string = %s\n' "$(curl_cfg_quote "chat_id=${chatId}")"
  printf 'form-string = %s\n' "$(curl_cfg_quote "caption=${caption}")"
} | curl -s --max-time 120 --config - -F "document=@${zip_file}" 2>/dev/null )

if [[ "$resp" == *'"ok":true'* ]]; then
  ok "Backup sent to Telegram."
  rm -f "$FAIL_FILE"
else
  # Fail the run so the timer shows it.
  if [[ -n "$link" ]]; then bk_fail "Telegram send failed; this backup is only at its link on the server."
  else bk_fail "Telegram send failed; this backup went nowhere."; fi
fi
ok "Backup complete."
