#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Restore a Telegram backup (SQLite DB + config), then recreate
#              SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# An archive from another server (migration) is trusted only as far as it is
# checked here: its database reaches chpasswd, useradd and bash arithmetic
# that run as root, so anything that is not plain data is refused.
# ========================================================
. /usr/sbin/vpnauto/lib/xray.sh

require_root
BACKUP_DIR="/root/vpnauto-backups"
# Databases replaced by a restore (pre-restore-*.db): the newest are kept
# in BACKUP_DIR, a copy to fall back on by hand after a wrong restore.
PRE_KEEP=10

clear
line
echo -e "${WHITE}  RESTORE BACKUP${NC}"
line

umask 077
# Lines typed or pasted ahead (a pasted list of links with a blank line in
# it, say) would answer the next question: "n" is the only no to most of
# them, so a leftover link said yes to the backup's SlowDNS, OpenVPN keys
# or banner. Whatever is waiting is dropped before each question. Only on
# a terminal: answers given through a pipe are meant for those questions.
flush_input() {
  [[ -t 0 ]] || return 0
  local _junk
  while read -r -t 0.1 -N 100000 _junk; do :; done
  return 0
}

work=$(mktemp -d /root/.restore_work.XXXXXX) || { err "Cannot create a work directory."; exit 1; }
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/x"

# "N accounts (SSH a, VMESS b, VLESS c, TROJAN d)" for a database: the
# accounts in use (active, or locked by Limit IP/quota).
db_summary() {
  local r t s vm vl tr
  r=$(sqlite3 -readonly -cmd ".timeout 8000" -cmd 'PRAGMA trusted_schema=OFF' -separator ' ' "$1" "
SELECT count(*), coalesce(sum(protocol='ssh'),0), coalesce(sum(protocol='vmess'),0),
       coalesce(sum(protocol='vless'),0), coalesce(sum(protocol='trojan'),0)
  FROM accounts WHERE status IN ('active','suspended');" 2>/dev/null) || return 1
  read -r t s vm vl tr <<<"$r"
  [[ "$t" =~ ^[0-9]+$ && "$s$vm$vl$tr" =~ ^[0-9]+$ ]] || return 1
  printf '%s account%s (SSH %s, VMESS %s, VLESS %s, TROJAN %s)' "$t" "$( (( t == 1 )) || echo s)" "$s" "$vm" "$vl" "$tr"
}

# When an archive was made: from its name, else its mtime.
when_made() {
  local n="${1##*/}"
  if [[ "$n" =~ ^backup-([0-9]{2})-([0-9]{2})-([0-9]{4})-([0-9]{2})-([0-9]{2})-([0-9]{2})- ]]; then
    printf '%s-%s-%s %s:%s:%s' "${BASH_REMATCH[@]:1:6}"
  else
    date -r "$1" '+%d-%m-%Y %H:%M:%S' 2>/dev/null
  fi
}

# Backups since 2026-12-08 evening: a plain zip without a password (no
# password to type). Older ones are still read: backup-*.enc (2026-12-07
# to 2026-12-08), a zip encrypted with AES-256 (openssl enc, PBKDF2) as a
# whole, and before that backup-*.zip with a ZipCrypto password.
BK_ITER=200000
# Potato backups (see potato_convert): a ZipCrypto zip with this password,
# the same on every Potato server (PotatoNC2022 for the old format).
POTATO_ZIP_PASS=(PotatoNC2024 PotatoNC2022)
FROM_POTATO=0
# Backups merged in one restore at most (one Link per line).
MERGE_MAX=50
# (A zip's header holds NUL bytes, which $(...) warns about: dropped first.)
is_enc() { [[ "$(head -c 8 "$1" 2>/dev/null | tr -d '\0')" == "Salted__" ]]; }
# dec_archive SRC DST PASS-SPEC: the zip inside SRC, checked. PASS-SPEC is
# openssl's: file:PATH, or fd:3 with the password on fd 3 (never on a
# command line).
dec_archive() {
  rm -f "$2"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter "$BK_ITER" -md sha256 -in "$1" -out "$2" -pass "$3" 2>/dev/null \
    && unzip -tq "$2" >/dev/null 2>&1
}
# zip_encrypted ZIP: true when any entry of ZIP has a password (an older
# ZipCrypto backup). Read from the entries' flags, so unzip never stops
# to ask for a password on the terminal.
zip_encrypted() {
  python3 -I -c 'import sys, zipfile
sys.exit(0 if any(i.flag_bits & 1 for i in zipfile.ZipFile(sys.argv[1]).infolist()) else 1)' "$1" 2>/dev/null
}
# zip_room ZIP: refuses (exits) an archive that unpacks to more than
# UNZIP_MAX bytes, or to more than the free space of the work directory
# less UNZIP_RESERVE: a full disk stops the live panel's database writes
# (API, expiry jobs) while the restore runs. Read from the zip's own
# directory of entries (zip_extract stops each entry at its declared size
# and caps the total again).
UNZIP_MAX=$(( 1024 * 1024 * 1024 ))
UNZIP_RESERVE=$(( 100 * 1024 * 1024 ))
zip_room() {
  local total free
  total=$(python3 -I -c 'import sys, zipfile
print(sum(i.file_size for i in zipfile.ZipFile(sys.argv[1]).infolist()))' "$1" 2>/dev/null)
  [[ "$total" =~ ^[0-9]+$ ]] || { err "Cannot read the archive's contents; nothing changed."; exit 1; }
  if (( total > UNZIP_MAX )); then
    err "The archive unpacks to $(( total / 1048576 )) MB, over $(( UNZIP_MAX / 1048576 )) MB: not a backup; nothing changed."
    exit 1
  fi
  free=$(df -Pk "$work" 2>/dev/null | awk 'NR == 2 {print $4}')
  if [[ "$free" =~ ^[0-9]+$ ]] && (( total + UNZIP_RESERVE > free * 1024 )); then
    err "Not enough free disk space to unpack the archive ($(( total / 1048576 )) MB, $(( free / 1024 )) MB free); nothing changed."
    exit 1
  fi
  return 0
}
# zip_extract ZIP DIR: the archive's files into DIR. unzip writes an
# entry's whole data stream whatever size the zip declares: an entry
# declared as 100 bytes that inflates to gigabytes passed zip_room and
# filled the disk of the live database. Python's zipfile stops at the
# declared size and checks the CRC; the total is capped as in zip_room
# (and the free space), and so is the number of entries (inodes). Paths
# were checked before (no absolute, "..", links); modes as unzip sets them
# (permission bits only).
ZIP_MAX_ENTRIES=20000
zip_extract() {
  local free lim=$UNZIP_MAX
  free=$(df -Pk "$2" 2>/dev/null | awk 'NR == 2 {print $4}')
  [[ "$free" =~ ^[0-9]+$ ]] && (( free * 1024 - UNZIP_RESERVE < lim )) && lim=$(( free * 1024 - UNZIP_RESERVE ))
  (( lim > 0 )) || return 1
  python3 -I - "$1" "$2" "$lim" "$ZIP_MAX_ENTRIES" 2>/dev/null <<'PY'
import os, stat, sys, zipfile
src, dst, lim, most = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
z = zipfile.ZipFile(src)
os.makedirs(dst, exist_ok=True)
items = z.infolist()
if len(items) > most:
    sys.exit(3)
total = 0
for i in items:
    n = i.filename
    parts = n.split("/")
    if n.startswith("/") or "\\" in n or ".." in parts or "\0" in n:
        sys.exit(2)
    mode = i.external_attr >> 16
    if stat.S_ISLNK(mode):
        sys.exit(2)
    p = os.path.join(dst, n)
    if n.endswith("/"):
        os.makedirs(p, exist_ok=True)
        if mode & 0o777:
            os.chmod(p, mode & 0o777)
        continue
    os.makedirs(os.path.dirname(p) or dst, exist_ok=True)
    with z.open(i) as s, open(p, "xb") as o:
        while True:
            b = s.read(1 << 20)
            if not b:
                break
            total += len(b)
            if total > lim:
                sys.exit(4)
            o.write(b)
    if mode & 0o777:
        os.chmod(p, mode & 0o777)
PY
}
# zc_unwrap SRC DST: an older ZipCrypto zip SRC rewritten as the plain zip
# DST, with the password read from stdin. unzip takes a password only as
# -P (seen by every user in ps) or from the terminal, so Python's zipfile
# reads it. Entry names and modes are kept as they are, so the path and
# link checks below see the same archive. Returns 1 on a wrong password or
# a damaged archive (every entry's CRC is checked).
zc_unwrap() {
  rm -f "$2"
  python3 -I - "$1" "$2" 3<&0 <<'PY' 2>/dev/null || { rm -f "$2"; return 1; }
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with os.fdopen(3, "rb") as f:
    pw = f.read().rstrip(b"\n")
if not pw:
    sys.exit(1)
with zipfile.ZipFile(src) as z:
    z.setpassword(pw)
    with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as out:
        for i in z.infolist():
            data = z.read(i)
            o = zipfile.ZipInfo(i.filename, i.date_time)
            o.external_attr, o.create_system = i.external_attr, i.create_system
            o.compress_type = zipfile.ZIP_DEFLATED
            out.writestr(o, data)
PY
  unzip -tq "$2" >/dev/null 2>&1
}

# The backup file forwarded to this server's bot, fetched from Telegram:
# the newest .enc/.zip document the bot got in the last 24 hours (Telegram
# keeps a bot's updates that long) in the backup chat itself (SETUP BOT's
# chat id), or in a private chat from an admin of that chat (the backup
# chat is often a group or channel, and the operator forwards the file to
# the bot directly). Files from anyone else are ignored. The way to
# restore when the server that made the backup is gone: its download link
# died with it. A bot does not get the documents it sends itself, so the
# file has to be forwarded to it. The token goes to curl on stdin
# (curl_cfg_quote), never on its command line. Sets backup_file; returns
# 1 when nothing is there (yet).
tg_api() {
  local m="$1" kv; shift
  { printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/bot${TG_TOKEN}/${m}")"
    for kv in "$@"; do printf 'data = %s\n' "$(curl_cfg_quote "$kv")"; done; } \
    | curl -s --connect-timeout 10 --max-time 30 --config - 2>/dev/null
}
tg_fetch_backup() {
  local chat resp desc list fdate cid ctype uid sid fid fname fsize who st fpath ignored=0
  TG_TOKEN=$(tr -d '[:space:]' <"$AS_BOTKEY" 2>/dev/null); chat=$(tr -d '[:space:]' <"$AS_CHATID" 2>/dev/null)
  [[ "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ && "$chat" =~ ^-?[0-9]+$ ]] \
    || { err "The bot is not set: main menu -> 5 SETUP BOT."; exit 1; }
  info "Looking for the backup file forwarded to the bot ..."
  # offset=-100: the newest 100 updates.
  resp=$(tg_api getUpdates "offset=-100" "timeout=0")
  if [[ "$(jq -r '.ok' <<<"$resp" 2>/dev/null)" != "true" ]]; then
    desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null | tr -cd '[:print:]' | head -c 200)
    case "$(jq -r '.error_code // empty' <<<"$resp" 2>/dev/null)" in
      401|404) err "Telegram refused the bot token (${desc}): main menu -> 5 SETUP BOT." ;;
      409)     err "The bot's messages go to a webhook or another program (${desc}): paste the Link instead." ;;
      "")      err "Telegram did not answer: check the connection, or paste the Link instead." ;;
      *)       err "Telegram: ${desc:-error}" ;;
    esac
    exit 1
  fi
  # Newest first, at most 10 looked at. Fields are split at \x1f, not a
  # tab: read joins runs of a whitespace separator, and a channel post has
  # no sender (an empty field).
  list=$(jq -r '
    [ .result[] | (.message // .channel_post // empty)
      | select((.document.file_name // "") | test("\\.(enc|zip)$"; "i"))
      | [ (.date | tostring), (.chat.id | tostring), (.chat.type // ""), ((.from.id // "") | tostring),
          ((.sender_chat.id // "") | tostring),
          (.document.file_id // ""),
          (.document.file_name | explode | map(select(. >= 32 and (. < 127 or . > 159))) | implode | .[0:200]),
          ((.document.file_size // 0) | tostring),
          ((if .from then ((.from.first_name // "") + (if .from.username then " @" + .from.username else "" end))
            else (.sender_chat.title // .chat.title // "") end)
           | explode | map(select(. >= 32 and (. < 127 or . > 159))) | implode | .[0:64]) ] ]
    | sort_by(.[0] | tonumber) | reverse | .[:10][] | join("\u001f")' <<<"$resp" 2>/dev/null)
  fid=""
  while IFS=$'\x1f' read -r fdate cid ctype uid sid fid fname fsize who; do
    [[ "$fdate" =~ ^[0-9]+$ && "$fid" =~ ^[A-Za-z0-9_-]{10,512}$ && "$fsize" =~ ^[0-9]+$ ]] || { fid=""; continue; }
    # In the backup chat itself: a channel post (only its admins can post),
    # an anonymous admin of the group, or the owner in a private backup chat
    # (SETUP BOT's default, the id from @userinfobot: only they and the bot
    # write there) are trusted as they are. Anyone else, in a group or in
    # a private chat with the bot, must be an admin of the backup chat: a
    # plain group member can get the backups there, so a file of theirs
    # could carry anything.
    if [[ "$cid" == "$chat" ]]; then
      [[ "$ctype" == channel || "$sid" == "$chat" ]] && break
      [[ "$ctype" == private && "$uid" == "$chat" ]] && break
    elif [[ "$ctype" != private ]]; then
      ignored=1; fid=""; continue
    fi
    if [[ "$uid" =~ ^[0-9]+$ ]]; then
      st=$(tg_api getChatMember "chat_id=${chat}" "user_id=${uid}" | jq -r '.result.status // empty' 2>/dev/null)
      [[ "$st" == creator || "$st" == administrator ]] && break
    fi
    ignored=1; fid=""
  done <<<"$list"
  if [[ -z "$fid" ]]; then
    (( ignored )) && warn "A backup file sent to the bot by someone who is not an admin of the backup chat was ignored."
    return 1
  fi
  # Bots can download files up to 20 MB.
  (( fsize <= 20971520 )) || { err "The file is larger than 20 MB, which a bot cannot download: paste the Link instead."; exit 1; }
  [[ "$fname" =~ ^[A-Za-z0-9._-]{1,128}\.(zip|enc)$ ]] || fname="backup-telegram.enc"
  info "Found ${fname}, sent $(date -d "@${fdate}" '+%d-%m-%Y %H:%M') by ${who:-?}"
  fpath=$(tg_api getFile "file_id=${fid}" | jq -r '.result.file_path // empty' 2>/dev/null)
  if [[ ! "$fpath" =~ ^[A-Za-z0-9_./-]{1,256}$ || "$fpath" == *..* ]]; then
    err "Telegram did not give the file (${fname})."; exit 1
  fi
  mkdir -p "$work/dl"
  backup_file="$work/dl/${fname}"
  if ! printf 'url = %s\n' "$(curl_cfg_quote "https://api.telegram.org/file/bot${TG_TOKEN}/${fpath}")" \
         | curl -fsS --proto '=https' --connect-timeout 15 --max-time 300 --max-filesize 20971520 \
                --config - -o "$backup_file" 2>/dev/null \
     || [[ ! -s "$backup_file" ]]; then
    err "Download from Telegram failed."; exit 1
  fi
  ok "Downloaded $(( $(stat -c %s "$backup_file") / 1024 )) KB from Telegram"
  from_where="from Telegram"
}

# Backups are restored from Telegram only, from a backup message there:
# its Link (served by the server that made it), or its file forwarded to
# the bot. Archives on this server are not offered.
backup_file="" from_where=""
echo -e " Now on this server: $(db_summary "$AS_DB" || echo "no account database")"
echo ""
echo " Restore from a Telegram backup message (a Potato backup works too):"
echo "  - paste its Link here, or"
if tg_is_configured; then
  echo "  - forward its file to your bot (in a private chat with it), then just press Enter"
else
  echo "  - forward its file to your bot (set the bot first: main menu -> 5 SETUP BOT)"
fi
echo "  Several backups (from several servers) are merged into this one: paste"
echo "  one Link per line; an empty line ends the list."
read -rp "Link: " backup_file
backup_file=$(printf '%s' "$backup_file" | tr -d '[:space:]')
links=()
if [[ -n "$backup_file" ]]; then
  links=("$backup_file")
  while (( ${#links[@]} < MERGE_MAX )); do
    read -rp "Next link (Enter = no more): " l || break
    l=$(printf '%s' "$l" | tr -d '[:space:]')
    # A blank line in a pasted block, with more of the paste still
    # waiting, is skipped: the links after it were read as answers to
    # the questions below before.
    # Only on a terminal: through a pipe the next lines are answers.
    if [[ -z "$l" ]]; then
      [[ -t 0 ]] && read -r -t 0 && continue
      break
    fi
    if [[ ! "$l" =~ ^[Hh][Tt][Tt][Pp][Ss]?:// ]]; then warn "Not a link, skipped: ${l:0:60}"; continue; fi
    # The same link twice would merge a backup with itself: every account
    # in it "left out" once, for nothing.
    if [[ " ${links[*]} " == *" ${l} "* ]]; then info "Same link again, skipped."; continue; fi
    links+=("$l")
  done
  (( ${#links[@]} >= MERGE_MAX )) && warn "At most ${MERGE_MAX} backups at once; the rest were not read."
fi
if [[ -z "$backup_file" ]]; then
  tg_is_configured || { info "Restore cancelled; nothing changed."; exit 0; }
  until tg_fetch_backup; do
    warn "No backup file reached the bot in the last 24 hours (from the backup chat or one of its admins)."
    # (No terminal any more: stop, not ask Telegram again and again.)
    flush_input; read -rp "Forward the backup file to the bot, then press Enter (n to stop): " c || c=n
    [[ "$c" =~ ^[Nn]$ ]] && { info "Restore cancelled; nothing changed."; exit 0; }
  done
elif [[ ! "$backup_file" =~ ^[Hh][Tt][Tt][Pp][Ss]?:// ]]; then
  err "Not a link: paste the Link line of the Telegram backup message."; exit 1
fi



# The archive's database is never used as it is: its rows are copied into a
# new database made with this version's own schema (db_init), so nothing of
# the archive's schema comes along (triggers, views, column defaults), and
# the copy is checked. Every version had the same account columns.
# PRAGMA trusted_schema=OFF: the archive's views and triggers, if any, may
# not call functions with side effects while it is read.
# Names a restored SSH account may not have besides AS_RESERVED_USERS: the
# service user of ZiVPN, and those of Hysteria2 and NoobzVPN (taken out
# 2026-12-09; a server may still have them) (np_sys_user adopts an
# existing user of that name, and xp-ssh deletes it when the customer
# expires).
RESTORE_RESERVED="zivpn hysteria noobzvpns"
clean_db() {
  local src="$1" dst="$2"
  [[ "$(sqlite3 -readonly -cmd 'PRAGMA trusted_schema=OFF' "$src" "PRAGMA quick_check;" 2>/dev/null)" == "ok" ]] \
    || { err "The backup database is damaged."; return 1; }
  rm -f "$dst" "${dst}-wal" "${dst}-shm"
  ( AS_DB="$dst"; db_init ) >/dev/null 2>&1
  [[ "$(sqlite3 -readonly "$dst" "SELECT count(*) FROM accounts;" 2>/dev/null)" == "0" ]] \
    || { err "Cannot prepare a database for the check."; return 1; }
  # Only the protocols the panel serves: rows of ones it no longer has
  # (in backups from 2026-12-06) stay behind, as do tables it does not use.
  local ctl="'*['||char(1)||'-'||char(31)||char(127)||']*'"
  # $src is in the mktemp work directory: no quote can be in its path.
  # A backup made since 2026-12-08 has created_by (reseller) and kind
  # (NORMAL/TRIAL) too; an older one gets the defaults.
  local extra="" have
  have=$(sqlite3 -readonly "$src" "SELECT group_concat(name, ' ') FROM pragma_table_info('accounts');" 2>/dev/null)
  [[ " $have " == *" created_by "* ]] && extra+=", created_by"
  [[ " $have " == *" kind "* ]] && extra+=", kind"
  sqlite3 -bail -cmd 'PRAGMA trusted_schema=OFF' "$dst" "
ATTACH '${src}' AS bk;
BEGIN;
INSERT INTO accounts (id, protocol, username, secret, quota_bytes, used_bytes,
                      limit_ip, expired_at, status, created_at, updated_at, note${extra})
  SELECT id, protocol, username, secret, quota_bytes, used_bytes,
         limit_ip, expired_at, status, created_at, updated_at, note${extra} FROM bk.accounts
  WHERE protocol IN (${AS_PROTOCOLS_SQL});
INSERT INTO audit_log (ts, actor, action, protocol, username, detail)
  SELECT ts, actor, action, protocol, username, detail FROM bk.audit_log
  WHERE typeof(ts)='integer' AND typeof(actor)='text' AND typeof(action)='text'
    AND typeof(detail)='text'
    AND NOT (actor || action || coalesce(protocol,'') || coalesce(username,'') || detail) GLOB ${ctl}
  ORDER BY id;
INSERT OR REPLACE INTO meta(key,value) VALUES ('schema_version','3');
COMMIT;
DETACH bk;" >/dev/null 2>&1 \
    || { err "The backup database has invalid or duplicate rows; nothing changed."; return 1; }
  # An SSH password over 100 bytes (Potato allowed 128): Dropbear refuses
  # it, and check_db would refuse the whole backup for it.
  local lw="protocol = 'ssh' AND status IN ('active','suspended') AND length(CAST(secret AS BLOB)) > 100" ln
  ln=$(printf '%s\n' "SELECT group_concat(username, ' ') FROM accounts WHERE ${lw};" | sqlite3 "$dst" 2>/dev/null)
  if [[ -n "$ln" ]]; then
    printf '%s\n' "UPDATE accounts SET status = 'deleted' WHERE ${lw};" | sqlite3 -bail "$dst" 2>/dev/null \
      || { err "Cannot prepare the backup database; nothing changed."; return 1; }
    warn "Not restored (SSH password longer than 100 characters): ${ln}"
  fi
  check_db "$dst" || return 1
  # An SSH account named like a system user (AS_RESERVED_USERS: slowdns,
  # refused since 2026-12-07; RESTORE_RESERVED) is not restored: its Unix
  # user would be the one systemd runs that service as. Nor is one named
  # like a local user here that is not a customer's (backup, proxy, mail,
  # _apt, ...): recreate_accounts skips those, and the panel and API showed
  # an "active" account nobody could log in to. Unix names have case.
  local r rsv="" sys="" names
  for r in $AS_RESERVED_USERS $RESTORE_RESERVED; do rsv+="${rsv:+,}'${r}'"; done
  # (acc_is_customer_user's rule, in one pass over passwd: a customer's
  # user has uid 1000-59999 and a nologin or false shell.)
  while IFS= read -r r; do
    [[ "$r" =~ ^[A-Za-z0-9_]{3,32}$ ]] && sys+="${sys:+,}'${r}'"
  done < <(getent passwd 2>/dev/null | awk -F: '!($3 ~ /^[0-9]+$/ && $3 >= 1000 && $3 < 60000 && $7 ~ /\/(nologin|false)$/) {print $1}')
  [[ -n "$sys" ]] || sys="''"
  local where="protocol = 'ssh' AND status IN ('active','suspended')
               AND (lower(username) IN (${rsv}) OR username IN (${sys}))"
  names=$(printf '%s\n' "SELECT group_concat(username, ' ') FROM accounts WHERE ${where};" \
            | sqlite3 "$dst" 2>/dev/null)
  if [[ -n "$names" ]]; then
    printf '%s\n' "UPDATE accounts SET status = 'deleted' WHERE ${where};" | sqlite3 -bail "$dst" 2>/dev/null \
      || { err "Cannot prepare the backup database; nothing changed."; return 1; }
    warn "Not restored (name of a system user, or reserved for one): ${names}"
  fi
}

# Every account row must be plain data: integers where bash does arithmetic,
# names useradd accepts, passwords without control characters (a newline in
# one would give chpasswd a second "user:password" line, root's included).
check_db() {
  local f="$1" ctl="" n bad
  for n in {1..31} 127; do ctl+=" OR instr(secret, char(${n})) > 0"; done
  # Xray secrets reach JSON and share links: UUIDs for VMess/VLESS, the SSH
  # password character set for Trojan.
  bad=$(sqlite3 -readonly "$f" "SELECT COUNT(*) FROM accounts WHERE
          protocol NOT IN (${AS_PROTOCOLS_SQL})
          OR (protocol IN ('vmess','vless')
              AND (length(secret) != 36 OR secret GLOB '*[^0-9a-f-]*'))
          OR (protocol = 'trojan'
              AND (length(secret) NOT BETWEEN 3 AND 64 OR secret GLOB '*[^A-Za-z0-9._-]*'))
          OR (protocol = 'zivpn' AND status != 'deleted'
              AND (length(secret) NOT BETWEEN 3 AND 64 OR secret GLOB '*[^A-Za-z0-9._-]*'))
          OR status NOT IN ('active','suspended','expired','deleted')
          OR typeof(expired_at) != 'integer' OR expired_at < 0
          OR typeof(limit_ip) != 'integer' OR limit_ip < 0
          OR typeof(quota_bytes) != 'integer' OR quota_bytes < 0
          OR typeof(used_bytes) != 'integer' OR used_bytes < 0
          OR typeof(created_at) != 'integer' OR created_at < 0
          OR typeof(updated_at) != 'integer' OR updated_at < 0
          OR typeof(note) != 'text' OR note GLOB '*[^A-Za-z0-9_.:-]*'
          OR typeof(username) != 'text' OR length(username) NOT BETWEEN 3 AND 32
          OR username GLOB '*[^A-Za-z0-9_]*'
          OR typeof(secret) != 'text' OR length(secret) = 0 OR length(secret) > 128
          OR (protocol = 'ssh' AND status IN ('active','suspended') AND length(CAST(secret AS BLOB)) > 100)
          OR typeof(created_by) != 'text' OR length(created_by) > 17
          OR created_by GLOB '*[^A-Za-z0-9 ]*'
          OR kind NOT IN ('NORMAL','TRIAL')
          ${ctl};" 2>/dev/null)
  # (SSH passwords: Dropbear 2019.78 refuses one over 100 bytes. created_by:
  # what the API takes, v2_by: up to 17 letters, digits and spaces. kind:
  # db_insert_account writes NORMAL or TRIAL only.)
  if [[ "$bad" != "0" ]]; then
    err "The backup database has ${bad:-unreadable} invalid account row(s); nothing changed."
    return 1
  fi
}
# ---- Potato backups ----
# A backup made by a Potato Tunneling server (its Backup menu) is a zip
# with a fixed ZipCrypto password (POTATO_ZIP_PASS, above) holding one folder,
# backup/: that server's /etc/passwd, shadow and group, its Xray folders,
# cron.d, banner.com, and its data folder potatonc/ whose potato.db holds
# the accounts (account_sshs, account_vmesses, account_vlesses,
# account_trojans: username, password or uuid, date_time = the expiry as
# an epoch, date_exp the same as a date, limit_ip, max_bw/use_bw in bytes,
# 0 = unlimited, status AKTIF or RECOVERY = expired, status_lock, type
# NORMAL/TRIAL) and the server row (domain, ns). potatonc/slowdns has the
# SlowDNS key pair, potatonc/.routing<proto> the routing identity
# (UUID="..." lines, as ours).
# potato_convert SRC OUT turns SRC (the backup/ folder) into OUT laid out
# like one of our backups (etc/ssh.db with this version's schema, banner,
# domain, slowdns/, xray/<proto>/routing), so the rest of the restore
# treats it like ours, with the same checks and questions. Rows that are
# not plain data, and accounts whose name (SSH with its case, Xray without)
# or Xray UUID another account of that protocol has (the one in use, else
# the later expiry, is kept), are left out and listed. The passwd/shadow files,
# Xray configs, cron jobs and Telegram bot of that server are not used:
# accounts are made again from the database, this server keeps its own
# settings.
# A column of a Potato table as plain text (NULL otherwise).
pt_txt() { printf "(CASE WHEN typeof(%s) IN ('text','integer') THEN CAST(%s AS TEXT) END)" "$1" "$1"; }
# ... as a whole number 0..10^15 (NULL otherwise).
pt_num() {
  printf "(CASE WHEN typeof(%s)='integer' AND %s BETWEEN 0 AND 1000000000000000 THEN %s
              WHEN typeof(%s)='text' AND %s != '' AND %s NOT GLOB '*[^0-9]*' AND length(%s) <= 15 THEN CAST(%s AS INTEGER)
              WHEN typeof(%s)='real' AND %s BETWEEN 0 AND 1000000000000000 THEN CAST(%s AS INTEGER) END)" \
    "$1" "$1" "$1" "$1" "$1" "$1" "$1" "$1" "$1" "$1" "$1"
}
potato_convert() {
  local src="$1" out="$2" pdb="$1/potatonc/potato.db" db sel="" spec p tbl sc have
  local uuid_glob h x skipped dom ns f
  [[ "$(sqlite3 -readonly -cmd 'PRAGMA trusted_schema=OFF' "$pdb" "PRAGMA quick_check;" 2>/dev/null)" == "ok" ]] \
    || { err "The Potato backup's database is damaged."; return 1; }
  mkdir -p "$out/etc" || return 1
  db="$out/etc/ssh.db"
  ( AS_DB="$db"; db_init ) >/dev/null 2>&1
  [[ "$(sqlite3 -readonly "$db" "SELECT count(*) FROM accounts;" 2>/dev/null)" == "0" ]] \
    || { err "Cannot prepare a database for the Potato backup."; return 1; }
  # One SELECT per account table there is; a column an older Potato lacks
  # gets its default.
  for spec in ssh:account_sshs:password vmess:account_vmesses:uuid vless:account_vlesses:uuid trojan:account_trojans:uuid; do
    IFS=: read -r p tbl sc <<<"$spec"
    have=" $(sqlite3 -readonly -cmd 'PRAGMA trusted_schema=OFF' "$pdb" \
              "SELECT group_concat(name, ' ') FROM pragma_table_info('${tbl}');" 2>/dev/null) "
    [[ "$have" == *" username "* && "$have" == *" ${sc} "* ]] || continue
    pc() { if [[ "$have" == *" $1 "* ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
    sel+="${sel:+ UNION ALL }SELECT '${p}', $(pt_txt username), $(pt_txt "$sc"),
      $(pt_num "$(pc date_time NULL)"), $(pt_txt "$(pc date_exp NULL)"), $(pt_num "$(pc days 0)"),
      $(pt_num "$(pc limit_ip 0)"), $(pt_num "$(pc max_bw 0)"), $(pt_num "$(pc use_bw 0)"),
      upper(coalesce($(pt_txt "$(pc type "'NORMAL'")"), '')),
      upper(coalesce($(pt_txt "$(pc status_lock "'UNLOCKED'")"), '')),
      upper(coalesce($(pt_txt "$(pc status "'AKTIF'")"), ''))
      FROM pt.${tbl}"
  done
  [[ -n "$sel" ]] || { err "The Potato backup has no account tables."; return 1; }
  h='[0-9a-f]'
  uuid_glob="$h$h$h$h$h$h$h$h-$h$h$h$h-$h$h$h$h-$h$h$h$h-$h$h$h$h$h$h$h$h$h$h$h$h"
  # $pdb is in the mktemp work directory: no quote can be in its path.
  # The rows are read into pt_imp (a table of $db, dropped at the end) and
  # checked there.
  sqlite3 -bail -cmd 'PRAGMA trusted_schema=OFF' "$db" "
ATTACH '${pdb}' AS pt;
CREATE TABLE pt_imp (protocol, username, secret, e_time, e_date, days, limit_ip,
                     quota, used, kind, lck, st, status TEXT, note TEXT, why TEXT DEFAULT '');
INSERT INTO pt_imp (protocol, username, secret, e_time, e_date, days, limit_ip, quota, used, kind, lck, st)
  ${sel};
UPDATE pt_imp SET secret = lower(trim(secret)) WHERE protocol IN ('vmess','vless');
UPDATE pt_imp SET e_time = NULL WHERE e_time = 0;
UPDATE pt_imp SET e_time = CAST(strftime('%s', e_date || ' 23:59:59', 'utc') AS INTEGER)
 WHERE e_time IS NULL AND e_date GLOB '[0-9][0-9][0-9][0-9]-[01][0-9]-[0-3][0-9]';
UPDATE pt_imp SET why = 'name not allowed here (3-32 letters, digits, _, not only digits)'
 WHERE username IS NULL OR length(username) NOT BETWEEN 3 AND 32 OR username GLOB '*[^A-Za-z0-9_]*'
    OR (protocol = 'ssh' AND username NOT GLOB '*[^0-9]*');
UPDATE pt_imp SET why = 'no valid expiry' WHERE why = '' AND (e_time IS NULL OR e_time > 253402300799);
UPDATE pt_imp SET why = 'invalid UUID' WHERE why = '' AND protocol IN ('vmess','vless')
   AND (secret IS NULL OR secret NOT GLOB '${uuid_glob}');
UPDATE pt_imp SET why = 'invalid password' WHERE why = '' AND protocol = 'trojan'
   AND (secret IS NULL OR length(secret) NOT BETWEEN 3 AND 64 OR secret GLOB '*[^A-Za-z0-9._-]*');
-- SSH: printable ASCII, at most 100 (Dropbear 2019.78 refuses a longer
-- password, so that customer could never log in).
UPDATE pt_imp SET why = 'invalid password (or over 100 characters)' WHERE why = '' AND protocol = 'ssh'
   AND (secret IS NULL OR length(secret) NOT BETWEEN 1 AND 100 OR secret GLOB '*[^ -~]*');
-- RECOVERY (expired, kept for recovery) is our 'expired', and so is an
-- AKTIF account already past its expiry: imported as active, every one
-- got its Unix user made, then expired a minute later by xp-ssh/xp-xray
-- with a Telegram message each. A lock is the quota's when the quota is
-- used up, else the operator's. SSH traffic is not counted here, so an
-- SSH account Potato locked for its quota has no quota to be over: it is
-- active (as 'quota' it was a lock nothing here lifts or explains).
UPDATE pt_imp SET
  status = CASE WHEN st IN ('RECOVERY','EXPIRED') OR e_time <= CAST(strftime('%s','now') AS INTEGER) THEN 'expired'
                WHEN lck IN ('', 'UNLOCKED') THEN 'active'
                WHEN protocol = 'ssh' AND quota > 0 AND used >= quota THEN 'active'
                ELSE 'suspended' END;
UPDATE pt_imp SET note = CASE WHEN status != 'suspended' THEN ''
                              WHEN quota > 0 AND used >= quota THEN 'quota' ELSE 'locked' END;
DETACH pt;" >/dev/null 2>&1 || { err "Cannot read the Potato backup's accounts; nothing changed."; return 1; }
  # Two accounts of one protocol with the same name (with its case for
  # SSH, Unix names have one; without for Xray, as Xray compares them) or
  # the same UUID/password (not SSH): taken in order of preference (in
  # use, then the later expiry, then the order in the backup), one is kept
  # when no account kept before it has its name or UUID; the same pass as
  # merge_backups. Only those really in the way are left out: a row that
  # clashed only with one already left out is kept.
  local losers sql="" r
  losers=$(sqlite3 -readonly -separator $'\x1f' "$db" "
SELECT rowid, protocol, username, CASE WHEN protocol = 'ssh' THEN '' ELSE secret END FROM pt_imp
 WHERE why = '' ORDER BY (status != 'expired') DESC, e_time DESC, rowid;" \
    | awk -F $'\x1f' '{
        n = $2 FS ($2 == "ssh" ? $3 : tolower($3)); x = $2 FS $4
        if ((n in N) || ($2 != "ssh" && (x in X))) { print $1; next }
        N[n] = 1; if ($2 != "ssh") X[x] = 1
      }') || { err "Cannot read the Potato backup's accounts; nothing changed."; return 1; }
  while IFS= read -r r; do
    [[ "$r" =~ ^[0-9]+$ ]] && sql+="UPDATE pt_imp SET why = 'same name or UUID as another account of this protocol' WHERE rowid = ${r};"$'\n'
  done <<<"$losers"
  # On stdin, not as one argument: a few thousand lines are over the
  # kernel's limit for one argument. Every line starts with SQL (never
  # a dot-command). Prints the rows left out as protocol<US>username<US>reason.
  skipped=$(printf '%s' "BEGIN;
${sql}
SELECT protocol, CASE WHEN username IS NULL OR username GLOB '*[^ -~]*' THEN '?' ELSE substr(username, 1, 32) END,
       why FROM pt_imp WHERE why != '';
INSERT INTO accounts (protocol, username, secret, quota_bytes, used_bytes, limit_ip, expired_at,
                      status, created_at, updated_at, note, created_by, kind)
  SELECT protocol, username, secret, coalesce(quota, 0), coalesce(used, 0),
         min(coalesce(limit_ip, 0), 999999), e_time, status,
         CASE WHEN days BETWEEN 1 AND 36500 AND e_time - days * 86400 > 0
              THEN e_time - days * 86400 ELSE CAST(strftime('%s','now') AS INTEGER) END,
         CAST(strftime('%s','now') AS INTEGER), note, '',
         CASE WHEN kind = 'TRIAL' THEN 'TRIAL' ELSE 'NORMAL' END
    FROM pt_imp WHERE why = '' ORDER BY protocol, e_time;
INSERT INTO audit_log (actor, action, detail) VALUES ('restore', 'import', 'Potato backup');
DROP TABLE pt_imp;
COMMIT;
" | sqlite3 -bail -separator $'\x1f' "$db" 2>/dev/null) \
    || { err "Cannot read the Potato backup's accounts; nothing changed."; return 1; }
  if [[ -n "$skipped" ]]; then
    warn "Left out of the Potato backup:"
    while IFS=$'\x1f' read -r p x f; do
      printf '   %-7s %-32s %s\n' "${p^^}" "${x:0:32}" "$f"
    done <<<"$skipped"
  fi
  # The server row: its domain (reported if it is not this server's) and
  # its SlowDNS nameserver ('no' when unset).
  IFS=$'\x1f' read -r dom ns < <(sqlite3 -readonly -cmd 'PRAGMA trusted_schema=OFF' -separator $'\x1f' "$pdb" \
    "SELECT $(pt_txt domain), $(pt_txt ns) FROM servers LIMIT 1;" 2>/dev/null)
  [[ -n "$dom" && "$dom" != no ]] && printf '%s\n' "$dom" >"$out/etc/domain"
  [[ -f "$src/banner.com" ]] && cp -- "$src/banner.com" "$out/etc/banner"
  if [[ -f "$src/potatonc/slowdns/server.key" && -f "$src/potatonc/slowdns/server.pub" ]]; then
    mkdir -p "$out/etc/slowdns"
    cp -- "$src/potatonc/slowdns/server.key" "$src/potatonc/slowdns/server.pub" "$out/etc/slowdns/"
    [[ -n "$ns" && "$ns" != no ]] && printf '%s\n' "$ns" >"$out/etc/slowdns/nsdomain"
  fi
  for p in vmess vless trojan; do
    f="$src/potatonc/.routing${p}"
    [[ -f "$f" ]] && mkdir -p "$out/etc/xray/${p}" && cp -- "$f" "$out/etc/xray/${p}/routing"
  done
  return 0
}
# A download link (Backup prints one and puts it in the Telegram caption):
# the archive is fetched into the work directory, then restored like a
# file. Only http(s), at most 200 MB.
# fetch_link URL DIR: sets backup_file (in DIR) and from_where.
fetch_link() {
  local url="$1" dl="$2" name rc c
  if [[ ! "$url" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^[:space:]]*)?$ ]]; then
    err "Not a valid link."; exit 1
  fi
  name=${url%%[?#]*}; name=${name##*/}
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,128}\.(zip|enc)$ ]] || name="backup-download"
  mkdir -p "$dl"
  backup_file="${dl}/${name}"
  info "Downloading ${name} ..."
  fetch() {
    curl -fsSLgR --proto '=http,https' --proto-redir '=http,https' --max-redirs 5 \
         --connect-timeout 15 --max-time 600 --max-filesize 209715200 \
         -o "$backup_file" "$1"
  }
  fetch "$url"; rc=$?
  # A server without a trusted certificate: plain http only when the
  # operator says so (anyone on the way could see or swap the download).
  if (( rc == 35 || rc == 51 || rc == 60 )) && [[ "$url" =~ ^[Hh][Tt][Tt][Pp][Ss]:// ]]; then
    warn "The server's certificate is not trusted."
    flush_input; read -rp "Download over plain http:// instead? (y/N): " c
    if [[ "$c" =~ ^[Yy]$ ]]; then fetch "http://${url#*://}"; rc=$?; fi
  fi
  if (( rc != 0 )) || [[ ! -s "$backup_file" ]]; then
    case $rc in
      22) err "Download failed: the link is wrong or that backup was removed (HTTP error)." ;;
      63) err "Download failed: larger than 200 MB." ;;
      *)  err "Download failed (curl exit ${rc})." ;;
    esac
    exit 1
  fi
  ok "Downloaded $(( $(stat -c %s "$backup_file") / 1024 )) KB"
  from_where="from the link"
}

# open_archive DIR: backup_file opened (decrypted when it has a password)
# and extracted into DIR, checked; sets bk and src_label. Exits on any
# fault: nothing has changed yet.
open_archive() {
  local x="$1" opened pf entries dl_file
[[ -f "$backup_file" ]] || { err "Backup file not found: ${backup_file}"; exit 1; }
dl_file=$backup_file
src_label="backup of $(when_made "$backup_file") (${backup_file##*/}, ${from_where})"

# New backups are plain zips: used as they are, no password. An older
# encrypted one: the stored password only opens backups made on this
# server; one from another server (migration) has that server's password,
# so ask for it. An AES archive is decrypted to the plain zip inside it; a
# ZipCrypto zip is rewritten as a plain zip (zc_unwrap). The password
# never goes on a command line.
# Besides this server's password, those uninstall kept next to the
# backups (backup.pass.<date>, from before a reinstall) are tried.
mapfile -t KEPT_PASS < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'backup.pass.*' 2>/dev/null | sort -r)
if is_enc "$backup_file"; then
  opened=0
  for pf in "${AS_ETC}/backup.pass" "${KEPT_PASS[@]}"; do
    [[ -s "$pf" ]] && dec_archive "$backup_file" "${x}.inner.zip" "file:${pf}" && { opened=1; break; }
  done
  if (( ! opened )); then
    flush_input
    read -rsp "Backup password (shown in the Telegram caption): " PASSWORD; echo
    [[ -z "$PASSWORD" ]] && { err "Password cannot be empty."; exit 1; }
    if ! dec_archive "$backup_file" "${x}.inner.zip" "fd:3" 3<<<"$PASSWORD"; then
      err "Invalid archive or wrong password."; exit 1
    fi
  fi
  backup_file="${x}.inner.zip"
  rm -f -- "$dl_file"
  zip_room "$backup_file"
elif ! unzip -Z1 "$backup_file" &>/dev/null; then
  err "Not a backup archive, or the download is damaged."; exit 1
# (zip_room exits when the archive unpacks too big.)
elif zip_room "$backup_file" && ! zip_encrypted "$backup_file"; then
  # A plain zip: a backup without a password, used as it is.
  unzip -tqq "$backup_file" &>/dev/null || { err "The archive is damaged (CRC errors); nothing changed."; exit 1; }
else
  # An older backup with a ZipCrypto password.
  opened=0
  for pf in "${AS_ETC}/backup.pass" "${KEPT_PASS[@]}"; do
    [[ -s "$pf" ]] && zc_unwrap "$backup_file" "${x}.inner.zip" <"$pf" && { opened=1; break; }
  done
  # A Potato backup: its password is the same on every Potato server.
  if (( ! opened )); then
    for pf in "${POTATO_ZIP_PASS[@]}"; do
      zc_unwrap "$backup_file" "${x}.inner.zip" <<<"$pf" && { opened=1; break; }
    done
  fi
  if (( ! opened )); then
    flush_input
    read -rsp "Backup password (shown in the Telegram caption): " PASSWORD; echo
    [[ -z "$PASSWORD" ]] && { err "Password cannot be empty."; exit 1; }
    if ! zc_unwrap "$backup_file" "${x}.inner.zip" <<<"$PASSWORD"; then
      err "Invalid archive or wrong password."; exit 1
    fi
  fi
  backup_file="${x}.inner.zip"
  rm -f -- "$dl_file"
fi

# Nothing is extracted from an archive with absolute paths, ".." or links.
entries=$(unzip -Z1 "$backup_file" 2>/dev/null) || { err "Cannot list the archive."; exit 1; }
if grep -qE '(^/|(^|/)\.\.(/|$))' <<<"$entries"; then
  err "The archive has paths outside its own folder; refused."; exit 1
fi
if unzip -Z "$backup_file" 2>/dev/null | grep -q '^l'; then
  err "The archive contains symbolic links; refused."; exit 1
fi

if ! zip_extract "$backup_file" "$x"; then
  err "Extraction failed; nothing changed."; exit 1
fi
if [[ -n "$(find "$x" -type l -print -quit)" ]]; then
  err "The archive contains symbolic links; nothing changed."; exit 1
fi
  # The download and the zip taken out of it are not needed any more: with
  # up to MERGE_MAX backups, each kept until the end filled the disk.
  rm -f -- "$dl_file" "${x}.inner.zip"
  bk="$x"
}

# ---- Several backups merged ----
# The accounts of every backup go into one database. Where two backups
# have an account of the same protocol and name (ignoring case, as Xray
# compares names; SSH with its case, as Unix does), or two Xray/other
# accounts share a UUID/password, one is
# kept: the one in use (active or locked) over an expired one, then the
# later expiry, then the backup given first. Those left out are listed.
# The rest (SlowDNS, banner, routing identity, Telegram and API settings,
# OpenVPN keys) comes from the first backup that has it; SlowDNS, which
# can serve one key and nameserver only, is chosen when backups differ.
# SQLite attaches at most 10 databases at once: each backup is attached
# on its own. bnum[i] is the number backup i had in the list given (one
# without accounts was left out of bks/dbs).
merge_backups() {
  local out="$1" i db n=0 rows w p u s o f pick k
  rm -f "$out"
  ( AS_DB="$out"; db_init ) >/dev/null 2>&1
  [[ "$(sqlite3 -readonly "$out" "SELECT count(*) FROM accounts;" 2>/dev/null)" == "0" ]] \
    || { err "Cannot prepare a database for the merge."; return 1; }
  local cols="protocol, username, secret, quota_bytes, used_bytes, limit_ip, expired_at, status, created_at, updated_at, note, created_by, kind"
  sqlite3 -bail "$out" "CREATE TABLE merge_pool (src INTEGER, ${cols}, why TEXT NOT NULL DEFAULT '', by_src INTEGER, by_user TEXT);" \
    || return 1
  for i in "${!dbs[@]}"; do
    db=${dbs[$i]}; [[ -n "$db" ]] || continue
    # $db is in the mktemp work directory: no quote can be in its path.
    sqlite3 -bail "$out" "ATTACH '${db}' AS b;
INSERT INTO merge_pool (src, ${cols}) SELECT ${bnum[$i]}, ${cols} FROM b.accounts WHERE status != 'deleted';
DETACH b;" >/dev/null 2>&1 || { err "Cannot read backup #${bnum[$i]}'s accounts; nothing changed."; return 1; }
  done
  # Taken in order of preference (in use first, then the later expiry,
  # then the backup given first): an account is kept when no account kept
  # before it has its name or (other than SSH) its UUID/password. Fields
  # are split at \x1f, which check_db keeps out of every name and secret.
  local losers sql=""
  losers=$(sqlite3 -readonly -separator $'\x1f' "$out" "
SELECT rowid, src, protocol, username, secret FROM merge_pool
 ORDER BY (status IN ('active','suspended')) DESC, expired_at DESC, src, rowid;" \
    | awk -F $'\x1f' -v OFS=$'\x1f' '{
        n = $3 FS ($3 == "ssh" ? $4 : tolower($4)); x = $3 FS $5
        if (n in N) { print $1, "name", N[n], ""; next }
        if ($3 != "ssh" && (x in X)) { print $1, "secret", X[x], XU[x]; next }
        N[n] = $2; if ($3 != "ssh") { X[x] = $2; XU[x] = $4 }
      }') || { err "Cannot merge the backups; nothing changed."; return 1; }
  while IFS=$'\x1f' read -r p w o u; do
    [[ "$p" =~ ^[0-9]+$ && "$w" =~ ^(name|secret)$ && "$o" =~ ^[0-9]+$ && "$u" =~ ^[A-Za-z0-9_]*$ ]] || continue
    sql+="UPDATE merge_pool SET why='${w}', by_src=${o}, by_user='${u}' WHERE rowid=${p};"$'\n'
  done <<<"$losers"
  # The SQL on stdin, not as one argument: a line per account left out,
  # and some 1,700 of them (the same backup twice, big servers) were over
  # the kernel's limit for one argument ("Argument list too long"). Every
  # line starts with SQL, never a dot-command; names are checked above.
  rows=$(printf '%s' "
BEGIN;
${sql}
COMMIT;
SELECT upper(protocol), username, src, why, coalesce(by_src, ''), coalesce(by_user, '')
  FROM merge_pool WHERE why != '' AND status IN ('active','suspended') ORDER BY protocol, lower(username), src;
SELECT '#expired', count(*), '', '', '', '' FROM merge_pool WHERE why != '' AND status NOT IN ('active','suspended');
BEGIN;
INSERT INTO accounts (${cols}) SELECT ${cols} FROM merge_pool WHERE why = '' ORDER BY src, rowid;
INSERT INTO audit_log (actor, action, detail) VALUES ('restore', 'merge', '${#dbs[@]} backups');
COMMIT;
" | sqlite3 -bail -separator $'\x1f' "$out") || { err "Cannot merge the backups; nothing changed."; return 1; }
  if [[ -n "$rows" ]]; then
    # 50 backups with mostly the same customers left 1,700 of these lines
    # (a 155 KB log) and scrolled the merge summary away: the first 20 are
    # shown, the rest counted per protocol.
    local shown=0 total_rows=0 skip_show=20
    while IFS=$'\x1f' read -r p u s w o k; do
      if [[ "$p" == "#expired" ]]; then
        (( u > 0 )) && info "${u} expired account(s) left out the same way (another one has the name/UUID)."
        continue
      fi
      total_rows=$(( total_rows + 1 ))
      (( n++ == 0 )) && warn "Accounts in use left out of the merge (another backup has the same name or UUID):"
      (( shown < skip_show )) || continue
      shown=$(( shown + 1 ))
      if [[ "$w" == name ]]; then
        printf '   %-9s %-20s backup #%s: same name in backup #%s (kept)\n' "$p" "$u" "$s" "$o"
      else
        printf '   %-9s %-20s backup #%s: same UUID/password as %s in backup #%s (kept)\n' "$p" "$u" "$s" "$k" "$o"
      fi
    done <<<"$rows"
    if (( total_rows > shown )); then
      printf '   ... and %s more (kept from the earlier backup; see the accounts in the panel)\n' \
        "$(( total_rows - shown ))"
    fi
  fi

  # The other files: from the first backup that has each.
  local m="$work/merged"
  rm -rf "$m"; mkdir -p "$m/etc"
  for i in "${!bks[@]}"; do
    for f in banner domain bot.key bot-backup.key client.id bot.conf api-device.conf vpnauto-api xray openvpn proto/zivpn.conf; do
      [[ -e "${bks[$i]}/etc/$f" && ! -e "$m/etc/$f" ]] || continue
      # proto/: every backup has the folder (empty without ZiVPN): its
      # zivpn.conf comes from the first backup that has one.
      mkdir -p -- "$(dirname -- "$m/etc/$f")" && cp -a -- "${bks[$i]}/etc/$f" "$m/etc/$f"
    done
  done
  # ZiVPN keeps its settings (port, range) here: the first backup's
  # (proto/, above). The kept accounts of a backup whose setting differs
  # need new account details from this server; they are listed (nothing is
  # changed for them).
  local -a redo=()
  for i in "${!bks[@]}"; do
    [[ -e "${bks[$i]}/etc/proto/zivpn.conf" || -e "$m/etc/proto/zivpn.conf" ]] || continue
    cmp -s -- "${bks[$i]}/etc/proto/zivpn.conf" "$m/etc/proto/zivpn.conf" && continue
    mapfile -t -O "${#redo[@]}" redo < <(sqlite3 -readonly -separator ' ' "$out" "
SELECT upper(protocol), username, '(backup #${bnum[$i]})' FROM merge_pool
 WHERE src = ${bnum[$i]} AND why = '' AND protocol = 'zivpn' AND status IN ('active','suspended')
 ORDER BY username;" 2>/dev/null)
  done
  if (( ${#redo[@]} > 0 )); then
    warn "${#redo[@]} account(s) come from a backup whose ZiVPN settings (port, range) differ from the ones taken here:"
    warn "their customers need new account details from this server."
    for k in "${redo[@]:0:30}"; do printf '   %s\n' "$k"; done
    (( ${#redo[@]} > 30 )) && echo "   ... and $(( ${#redo[@]} - 30 )) more"
  fi
  sqlite3 "$out" "DROP TABLE merge_pool; VACUUM;" >/dev/null 2>&1
  check_db "$out" || return 1
  # SlowDNS: every backup's key and nameserver differ by server; one is
  # served here. A choice only when there is more than one.
  local -a sd=()
  for i in "${!bks[@]}"; do
    [[ -f "${bks[$i]}/etc/slowdns/server.key" && -f "${bks[$i]}/etc/slowdns/server.pub" ]] && sd+=("$i")
  done
  pick=""
  if (( ${#sd[@]} == 1 )); then
    pick=${sd[0]}
  elif (( ${#sd[@]} > 1 )); then
    echo ""
    info "SlowDNS: this server can serve one key and nameserver. In the backups:"
    for i in "${sd[@]}"; do
      printf '   %2s) %-40s PUB %s\n' "${bnum[$i]}" \
        "$(tr -d '[:space:]' <"${bks[$i]}/etc/slowdns/nsdomain" 2>/dev/null | tr -cd 'A-Za-z0-9.-' | head -c 40 || true)" \
        "$(tr -d '[:space:]' <"${bks[$i]}/etc/slowdns/server.pub" | tr -cd '0-9a-f' | head -c 16)..."
    done
    flush_input
    read -rp "Take the SlowDNS of backup number (Enter = keep this server's): " k
    for i in "${sd[@]}"; do
      [[ "$k" == "${bnum[$i]}" ]] && pick=$i
    done
    [[ -n "$pick" ]] || info "This server's SlowDNS is kept."

  fi
  [[ -n "$pick" ]] && cp -a -- "${bks[$pick]}/etc/slowdns" "$m/etc/slowdns"
  bk="$m"
  return 0
}

# Each backup: fetched, opened, a Potato one converted, its accounts
# checked (clean_db). Any fault stops the restore before anything changes.
bks=() dbs=() labels=() bnum=() BK_DOMAINS=()
BAD=()
n_src=${#links[@]}; (( n_src == 0 )) && n_src=1
for (( i = 0; i < n_src; i++ )); do
  (( n_src > 1 )) && { echo ""; info "Backup #$(( i + 1 )) of ${n_src}"; }
  # One bad archive among many must not throw away the whole merge: with a
  # link list of 20 or 50, a single damaged file (or a link whose server is
  # gone) stopped every other one, and the operator lost the merge. A
  # single backup still stops on any fault: there is nothing else to fall
  # back on.
  if (( n_src > 1 )); then
    # The functions below end the run with err/exit; a subshell keeps that
    # to one backup, and their reason is collected for the summary. bk and
    # src_label are set inside it, so they come back through a state file.
    if ! ( set -E; trap 'exit 1' ERR
           (( ${#links[@]} > 0 )) && fetch_link "${links[$i]}" "$work/dl$i"
           open_archive "$work/x$i"
           { printf '%s\n' "$bk"; printf '%s\n' "$src_label"; } >"$work/state$i" ) \
         >"$work/open$i.log" 2>&1; then
      why=$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$work/open$i.log" 2>/dev/null \
            | grep -aoE '\[(ERROR|WARN)\].*' | tail -1 | sed 's/^\[[A-Z]*\] *//')
      why="${why:-the archive could not be opened}"
      warn "Backup #$(( i + 1 )) skipped: ${why}"
      BAD+=("#$(( i + 1 )) ${why}")
      rm -rf -- "$work/x$i" "$work/dl$i" "$work/open$i.log" "$work/state$i"
      continue
    fi
    { IFS= read -r bk; IFS= read -r src_label; } <"$work/state$i" || {
      warn "Backup #$(( i + 1 )) skipped: unreadable after opening."
      BAD+=("#$(( i + 1 )) unreadable")
      rm -rf -- "$work/x$i" "$work/state$i"; continue; }
    rm -f -- "$work/open$i.log" "$work/state$i"
    ok "  opened: ${src_label}"
  else
    (( ${#links[@]} > 0 )) && fetch_link "${links[$i]}" "$work/dl$i"
    open_archive "$work/x$i"
  fi
  if [[ ! -f "$bk/etc/ssh.db" && -f "$bk/backup/potatonc/potato.db" ]]; then
    info "This is a Potato backup: its accounts are taken over."
    if (( n_src > 1 )); then
      potato_convert "$bk/backup" "$work/pt$i" || {
        warn "Backup #$(( i + 1 )) skipped: its Potato database could not be read."
        BAD+=("#$(( i + 1 )) Potato database unreadable")
        rm -rf -- "$work/x$i"; continue; }
    else
      potato_convert "$bk/backup" "$work/pt$i" || exit 1
    fi
    bk="$work/pt$i"; FROM_POTATO=1
    src_label="Potato ${src_label}"
  elif [[ ! -f "$bk/etc/ssh.db" && -f "$bk/backup/passwd" ]]; then
    err "This is an old Potato backup (no potato.db): it cannot be restored here."; exit 1
  fi
  db=""
  if [[ -f "$bk/etc/ssh.db" ]]; then
    db="$work/clean$i.db"
    if (( n_src > 1 )); then
      # Both streams: clean_db's reason comes through err() on stderr, and
      # its sqlite3 messages too; neither may reach this run's output.
      if ! clean_db "$bk/etc/ssh.db" "$db" >"$work/clean$i.err" 2>&1; then
        why=$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$work/clean$i.err" 2>/dev/null \
              | grep -aoE '\[(ERROR|WARN)\].*' | tail -1 | sed 's/^\[[A-Z]*\] *//')
        warn "Backup #$(( i + 1 )) skipped: ${why:-its account database is unusable}"
        BAD+=("#$(( i + 1 )) ${why:-account database unusable}")
        rm -rf -- "$work/x$i" "$work/clean$i.err"
        continue
      fi
      rm -f -- "$work/clean$i.err"
    else
      clean_db "$bk/etc/ssh.db" "$db" || exit 1
    fi
    (( n_src > 1 )) && info "  ${src_label}: $(db_summary "$db" || echo "unreadable")"
  elif (( n_src > 1 )); then
    # In a merge, a zip without an account database (a wrong link, some
    # other zip) is left out, its files too: it would give no accounts,
    # yet its bot token or keys could be "the first backup that has it".
    warn "Backup #$(( i + 1 )) holds no account database: left out of the merge."
    rm -rf -- "$work/x$i" "$work/pt$i"
    continue
  fi
  # Its domain and extra domains: offered as extra domains at the end.
  while IFS= read -r d; do
    d=$(tr -d '[:space:]' <<<"${d,,}")
    valid_domain "$d" && [[ " ${BK_DOMAINS[*]} " != *" ${d} "* ]] && BK_DOMAINS+=("$d")
  done < <(cat "$bk/etc/domain" "$bk/etc/extra-domains" 2>/dev/null | head -n 200)
  bks+=("$bk"); dbs+=("$db"); labels+=("$src_label"); bnum+=("$(( i + 1 ))")
done
# One backup: restored as it is (db_new stays "" for one without accounts:
# its settings only, the live database untouched). Several: merged, each
# one with accounts (those without were left out above); none left is
# refused, never an empty database over the live one.
db_new=""
if (( ${#bks[@]} == 0 )); then
  err "None of these backups holds an account database; nothing changed."; exit 1
elif (( ${#bks[@]} == 1 )); then
  bk=${bks[0]}; db_new=${dbs[0]}; src_label=${labels[0]}
else
  echo ""
  info "Merging ${#bks[@]} backups ..."
  if (( ${#BAD[@]} > 0 )); then
    warn "${#BAD[@]} backup(s) skipped, not part of this merge:"
    printf '   %s\n' "${BAD[@]}"
  fi
  db_new="$work/merged.db"
  merge_backups "$db_new" || exit 1
  src_label="${#bks[@]} backups merged"
fi

# What the restore would change, shown before anything changes. An old
# backup has none of the accounts made since: restoring one replaced the
# database, and every newer customer was gone without a word. Those
# accounts (in use now, not in use in the backup), and those renewed
# since (a later expiry now: the backup's date may be past already), are
# listed and kept as they are now unless the operator says no. Names are
# compared without case, as Xray compares its users. KEEP_NEW starts at 1:
# with nothing listed now, an account the website makes or renews while
# the operator answers the questions below must still be kept (the merge
# below finds nothing to do when there is none).
# same_name A B: SQL true when rows A and B (same protocol) name one
# account: SSH names with their case (Unix has two users budi and Budi),
# the others without, as Xray and the panel compare them.
same_name() {
  printf "(CASE WHEN %s.protocol = 'ssh' THEN %s.username = %s.username ELSE lower(%s.username) = lower(%s.username) END)" \
    "$1" "$1" "$2" "$1" "$2"
}
KEEP_NEW=1
echo ""
info "Restore from : ${src_label}"
if [[ -n "$db_new" ]]; then
  info "In the backup: $(db_summary "$db_new" || echo "unreadable")"
  info "Now          : $(db_summary "$AS_DB" || echo "no account database")"
  lost=()
  if [[ -s "$AS_DB" ]]; then
    # $db_new is in the mktemp work directory: no quote can be in its path.
    mapfile -t lost < <(sqlite3 -readonly -cmd ".timeout 8000" -separator ' ' "$AS_DB" "
ATTACH '${db_new}' AS bk;
SELECT upper(a.protocol), a.username FROM main.accounts a
 WHERE a.status IN ('active','suspended')
   AND NOT EXISTS (SELECT 1 FROM bk.accounts b WHERE b.protocol = a.protocol
                   AND $(same_name b a) AND b.status IN ('active','suspended'))
UNION ALL
SELECT upper(a.protocol), a.username || ' (renewed since)' FROM main.accounts a
  JOIN bk.accounts b ON b.protocol = a.protocol AND $(same_name b a)
 WHERE a.status IN ('active','suspended') AND b.status IN ('active','suspended')
   AND a.expired_at > b.expired_at
UNION ALL
SELECT upper(a.protocol), a.username || ' (password/UUID changed since)' FROM main.accounts a
  JOIN bk.accounts b ON b.protocol = a.protocol AND $(same_name b a)
 WHERE a.status IN ('active','suspended') AND b.status IN ('active','suspended')
   AND a.expired_at <= b.expired_at AND a.secret != b.secret
 ORDER BY 1, 2;" 2>/dev/null)
  fi
  if (( ${#lost[@]} > 0 )); then
    warn "${#lost[@]} account(s) in use now are not in this backup as they are now (made after it, deleted in it, or renewed since):"
    for l in "${lost[@]:0:20}"; do printf '   %-7s %s\n' "${l%% *}" "${l#* }"; done
    (( ${#lost[@]} > 20 )) && echo "   ... and $(( ${#lost[@]} - 20 )) more"
    flush_input; read -rp "Keep these accounts? (Y/n): " c
    if [[ "$c" =~ ^[Nn]$ ]]; then
      KEEP_NEW=0; warn "They will be removed."
    else
      info "They are kept, with their passwords and expiry."
    fi
  fi
  # The other way round: deleted, expired or locked here since the backup,
  # in use in it. They come back as the backup has them (the Unix user is
  # made again, the lock lifted), so they are listed before "Continue?".
  back=()
  if [[ -s "$AS_DB" ]]; then
    mapfile -t back < <(sqlite3 -readonly -cmd ".timeout 8000" -separator ' ' "$AS_DB" "
ATTACH '${db_new}' AS bk;
SELECT upper(a.protocol), a.username || ' (' || CASE a.status WHEN 'suspended' THEN 'locked' ELSE a.status END || ' now)'
  FROM main.accounts a
  JOIN bk.accounts b ON b.protocol = a.protocol AND $(same_name b a)
 WHERE b.status = 'active'
   AND (a.status IN ('deleted','expired')
        OR (a.status = 'suspended' AND a.expired_at <= b.expired_at AND a.secret = b.secret))
   AND NOT EXISTS (SELECT 1 FROM main.accounts n WHERE n.protocol = a.protocol
                   AND $(same_name n a) AND n.status IN ('active','suspended')
                   AND n.id != a.id)
 ORDER BY 1, 2;" 2>/dev/null)
  fi
  if (( ${#back[@]} > 0 )); then
    warn "${#back[@]} account(s) deleted, expired or locked here since this backup come back active:"
    for l in "${back[@]:0:20}"; do printf '   %-7s %s\n' "${l%% *}" "${l#* }"; done
    (( ${#back[@]} > 20 )) && echo "   ... and $(( ${#back[@]} - 20 )) more"
  fi
fi
# SlowDNS: a client needs the key pair and the nameserver together. The
# backup's key alone, on this server's nameserver, matched no client:
# neither the backup's (wrong nameserver) nor this server's (wrong key),
# and every SlowDNS customer of this server lost its connection without a
# word. Both are shown first; the backup's pair replaces this server's
# only when the operator agrees. Same key: this server's nameserver stays.
# Backups made before 2026-12-07 17:50 hold no nameserver.
SD_DIR=/usr/sbin/vpnauto/slowdns
sd_ns_now() { grep -E '^NSDOMAIN=' "$SD_DIR/slowdns.conf" 2>/dev/null | head -1 | cut -d= -f2-; }
SD_TAKE=0; sd_bk_sk=""; sd_bk_sp=""; sd_bk_ns=""
if [[ -d "$SD_DIR" && -f "$bk/etc/slowdns/server.key" && -f "$bk/etc/slowdns/server.pub" ]]; then
  sd_bk_sk=$(tr -d '[:space:]' <"$bk/etc/slowdns/server.key")
  sd_bk_sp=$(tr -d '[:space:]' <"$bk/etc/slowdns/server.pub")
  [[ -f "$bk/etc/slowdns/nsdomain" ]] && sd_bk_ns=$(tr -d '[:space:]' <"$bk/etc/slowdns/nsdomain")
  if [[ -n "$sd_bk_ns" ]] && ! valid_domain "$sd_bk_ns"; then
    warn "Ignoring the backup's SlowDNS nameserver: not a domain name."; sd_bk_ns=""
  fi
  if [[ ! "$sd_bk_sk" =~ ^[0-9a-f]{64}$ || ! "$sd_bk_sp" =~ ^[0-9a-f]{64}$ ]]; then
    warn "Ignoring the backup's SlowDNS keys: wrong format."
  elif [[ "$sd_bk_sk" != "$(tr -d '[:space:]' 2>/dev/null <"$SD_DIR/server.key")" ||
          "$sd_bk_sp" != "$(tr -d '[:space:]' 2>/dev/null <"$SD_DIR/server.pub")" ]]; then
    sd_cur_sp=$(tr -d '[:space:]' 2>/dev/null <"$SD_DIR/server.pub")
    info "SlowDNS in the backup: NameServer ${sd_bk_ns:-(not in this backup)}"
    info "                       PUB Key ${sd_bk_sp}"
    info "SlowDNS now          : NameServer $(sd_ns_now)"
    info "                       PUB Key ${sd_cur_sp:-(none)}"
    if [[ -n "$sd_cur_sp" && -z "$sd_bk_ns" ]]; then
      # A backup made before 2026-12-07 17:50 has the key only: on this
      # server's nameserver it matches no client (neither this server's nor
      # the old server's), so Enter keeps this server's SlowDNS.
      warn "This backup holds no SlowDNS nameserver: its key alone works with no client here."
      warn "Take it only to move another server here, then set that server's nameserver."
      flush_input; read -rp "Use the backup's SlowDNS key anyway? (y/N): " c
      if [[ "$c" =~ ^[Yy]$ ]]; then SD_TAKE=1; else info "This server's SlowDNS is kept."; fi
    elif [[ -n "$sd_cur_sp" ]]; then
      warn "With the backup's SlowDNS, customers set up with the one now must change their app config."
      flush_input; read -rp "Use the backup's SlowDNS? (Y/n): " c
      if [[ "$c" =~ ^[Nn]$ ]]; then info "This server's SlowDNS is kept."; else SD_TAKE=1; fi
    else
      SD_TAKE=1
    fi
  fi
fi
# OpenVPN the same way: the backup's CA and tls-auth key replace this
# server's only when the operator agrees. They cut every OpenVPN customer
# connected now, and each .ovpn this server gave out stops working.
OV_TAKE=0
if [[ -d /etc/openvpn/server && -f "$bk/etc/openvpn/ca.crt" ]]; then
  if [[ ! -f /etc/openvpn/server/ca.crt ]]; then
    OV_TAKE=1
  elif ! cmp -s "$bk/etc/openvpn/ca.crt" /etc/openvpn/server/ca.crt \
       || ! cmp -s "$bk/etc/openvpn/ta.key" /etc/openvpn/server/ta.key; then
    ov_fp() { openssl x509 -noout -fingerprint -sha256 -in "$1" 2>/dev/null | cut -d= -f2; }
    info "OpenVPN CA in the backup: $(ov_fp "$bk/etc/openvpn/ca.crt")"
    info "OpenVPN CA now          : $(ov_fp /etc/openvpn/server/ca.crt)"
    warn "With the backup's OpenVPN keys, the OpenVPN customers connected now are cut off"
    warn "and the .ovpn files this server gave out stop working (the backup's work again)."
    flush_input; read -rp "Use the backup's OpenVPN keys? (Y/n): " c
    if [[ "$c" =~ ^[Nn]$ ]]; then info "This server's OpenVPN keys are kept."; else OV_TAKE=1; fi
  else
    OV_TAKE=1
  fi
fi
# SSH banner (/etc/issue.net, FEATURES 18; backups since 2026-12-08). Taken
# only if Dropbear can start with it: Dropbear exits on a banner over 2000
# bytes (menu-banner's BANNER_MAX), which left every Dropbear/WS/TLS/SlowDNS
# port down.
BN_TAKE=0
if [[ -f "$bk/etc/banner" ]]; then
  bn_n=$(wc -c <"$bk/etc/banner")
  if (( bn_n == 0 || bn_n > 2000 )) || (( $(tr -cd '\000' <"$bk/etc/banner" | wc -c) > 0 )); then
    warn "Ignoring the backup's SSH banner: empty, over 2000 bytes, or not text."
  elif ! cmp -s "$bk/etc/banner" /etc/issue.net; then
    if [[ -s /etc/issue.net ]]; then
      flush_input; read -rp "Use the backup's SSH banner (${bn_n} bytes) instead of this server's? (Y/n): " c
      if [[ "$c" =~ ^[Nn]$ ]]; then info "This server's banner is kept."; else BN_TAKE=1; fi
    else
      BN_TAKE=1
    fi
  fi
fi
# What restore_data will take, told from what the backup (or the merge)
# really holds and the answers above: a merge with a Potato backup takes
# our backups' bot, API token and OpenVPN keys too, and a Potato backup
# brings Xray routing identities.
rs_take=() rs_keep=()
[[ -n "$db_new" ]] && rs_take+=("the account database")
if [[ -n "$(find "$bk/etc" -maxdepth 1 \( -name bot.key -o -name bot-backup.key -o -name client.id -o -name bot.conf \) -print -quit 2>/dev/null)" ]]; then
  rs_take+=("Telegram bot settings")
else
  rs_keep+=("Telegram bot")
fi
if [[ -f "$bk/etc/vpnauto-api/token" || -f "$bk/etc/api-device.conf" ]]; then
  rs_take+=("website API token/settings")
else
  rs_keep+=("API token")
fi
if xr_installed && [[ -n "$(find "$bk/etc/xray" -mindepth 2 -maxdepth 2 \( -name outbounds.json -o -name rules.json -o -name routing \) -print -quit 2>/dev/null)" ]]; then
  rs_take+=("Xray routing")
else
  rs_keep+=("Xray routing")
fi
if (( OV_TAKE )) && { ! cmp -s "$bk/etc/openvpn/ca.crt" /etc/openvpn/server/ca.crt \
                      || ! cmp -s "$bk/etc/openvpn/ta.key" /etc/openvpn/server/ta.key; }; then
  rs_take+=("OpenVPN keys")
else
  rs_keep+=("OpenVPN keys")
fi
if (( SD_TAKE )); then rs_take+=("SlowDNS"); else rs_keep+=("SlowDNS"); fi
(( BN_TAKE )) && rs_take+=("SSH banner")
[[ -f "$bk/etc/proto/zivpn.conf" ]] && rs_take+=("ZiVPN settings")
rs_join() { local IFS=,; printf '%s' "$*" | sed 's/,/, /g'; }
if (( ${#rs_take[@]} > 0 )); then
  warn "This replaces with the backup's: $(rs_join "${rs_take[@]}")."
fi
(( ${#rs_keep[@]} > 0 )) && info "This server keeps its own: $(rs_join "${rs_keep[@]}")."
flush_input; read -rp "Continue? (y/N): " c
[[ "$c" =~ ^[Yy]$ ]] || { info "Restore cancelled; nothing changed."; exit 0; }

# Recreate the accounts in use. Only customer-style users are touched: an
# existing local user with that name but another shell, or outside the
# normal uid range (nobody is 65534), is left alone. A suspended account
# (Lock, Limit IP or quota) gets its user too, with the password locked:
# without one, lifting the lock later left an "active" account nobody
# could log in to.
recreate_accounts() {
  local nologin u p e st shadow n=0 l=0
  nologin=$(ensure_nologin_shell); [[ -z "$nologin" ]] && nologin=/usr/sbin/nologin
  while IFS=$'\x1f' read -r u p e st; do
    [[ -z "$u" ]] && continue
    valid_username "$u" || { warn "Skipping invalid username '$u'."; continue; }
    acc_reserved_name "$u" && { warn "Skipping '$u': the name is reserved for the system."; continue; }
    shadow=$(acc_shadow_date "$e") || { warn "Skipping '$u': bad expiry."; continue; }
    if id "$u" &>/dev/null; then
      # The same rule as clean_db and acc_set_password (nologin or false).
      if ! acc_is_customer_user "$u"; then
        warn "Skipping '$u': a local user with that name is not a customer account."; continue
      fi
      chage -E "$shadow" "$u" 2>/dev/null
    else
      useradd -e "$shadow" -M -N -s "$nologin" "$u" || { warn "useradd failed for '$u'."; continue; }
    fi
    acc_set_password "$u" "$p" || { warn "chpasswd failed for '$u'."; continue; }
    if [[ "$st" == suspended ]]; then
      usermod -L "$u" >/dev/null 2>&1 || warn "Could not lock '$u'."
      l=$(( l + 1 ))
    else
      n=$(( n + 1 ))
    fi
  done < <(db_query "SELECT username, secret, expired_at, status FROM accounts
                     WHERE protocol='ssh' AND status IN ('active','suspended');" $'\x1f')
  if (( l > 0 )); then ok "${n} SSH account(s) active, ${l} locked."; else ok "${n} SSH account(s) active."; fi
}

# Put the server's CA and ta.key (as they are on disk now) between <ca> and
# <tls-auth> in an OpenVPN client profile; the rest stays as it is.
ovpn_profile_keys() {
  local f="$1" tmp
  [[ -f "$f" ]] || return 0
  grep -qx '<ca>' "$f" && grep -qx '<tls-auth>' "$f" || return 1
  tmp=$(mktemp "${f}.XXXXXX") || return 1
  if awk -v ca=/etc/openvpn/server/ca.crt -v ta=/etc/openvpn/server/ta.key '
       /^<ca>$/        { print; while ((getline l < ca) > 0) print l; skip = 1; next }
       /^<\/ca>$/      { skip = 0; print; next }
       /^<tls-auth>$/  { print; while ((getline l < ta) > 0) print l; skip = 1; next }
       /^<\/tls-auth>$/ { skip = 0; print; next }
       !skip' "$f" >"$tmp" && [[ -s "$tmp" ]]; then
    chmod 644 "$tmp"; mv -f "$tmp" "$f"
  else
    rm -f "$tmp"; return 1
  fi
}

# Include ZIVPN to SSH (INCLUDE_SSH=on in zivpn.conf): an SSH username is a
# ZiVPN password too, so it may not be a ZiVPN account's password (the
# panel refuses it: acc_zivpn_clash, zivpn-setup include-ssh). A restore
# could bring both (a merge, or an account kept above): two customers then
# shared one ZiVPN login, and the one that expired went on through the
# other's. When the switch is on after the restore (the backup's
# zivpn.conf, else this server's), the clashes in DB are found as
# zivpn-setup does; of each pair, the one in use, else the later expiry,
# else the SSH account is kept, as the merge decides; the other is not
# restored (deleted) and listed.
zivpn_clash() {
  local db="$1" conf="${AS_ETC}/zivpn.conf" losers sql="" ids="" r names
  [[ -f "$bk/etc/proto/zivpn.conf" ]] && conf="$bk/etc/proto/zivpn.conf"
  grep -qx 'INCLUDE_SSH=on' "$conf" 2>/dev/null || return 0
  losers=$(sqlite3 -readonly -separator $'\x1f' "$db" "
SELECT a.rowid, a.protocol, lower(CASE WHEN a.protocol = 'ssh' THEN a.username ELSE a.secret END)
  FROM accounts a WHERE a.status != 'deleted'
   AND ((a.protocol = 'ssh' AND EXISTS (SELECT 1 FROM accounts z WHERE z.protocol = 'zivpn'
          AND z.status != 'deleted' AND lower(z.secret) = lower(a.username)))
     OR (a.protocol = 'zivpn' AND EXISTS (SELECT 1 FROM accounts s WHERE s.protocol = 'ssh'
          AND s.status != 'deleted' AND lower(a.secret) = lower(s.username))))
 ORDER BY (a.status IN ('active','suspended')) DESC, a.expired_at DESC, (a.protocol = 'ssh') DESC, a.rowid;" \
    | awk -F $'\x1f' '{
        o = ($2 == "ssh" ? "zivpn" : "ssh")
        if ((o FS $3) in K) { print $1; next }
        K[$2 FS $3] = 1
      }') || { err "Cannot check the ZiVPN passwords; nothing changed."; return 1; }
  [[ -n "$losers" ]] || return 0
  while IFS= read -r r; do
    [[ "$r" =~ ^[0-9]+$ ]] || continue
    sql+="UPDATE accounts SET status = 'deleted' WHERE rowid = ${r};"$'\n'; ids+="${ids:+,}${r}"
  done <<<"$losers"
  [[ -n "$ids" ]] || return 0
  # On stdin (any number of lines; each starts with SQL).
  names=$(printf '%s' "BEGIN;
${sql}COMMIT;
SELECT upper(protocol) || ' ' || username FROM accounts WHERE rowid IN (${ids}) ORDER BY 1;
" | sqlite3 -bail "$db" 2>/dev/null) || { err "Cannot check the ZiVPN passwords; nothing changed."; return 1; }
  warn "Include ZIVPN to SSH is on: an SSH username was also a ZiVPN password. Not restored:"
  sed 's/^/   /' <<<"$names"
}

restore_data() {
  info "Restoring data..."
  mkdir -p "$AS_ETC"; chmod 700 "$AS_ETC"
  if [[ -n "$db_new" ]]; then
    # The database being replaced is kept, in case the wrong archive was
    # picked: accounts made since that backup would be lost otherwise.
    local pre="" old
    if [[ -f "$AS_DB" ]]; then
      pre="${BACKUP_DIR}/pre-restore-$(date +%Y%m%d-%H%M%S).db"
      mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
      if sqlite3 -cmd ".timeout 8000" "$AS_DB" ".backup '${pre}'" 2>/dev/null; then
        chmod 600 "$pre"; info "The current database is kept as ${pre}"
      else
        err "Cannot copy the current database first; nothing changed."; return 1
      fi
      # Only the newest $PRE_KEEP are kept.
      find "$BACKUP_DIR" -maxdepth 1 -type f -name 'pre-restore-*.db' -printf '%T@ %p\n' \
        | sort -rn | tail -n +$(( PRE_KEEP + 1 )) | cut -d' ' -f2- \
        | while IFS= read -r old; do rm -f -- "$old" "${old}-wal" "${old}-shm"; done
    fi
    # The accounts listed above, taken from the copy just made (so one made
    # since the list was shown is kept too): an account the backup has only
    # as deleted or expired, or with an earlier expiry, is replaced by the
    # one in use now. An Xray account whose UUID/password a backup account
    # already uses is not added (Xray refuses duplicates), even an expired
    # one: recovered or renewed, it took the UUID back and Xray dropped the
    # account kept here, which the panel still showed as active. Checked
    # again like the backup's own rows.
    if (( KEEP_NEW )) && [[ -n "$pre" ]]; then
      cp -- "$pre" "$work/cur.db" || { err "Cannot read ${pre}; nothing changed."; return 1; }
      if ! sqlite3 -bail -cmd ".timeout 8000" "$db_new" "
ATTACH '${work}/cur.db' AS cur;
BEGIN;
DELETE FROM main.accounts
 WHERE EXISTS (SELECT 1 FROM cur.accounts c WHERE c.protocol = main.accounts.protocol
               AND $(same_name c main.accounts)
               AND c.status IN ('active','suspended')
               AND (main.accounts.status NOT IN ('active','suspended')
                    OR c.expired_at > main.accounts.expired_at
                    OR c.secret != main.accounts.secret)
               AND (c.protocol = 'ssh'
                    OR NOT EXISTS (SELECT 1 FROM main.accounts o WHERE o.protocol = c.protocol
                                   AND o.secret = c.secret AND o.status != 'deleted'
                                   AND NOT $(same_name o c))));
INSERT INTO main.accounts (protocol, username, secret, quota_bytes, used_bytes,
                           limit_ip, expired_at, status, created_at, updated_at, note, created_by, kind)
  SELECT protocol, username, secret, quota_bytes, used_bytes,
         limit_ip, expired_at, status, created_at, updated_at, note, created_by, kind FROM cur.accounts c
  WHERE c.status IN ('active','suspended') AND c.protocol IN (${AS_PROTOCOLS_SQL})
    AND NOT EXISTS (SELECT 1 FROM main.accounts b WHERE b.protocol = c.protocol
                    AND $(same_name b c))
    AND NOT EXISTS (SELECT 1 FROM main.accounts b WHERE c.protocol != 'ssh'
                    AND b.protocol = c.protocol AND b.secret = c.secret
                    AND b.status != 'deleted');
COMMIT;
DETACH cur;" >/dev/null 2>&1 || ! check_db "$db_new"; then
        err "Cannot keep the newer accounts; nothing changed."; return 1
      fi
      local clash
      clash=$(sqlite3 -readonly "$db_new" "
ATTACH '${work}/cur.db' AS cur;
SELECT group_concat(c.username, ' ') FROM cur.accounts c
 WHERE c.status IN ('active','suspended') AND c.protocol != 'ssh'
   AND NOT EXISTS (SELECT 1 FROM main.accounts b WHERE b.protocol = c.protocol
                   AND $(same_name b c) AND b.secret = c.secret);" 2>/dev/null)
      [[ -n "$clash" ]] && warn "Not kept as they are now (their UUID/password is another account's in the backup): ${clash}"
    fi
    zivpn_clash "$db_new" || return 1
    # .restore writes through SQLite, so the live WAL files stay consistent
    # (copying over ssh.db while ssh.db-wal exists could corrupt it).
    if ! sqlite3 -cmd ".timeout 8000" "$AS_DB" ".restore '${db_new}'" 2>/dev/null; then
      err "Database restore failed."; return 1
    fi
    ok "database restored"
  fi
  local v cur
  # Only this server's domain has a certificate here (HAProxy, renewals):
  # another one is reported, not switched to.
  if [[ -f "$bk/etc/domain" ]]; then
    v=$(tr -d '[:space:]' <"$bk/etc/domain"); cur=$(tr -d '[:space:]' 2>/dev/null <"$AS_DOMAIN_FILE")
    if ! valid_domain "$v"; then
      warn "Ignoring the backup's domain: not a domain name."
    elif [[ -z "$cur" ]]; then
      printf '%s\n' "$v" >"$AS_DOMAIN_FILE"
    elif [[ "$v" != "$cur" ]]; then
      warn "The backup's domain is ${v}; this server keeps ${cur}."
      warn "To move to ${v}: point its DNS here, then FEATURES -> 17 Change Domain VPS (issues the certificate)."
    fi
  fi
  if [[ -f "$bk/etc/bot.key" ]]; then
    v=$(tr -d '[:space:]' <"$bk/etc/bot.key")
    if [[ "$v" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then printf '%s' "$v" >"$AS_BOTKEY"; chmod 600 "$AS_BOTKEY"
    else warn "Ignoring the backup's Telegram token: wrong format."; fi
  fi
  if [[ -f "$bk/etc/bot-backup.key" ]]; then
    v=$(tr -d '[:space:]' <"$bk/etc/bot-backup.key")
    if [[ "$v" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then ( umask 077; printf '%s\n' "$v" >"${AS_ETC}/bot-backup.key" )
    else warn "Ignoring the backup's backup-bot token: wrong format."; fi
  fi
  if [[ -f "$bk/etc/client.id" ]]; then
    v=$(tr -d '[:space:]' <"$bk/etc/client.id")
    if [[ "$v" =~ ^-?[0-9]+$ ]]; then printf '%s' "$v" >"$AS_CHATID"; chmod 600 "$AS_CHATID"
    else warn "Ignoring the backup's Telegram chat id: wrong format."; fi
  fi
  # SETUP BOT's switches/intervals and the API's device presets (backups
  # since 2026-12-08): known KEY=VALUE lines only, then the bot timers made
  # to match.
  if [[ -f "$bk/etc/bot.conf" ]]; then
    if grep -E '^(NOTIF|BACKUP)=(on|off)$|^(NOTIF|BACKUP)_TIME=[0-9]{1,5}[mMhH]$' "$bk/etc/bot.conf" >"${AS_ETC}/bot.conf.tmp" \
       && mv -f "${AS_ETC}/bot.conf.tmp" "${AS_ETC}/bot.conf"; then
      [[ -x /usr/sbin/bot-notify ]] && /usr/sbin/bot-notify apply >/dev/null 2>&1
    fi
    rm -f "${AS_ETC}/bot.conf.tmp"
  fi
  if [[ -f "$bk/etc/api-device.conf" ]]; then
    grep -E '^(PONSEL|STB)_(LIMIT_IP|QUOTA)=[0-9]{1,6}$|^TRIAL_TIME=[0-9]{1,6}$' "$bk/etc/api-device.conf" \
      >"${AS_ETC}/api-device.conf.tmp" && mv -f "${AS_ETC}/api-device.conf.tmp" "${AS_ETC}/api-device.conf"
    rm -f "${AS_ETC}/api-device.conf.tmp"
  fi
  # Website API token (api-setup). An older backup's allowed IPs
  # (etc/vpnauto-api/allow) are ignored: the API checks the token only.
  if [[ -f "$bk/etc/vpnauto-api/token" ]]; then
    v=$(tr -d '[:space:]' <"$bk/etc/vpnauto-api/token")
    if [[ "$v" =~ ^[A-Za-z0-9_]{16,128}$ ]]; then
      install -d -m 0750 /etc/vpnauto-api
      ( umask 077; printf '%s\n' "$v" >/etc/vpnauto-api/token )
      # Installed: set the owners and the token hash, restart the API.
      [[ -x /usr/sbin/api-setup ]] && /usr/sbin/api-setup refresh >/dev/null 2>&1
      ok "Website API token restored"
    else
      warn "Ignoring the backup's API token: wrong format."
    fi
  fi
  # SlowDNS key pair and nameserver together (SD_TAKE, chosen before the
  # restore began), then one restart.
  if (( SD_TAKE )); then
    local sd_was_up=0 sd_back=0 tmp f
    systemctl is-active --quiet slowdns && sd_was_up=1
    # This server's key pair and config, put back if SlowDNS does not stay
    # up with the backup's (as SlowDNS's own menu does).
    mkdir -p "$work/sd-old"
    for f in server.key server.pub slowdns.conf; do
      [[ -f "$SD_DIR/$f" ]] && cp -p "$SD_DIR/$f" "$work/sd-old/$f"
    done
    ( umask 077; printf '%s\n' "$sd_bk_sk" >"$SD_DIR/server.key" ); chmod 600 "$SD_DIR/server.key"
    printf '%s\n' "$sd_bk_sp" >"$SD_DIR/server.pub"; chmod 644 "$SD_DIR/server.pub"
    if [[ -n "$sd_bk_ns" && -f "$SD_DIR/slowdns.conf" && "$sd_bk_ns" != "$(sd_ns_now)" ]]; then
      cp -p "$SD_DIR/slowdns.conf" "$SD_DIR/slowdns.conf.bak"
      if tmp=$(mktemp "$SD_DIR/slowdns.conf.XXXXXX") \
         && { grep -v '^NSDOMAIN=' "$SD_DIR/slowdns.conf"; echo "NSDOMAIN=${sd_bk_ns}"; } >"$tmp"; then
        chmod 644 "$tmp"; mv -f "$tmp" "$SD_DIR/slowdns.conf"
      else
        rm -f "$tmp"; warn "Could not set the SlowDNS nameserver to ${sd_bk_ns}."
      fi
    fi
    systemctl try-restart slowdns >/dev/null 2>&1
    if (( sd_was_up )); then
      # Type=simple: "restart" succeeds even if the server exits a moment later.
      sleep 2
      if ! systemctl is-active --quiet slowdns; then
        err "SlowDNS did not stay up with the backup's key and nameserver. Log:"
        journalctl -u slowdns -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
        for f in server.key server.pub slowdns.conf; do
          [[ -f "$work/sd-old/$f" ]] && cp -p "$work/sd-old/$f" "$SD_DIR/$f"
        done
        systemctl restart slowdns >/dev/null 2>&1; sleep 2
        if systemctl is-active --quiet slowdns; then
          warn "This server's SlowDNS is back: NameServer $(sd_ns_now), PUB Key ${sd_cur_sp}"
        else
          err "SlowDNS is down: journalctl -u slowdns -n 20 --no-pager"
        fi
        sd_back=1
      fi
    fi
    if (( ! sd_back )); then
      tmp=$(sd_ns_now)
      ok "SlowDNS restored: NameServer ${tmp:-not set}, PUB Key ${sd_bk_sp}"
      if [[ -z "$sd_bk_ns" ]]; then
        warn "This backup holds no SlowDNS nameserver (made before 2026-12-07); ${tmp:-none} stays."
        warn "If it came from another server, set that server's nameserver: SlowDNS -> 3 Change Nameserver."
      elif [[ ! -f "$SD_DIR/slowdns.conf" ]]; then
        warn "SlowDNS is not set up here: start it from its menu with the nameserver ${sd_bk_ns}."
      else
        warn "The NS record of ${sd_bk_ns} must point to a name whose A record is $(get_public_ip)."
      fi
    fi
  fi
  # OpenVPN keys, each checked with openssl (and the key against its
  # certificate) before any is used; both servers restart only when they
  # changed.
  if (( OV_TAKE )) && [[ -d /etc/openvpn/server && -f "$bk/etc/openvpn/ca.crt" ]]; then
    local od="$bk/etc/openvpn" f changed=0
    if openssl x509 -noout -in "$od/ca.crt" 2>/dev/null \
       && openssl x509 -noout -in "$od/server.crt" 2>/dev/null \
       && openssl pkey -noout -in "$od/server.key" 2>/dev/null \
       && [[ "$(openssl x509 -noout -pubkey -in "$od/server.crt" 2>/dev/null)" == "$(openssl pkey -pubout -in "$od/server.key" 2>/dev/null)" ]] \
       && openssl dhparam -noout -in "$od/dh.pem" 2>/dev/null \
       && [[ "$(grep -c '^-----BEGIN OpenVPN Static key V1-----$' "$od/ta.key")" == 1 ]] \
       && ! awk '!/^#/ && !/^-----(BEGIN|END) OpenVPN Static key V1-----$/ && NF && !/^[0-9a-f]{32}$/ {bad=1} END {exit !bad}' "$od/ta.key"; then
      for f in ca.crt server.crt server.key ta.key dh.pem; do
        cmp -s "$od/$f" "/etc/openvpn/server/$f" && continue
        install -m 0600 "$od/$f" "/etc/openvpn/server/$f"; changed=1
      done
      if (( changed )); then
        systemctl try-restart openvpn-server@server-tcp-1194 openvpn-server@server-udp-25000 >/dev/null 2>&1
        # The profiles customers download carry the CA and ta.key as well.
        local pf
        for pf in /var/www/html/vpnauto/openvpn/tcp.ovpn /var/www/html/vpnauto/openvpn/udp.ovpn; do
          ovpn_profile_keys "$pf" || warn "${pf}: keys not updated."
        done
        [[ -x /usr/sbin/ovpn-profiles ]] && /usr/sbin/ovpn-profiles >/dev/null 2>&1
        ok "OpenVPN keys restored (old profiles work again; the download profiles carry them)"
      fi
    else
      warn "Ignoring the backup's OpenVPN keys: not valid."
    fi
  fi
  # Older backups also hold /etc/passwd, shadow and group. Copying those over
  # the live files removed system users created since (haproxy, polkitd, ...)
  # and reset root's password, so they are ignored. Customer accounts are
  # rebuilt from the database instead, which stores each password.
  db_init
  info "Recreating active SSH accounts from the database..."
  recreate_accounts
}

# A dropped SSH session, Ctrl-C or a TERM must not stop the restore
# half-way: once the database is replaced, the SSH users, Xray, HAProxy and
# ZiVPN below must follow it (a stop left restored customers without a
# login and removed ones still connected). The questions after this point
# are answered with y or n.
trap '' HUP INT TERM
acc_locked restore_data || { err "Restore failed."; exit 1; }

# Customer users the restored database does not know as active (made after
# the backup was taken, or expired in it) would keep working over Dropbear
# and never expire. Offer to remove them.
active=$(db_query "SELECT username FROM accounts WHERE protocol='ssh' AND status IN ('active','suspended');")
mapfile -t orphans < <(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 ~ /\/(nologin|false)$/ {print $1}' \
                         | grep -vxF -f <(printf '%s\n' "$active"))
if (( ${#orphans[@]} > 0 )); then
  warn "These local customer users are not active in the restored database:"
  printf '   %s\n' "${orphans[@]}"
  flush_input; read -rp "Disconnect and remove them? (y/N): " c
  if [[ "$c" =~ ^[Yy]$ ]]; then
    # Each one checked again under the lock: one made or renewed while the
    # question was open stays.
    remove_orphans() {
      local u st
      for u in "${orphans[@]}"; do
        valid_username "$u" || continue
        st=$(db_get_field ssh "$u" status 2>/dev/null)
        [[ "$st" == active || "$st" == suspended ]] && { info "kept ${u} (in use now)"; continue; }
        acc_is_customer_user "$u" || continue
        acc_ssh_kick "$u"
        if userdel --force "$u" >/dev/null 2>&1; then ok "removed ${u}"; else warn "userdel failed for '${u}'."; fi
      done
    }
    acc_locked remove_orphans
  else
    info "Left in place."
  fi
fi
# Xray accounts, and HAProxy's routes to Xray.
if xr_installed; then
  # The backup's Xray routing (outbounds.json, rules.json per protocol),
  # when it has any: xr_sync keeps the panel's own rules in them, checks
  # them with "xray run -test" and sets aside what Xray refuses (*.rejected).
  # Only their routing part is taken ("outbounds" of outbounds.json,
  # "routing" of rules.json): Xray merges its config files, so any other
  # key in them (an "inbounds" list) would open whatever it describes.
  for p in $XR_PROTOS; do
    for f in outbounds.json rules.json; do
      src="$bk/etc/xray/${p}/${f}"
      [[ -s "$src" ]] || continue
      if [[ "$f" == outbounds.json ]]; then
        jq -e '{outbounds: (.outbounds | arrays)}' "$src" >"$work/route.json" 2>/dev/null || continue
      else
        jq -e '{routing: (.routing | objects)}' "$src" >"$work/route.json" 2>/dev/null || continue
      fi
      install -m 0640 -o root -g xray "$work/route.json" "$(xr_dir "$p")/${f}" 2>/dev/null \
        && ok "Xray ${p} ${f} restored"
    done
    # The routing identity: only its UUID is taken; xr_sync writes the
    # HOST and PATH_ lines of this server around it.
    u=$(sed -n 's/^UUID="\([0-9a-f-]*\)"$/\1/p' "$bk/etc/xray/${p}/routing" 2>/dev/null | head -1)
    if xr_valid_uuid "$u"; then
      mkdir -p "${AS_ETC}/xray" && chmod 755 "${AS_ETC}/xray"
      ( umask 077; printf 'UUID="%s"\n' "$u" >"${AS_ETC}/xray/.routing${p}" ) \
        && ok "Xray ${p} routing identity restored"
    fi
  done
  xr_sync || warn "Xray config not rebuilt; run: xray-sync"
  /usr/sbin/haproxy-cfg >/dev/null || warn "HAProxy config not rebuilt; run: haproxy-cfg"
fi

# ZiVPN: its settings (backups since 2026-12-08; those files of NoobzVPN,
# Hysteria2, L2TP and WireGuard, taken out 2026-12-09, are left out), then
# ZiVPN, where installed, synced to the restored accounts.
if [[ -d "$bk/etc/proto" ]]; then
  pf="$bk/etc/proto/zivpn.conf"
  if [[ -f "$pf" ]]; then
    # Only KEY=VALUE lines of digits, a port range, none, command or passwords.
    grep -E '^PORT=[0-9]{1,5}$|^RANGE=([0-9]{1,5}-[0-9]{1,5}|none)$|^AUTH=(command|passwords)$|^INCLUDE_SSH=(on|off)$' \
      "$pf" >"${AS_ETC}/zivpn.conf.tmp" && mv -f "${AS_ETC}/zivpn.conf.tmp" "${AS_ETC}/zivpn.conf"
    rm -f "${AS_ETC}/zivpn.conf.tmp"
  fi
fi
[[ -x /usr/sbin/zivpn-setup ]] && /usr/sbin/zivpn-setup refresh >/dev/null 2>&1

# The banner: OpenSSH reads it at every login, Dropbear only at startup.
# Dropbear is restarted at once when nobody is on it (a new server being
# moved to); with customers connected, only if the operator says so, since
# a restart drops them all. If it does not come back up, the banner it
# ran with is put back.
if (( BN_TAKE )); then
  cp -p /etc/issue.net "$work/issue.net.old" 2>/dev/null
  if install -m 0644 "$bk/etc/banner" /etc/issue.net; then
    ok "SSH banner restored"
    if systemctl is-active --quiet dropbear 2>/dev/null; then
      db_pid=$(systemctl show -p MainPID --value dropbear 2>/dev/null)
      db_sess=0
      [[ "$db_pid" =~ ^[1-9][0-9]*$ ]] && db_sess=$(pgrep -c -P "$db_pid" 2>/dev/null)
      [[ "$db_sess" =~ ^[0-9]+$ ]] || db_sess=0
      c=y
      if (( db_sess > 0 )); then
        warn "Dropbear shows the new banner after a restart; ${db_sess} connection(s) on it now are dropped by one."
        flush_input; read -rp "Restart Dropbear now? (y/N): " c
      fi
      if [[ "$c" =~ ^[Yy]$ ]]; then
        systemctl restart dropbear >/dev/null 2>&1; sleep 2
        if systemctl is-active --quiet dropbear; then
          ok "Dropbear restarted with the new banner"
        else
          err "Dropbear did not start with the backup's banner; the previous one is put back."
          [[ -f "$work/issue.net.old" ]] && cp -p "$work/issue.net.old" /etc/issue.net
          systemctl restart dropbear >/dev/null 2>&1; sleep 2
          systemctl is-active --quiet dropbear \
            || err "Dropbear is down: journalctl -u dropbear -n 20 --no-pager"
        fi
      else
        info "Dropbear shows it from its next restart (or FEATURES 18)."
      fi
    fi
  else
    warn "SSH banner not restored (cannot write /etc/issue.net)."
  fi
fi

# The backups' domains (other than this server's own and its extra
# domains): their customers' apps still name them. Pointed here, each one
# becomes an extra domain with its own certificate (extra-domain).
xd_new=()
cur_dom=$(tr -d '[:space:]' <"$AS_DOMAIN_FILE" 2>/dev/null)
for d in "${BK_DOMAINS[@]}"; do
  [[ "$d" == "$cur_dom" ]] && continue
  grep -qxF "$d" "${AS_ETC}/extra-domains" 2>/dev/null && continue
  xd_new+=("$d")
done
if (( ${#xd_new[@]} > 0 )) && [[ -x /usr/sbin/extra-domain ]]; then
  line
  info "Domains of the restored server(s) their customers' apps still use:"
  printf '   %s\n' "${xd_new[@]}"
  info "Point each one's DNS (A record) to $(get_public_ip), then add it as an extra"
  info "domain (a certificate each). Not pointing here yet: add it later in"
  info "FEATURES -> 10 Extra Domains."
  flush_input; read -rp "Add them now? (y/N): " c
  [[ "$c" =~ ^[Yy]$ ]] && /usr/sbin/extra-domain add "${xd_new[@]}"
fi

line
ok "Restore complete."
if (( FROM_POTATO )); then
  info "The Potato customers keep their username, password/UUID, expiry and quota."
  info "Their apps reach this server once their old domain points here (FEATURES 10"
  info "Extra Domains for its certificate) and, for SlowDNS, the NS record of the"
  info "SlowDNS taken; or give them this server's details."
fi
line
