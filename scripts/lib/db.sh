#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SQLite3 database access layer for SSH accounts
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
[[ -n "${__AS_DB_LOADED:-}" ]] && return 0
__AS_DB_LOADED=1

[[ -n "${__AS_COMMON_LOADED:-}" ]] || . "$(dirname "${BASH_SOURCE[0]}")/common.sh"

AS_SQLITE_TIMEOUT=8000
# Every protocol an account row may have.
# zivpn since 2026-12-08 (one of Potato's API 2.9 protocols). noobzvpn,
# hysteria, l2tp and wireguard were allowed 2026-12-08 and taken out again
# 2026-12-09: a table made then still allows them in its CHECK (harmless;
# post-update deleted their rows), and a backup's rows of them are left out.
AS_PROTOCOLS="ssh vmess vless trojan zivpn"
AS_PROTOCOLS_SQL="'ssh','vmess','vless','trojan','zivpn'"

# The SQL goes to sqlite3 on stdin, not as an argument: it can hold a
# customer's password, and any local user can read a command line in /proc.
# -bail stops at the first failed statement, as an argument did (on stdin
# sqlite3 would carry on, and a COMMIT after a failed UPDATE would run).
db_exec() {
  local sql="$1"
  if [[ -n "$sql" ]]; then
    printf '%s\n' "$sql" | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB"
  else
    sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" "$AS_DB"
  fi
}

db_query() {
  local sql="$1" sep="${2:-|}"
  printf '%s\n' "$sql" | sqlite3 -bail -cmd ".timeout ${AS_SQLITE_TIMEOUT}" -separator "$sep" "$AS_DB"
}

sql_escape() { printf "%s" "$1" | sed "s/'/''/g"; }

# The accounts table, as NAME (the migration builds it under another name).
db_accounts_ddl() {
  cat <<EOF
CREATE TABLE IF NOT EXISTS ${1} (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  protocol     TEXT NOT NULL CHECK (protocol IN (${AS_PROTOCOLS_SQL})),
  username     TEXT NOT NULL,
  secret       TEXT NOT NULL,                 -- password, or UUID (vmess/vless)
  quota_bytes  INTEGER NOT NULL DEFAULT 0,    -- 0 = unlimited
  used_bytes   INTEGER NOT NULL DEFAULT 0,
  limit_ip     INTEGER NOT NULL DEFAULT 0,    -- 0 = unlimited
  expired_at   INTEGER NOT NULL,              -- unix epoch
  status       TEXT NOT NULL DEFAULT 'active'
                 CHECK (status IN ('active','suspended','expired','deleted')),
  created_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  updated_at   INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  note         TEXT NOT NULL DEFAULT '',
  created_by   TEXT NOT NULL DEFAULT '',      -- reseller (API created_by)
  kind         TEXT NOT NULL DEFAULT 'NORMAL', -- NORMAL or TRIAL
  UNIQUE (protocol, username)
);
EOF
}

db_init() {
  mkdir -p "$AS_ETC"
  chmod 700 "$AS_ETC" 2>/dev/null
  db_exec "
PRAGMA journal_mode=WAL;
PRAGMA foreign_keys=ON;

CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

$(db_accounts_ddl accounts)

CREATE INDEX IF NOT EXISTS idx_accounts_proto_status ON accounts(protocol,status);
CREATE INDEX IF NOT EXISTS idx_accounts_expired ON accounts(expired_at);

CREATE TABLE IF NOT EXISTS audit_log (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  ts        INTEGER NOT NULL DEFAULT (strftime('%s','now')),
  actor     TEXT NOT NULL DEFAULT 'system',
  action    TEXT NOT NULL,
  protocol  TEXT,
  username  TEXT,
  detail    TEXT NOT NULL DEFAULT ''
);

INSERT OR IGNORE INTO meta(key,value) VALUES ('schema_version','1');
" >/dev/null 2>&1
  db_migrate
  chmod 600 "$AS_DB" 2>/dev/null
  [[ -f "${AS_DB}-wal" ]] && chmod 600 "${AS_DB}-wal" 2>/dev/null
  [[ -f "${AS_DB}-shm" ]] && chmod 600 "${AS_DB}-shm" 2>/dev/null
  return 0
}

# Columns added after the first release (2026-12-08: created_by, kind),
# added to a database made before. A trial made before then is found by
# its "create ... trial" audit line.
db_migrate() {
  local have
  have=$(db_query "SELECT group_concat(name, ' ') FROM pragma_table_info('accounts');" 2>/dev/null) || return 0
  [[ -n "$have" ]] || return 0
  [[ " $have " == *" created_by "* ]] \
    || db_exec "ALTER TABLE accounts ADD COLUMN created_by TEXT NOT NULL DEFAULT '';" >/dev/null 2>&1
  if [[ " $have " != *" kind "* ]]; then
    db_exec "ALTER TABLE accounts ADD COLUMN kind TEXT NOT NULL DEFAULT 'NORMAL';
             UPDATE accounts SET kind='TRIAL' WHERE EXISTS (
               SELECT 1 FROM audit_log l WHERE l.action='create' AND l.protocol=accounts.protocol
                 AND l.username=accounts.username AND l.detail LIKE 'trial %'
                 AND l.ts BETWEEN accounts.created_at - 60 AND accounts.created_at + 60);" >/dev/null 2>&1
  fi
  # The protocols a row may have are in the table's CHECK, which SQLite
  # cannot alter: a table made before every protocol was allowed is built
  # again with the same rows (in one transaction; nothing changes when a
  # row has a protocol no longer known).
  local sql p missing=0
  sql=$(db_query "SELECT sql FROM sqlite_master WHERE type='table' AND name='accounts';" 2>/dev/null)
  for p in $AS_PROTOCOLS; do [[ "$sql" == *"'${p}'"* ]] || missing=1; done
  if (( missing )) && [[ "$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol NOT IN (${AS_PROTOCOLS_SQL});")" == 0 ]]; then
    local cols="id,protocol,username,secret,quota_bytes,used_bytes,limit_ip,expired_at,status,created_at,updated_at,note,created_by,kind"
    db_exec "PRAGMA foreign_keys=OFF;
BEGIN IMMEDIATE;
DROP TABLE IF EXISTS accounts_new;
$(db_accounts_ddl accounts_new)
INSERT INTO accounts_new(${cols}) SELECT ${cols} FROM accounts;
DROP TABLE accounts;
ALTER TABLE accounts_new RENAME TO accounts;
CREATE INDEX IF NOT EXISTS idx_accounts_proto_status ON accounts(protocol,status);
CREATE INDEX IF NOT EXISTS idx_accounts_expired ON accounts(expired_at);
COMMIT;" >/dev/null 2>&1 || db_exec "ROLLBACK;" >/dev/null 2>&1
  fi
  return 0
}

db_audit() {
  # AS_ACTOR names the caller in the log (the HTTP API sets "api").
  local action="$1" proto="$2" user="$3" detail="$4" actor="${5:-${AS_ACTOR:-$(whoami)}}"
  db_exec "INSERT INTO audit_log(actor,action,protocol,username,detail)
           VALUES ('$(sql_escape "$actor")','$(sql_escape "$action")',
                   '$(sql_escape "$proto")','$(sql_escape "$user")',
                   '$(sql_escape "$detail")');"
}

db_account_exists() {
  local proto="$1" user="$2"
  local c
  c=$(db_query "SELECT COUNT(*) FROM accounts
                WHERE protocol='$(sql_escape "$proto")'
                  AND username='$(sql_escape "$user")'
                  AND status!='deleted';")
  [[ "$c" -gt 0 ]]
}

# The numeric fields go into the SQL unquoted: refuse anything else.
# ACC_KIND (TRIAL, else NORMAL) and ACC_CREATED_BY (the reseller, API
# created_by) are set by the caller for this one account.
db_insert_account() {
  [[ "$4" =~ ^[0-9]+$ && "$5" =~ ^[0-9]+$ && "$6" =~ ^[0-9]+$ ]] || return 1
  local kind=NORMAL
  [[ "${ACC_KIND:-}" == TRIAL ]] && kind=TRIAL
  db_exec "INSERT INTO accounts(protocol,username,secret,quota_bytes,limit_ip,expired_at,status,kind,created_by)
           VALUES ('$(sql_escape "$1")','$(sql_escape "$2")','$(sql_escape "$3")',
                   $4, $5, $6, 'active', '${kind}', '$(sql_escape "${ACC_CREATED_BY:-}")');"
}

# Drop the row of a deleted account so the name can be used again.
db_purge_deleted() {
  db_exec "DELETE FROM accounts WHERE protocol='$(sql_escape "$1")'
             AND username='$(sql_escape "$2")' AND status='deleted';"
}

db_get_field() {
  local proto="$1" user="$2" field="$3"
  db_query "SELECT ${field} FROM accounts
            WHERE protocol='$(sql_escape "$proto")'
              AND username='$(sql_escape "$user")'
              AND status!='deleted' LIMIT 1;"
}

db_set_status() {
  local proto="$1" user="$2" status="$3"
  db_exec "UPDATE accounts SET status='$(sql_escape "$status")',
             updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")'
             AND username='$(sql_escape "$user")';"
}

# A renewal makes the account active again, a Limit IP lock lifted with it,
# except one the operator locked (note 'locked'): that stays suspended until
# it is unlocked.
db_set_expired() {
  local proto="$1" user="$2" epoch="$3"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  db_exec "UPDATE accounts SET expired_at=${epoch},
             status=CASE WHEN note='locked' THEN 'suspended' ELSE 'active' END,
             note=CASE WHEN note='locked' THEN note ELSE '' END,
             updated_at=strftime('%s','now')
           WHERE protocol='$(sql_escape "$proto")'
             AND username='$(sql_escape "$user")';"
}

# Every account's IP limit as a file, ${AS_ETC}/limit_ip/<protocol>/<user>
# holding the number (0: unlimited), the way the panel this copies lays
# them out. The database stays the source: the minute job (expire-all)
# rewrites the files from it, and drops the file of an account that is gone.
db_limit_ip_files() {
  local base="${AS_ETC}/limit_ip" p u n f rows
  local -A want=()
  [[ -s "$AS_DB" ]] || return 0
  rows=$(db_query "SELECT protocol, username, limit_ip FROM accounts
                   WHERE status != 'deleted' AND protocol IN ('ssh','vmess','vless','trojan');" $'\x1f') || return 1
  mkdir -p "$base"/{ssh,vmess,vless,trojan}
  while IFS=$'\x1f' read -r p u n; do
    [[ "$p" =~ ^(ssh|vmess|vless|trojan)$ && "$u" =~ ^[A-Za-z0-9_@-][A-Za-z0-9._@-]{0,63}$ && "$n" =~ ^[0-9]+$ ]] || continue
    want["${p}/${u}"]=1
    [[ "$(cat "${base}/${p}/${u}" 2>/dev/null)" == "$n" ]] || printf '%s\n' "$n" >"${base}/${p}/${u}"
  done <<<"$rows"
  for f in "$base"/{ssh,vmess,vless,trojan}/*; do
    [[ -f "$f" ]] || continue
    p="${f%/*}"; p="${p##*/}"
    [[ -n "${want["${p}/${f##*/}"]:-}" ]] || rm -f "$f"
  done
  return 0
}
