#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SSH IP-limit enforcement (live-session correlated; run by timer)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Every live Dropbear and OpenSSH session is matched to its login (journal and
# auth.log: "Password auth succeeded for 'u' from A:P", "Accepted ... for u
# from A port P") and to the customer's real address:
#   - a direct connection carries it;
#   - HAProxy (WS, SSL, SNI routes) connects from 127.0.0.1: its sessions
#     ("show sess all" on the master socket, every worker, old ones included)
#     give the client's address for each local port it connects from;
#   - ssh-ws logs "[CONNECT] client -> 127.0.0.1:109 (proxy-port:P)" for the
#     port Dropbear sees, and its client is HAProxy or a direct customer.
# A session whose address stays unknown (SlowDNS, a log line already
# trimmed) counts only when the customer has no known address at all, so it
# never adds a device on its own. A customer over the limit keeps the
# sessions of the addresses connected most recently; the others are ended
# (and every session, acc_ssh_kick, if one of those cannot be). A customer
# over the limit again within 10 minutes of that is locked for the time set
# in the main menu (SET REDUCE/TIME, 15 minutes by default); xp-ssh lifts
# the lock when the time is up. The first time only the extra sessions end:
# a phone that changed networks leaves its old session behind for a while.
# Every hop is checked against the sockets alive now: a loopback port is
# followed only through the process that holds it (HAProxy's live session
# table, or ssh-ws when ssh-ws owns the port), and with the port it connects
# to, since Linux reuses a local port towards different destinations and the
# ssh-ws log keeps ports long since closed.
#
# --dry-run: print each customer's addresses and count, end nothing.
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1

db_init

WSLOG="/var/log/ssh-ws.log"
HA_MASTER="/run/haproxy-master.sock"

# The IP whitelist ("banwhite"): addresses that never count towards a
# customer's Limit IP. Loaded once here - a run tests every session's
# address, and re-reading the file for each of them would be wasteful.
pt_white_load

# Accounts with a limit. Without one the sessions are still recorded
# (ACC_SESS_LOGINS, ACC_SESS_LIST): Delete, Lock and expiry end them by it.
declare -A LIMIT
while IFS='|' read -r user limit; do
  valid_username "$user" || continue
  # [[ -gt ]] and (( )) evaluate their operands as arithmetic, which runs a
  # command hidden in a value such as "a[$(cmd)]": only plain numbers get here.
  [[ "$limit" =~ ^[0-9]{1,6}$ ]] || continue
  (( 10#$limit > 0 )) && LIMIT[$user]=$(( 10#$limit ))
done < <(db_query "SELECT username, limit_ip FROM accounts
                   WHERE protocol='ssh' AND status='active' AND limit_ip > 0;")

# "A|P" for an address and port as ss, the logs or HAProxy print them:
# "1.2.3.4:5", "[2001:db8::1]:5", "[::ffff:1.2.3.4]:5".
key() {
  local a="${1%:*}" p="${1##*:}"
  a="${a#[}"; a="${a%]}"; a="${a#::ffff:}"
  printf '%s|%s' "$a" "$p"
}

# "PID|A|P" of a login -> username. The process that logged it must be the
# one holding the session's socket: loopback ports come round again within
# hours, and a peer alone pinned a session that had not logged in yet (or
# whose login was trimmed from the log) on whoever used that port last.
# Only the logins of session processes alive now are read (a day of logins
# on a busy server is thousands of lines), and only from a line's header
# position: "Mon DD HH:MM:SS HOST PROG[PID]: msg" (journal, older syslog) or
# "TIMESTAMP HOST PROG[PID]: msg" (rsyslog). Text a client sends (a
# disconnect reason, a username) sits further along and cannot pose as a
# login line; a line that starts with a space continues the one before.
# auth.log is read as well: the journal may keep only days, a tunnel stays.
declare -A LOGIN
LIVE=" $(pgrep -d' ' -x 'dropbear|sshd|sshd-session' 2>/dev/null) "
if [[ "$LIVE" =~ [0-9] ]]; then
  while read -r k u; do
    [[ "$k" =~ ^[0-9]+\|[^|]+\|[0-9]+$ && -n "$u" ]] && LOGIN["$k"]="$u"
  done < <(
    { journalctl -q -t dropbear -t sshd -t sshd-session --since "-8 days" -o short --no-pager \
        --grep "^(Password auth succeeded for '|Accepted )" 2>/dev/null
      grep -hsE "(dropbear|sshd|sshd-session)\[[0-9]+\]: (Password auth succeeded for '|Accepted )" \
        /var/log/auth.log /var/log/secure
    } | awk -v live="$LIVE" '
      function out(a, p, u) {
        gsub(/[][]/, "", a); sub(/^::ffff:/, "", a)
        if (a != "" && p ~ /^[0-9]+$/ && u != "") print pid "|" a "|" p, u
      }
      /^[ \t]/ { next }
      {
        if ($3 ~ /^(dropbear|sshd|sshd-session)\[[0-9]+\]:$/) s = 3
        else if ($5 ~ /^(dropbear|sshd|sshd-session)\[[0-9]+\]:$/) s = 5
        else next
        pid = $s; sub(/^[^[]*\[/, "", pid); sub(/\]:$/, "", pid)
        if (index(live, " " pid " ") == 0) next
        m = s + 1
        # Dropbear: Password auth succeeded for '"'"'U'"'"' from A:P
        if ($m == "Password" && $(m + 1) == "auth" && $(m + 2) == "succeeded" && $(m + 3) == "for" && $(m + 5) == "from") {
          u = $(m + 4); gsub(/\047/, "", u)
          a = $(m + 6); p = a; sub(/:[0-9]+$/, "", a); sub(/^.*:/, "", p)
          out(a, p, u)
        # OpenSSH: Accepted METHOD for U from A port P ssh2 (the account
        # exists, so U has no spaces)
        } else if ($m == "Accepted" && $(m + 2) == "for" && $(m + 4) == "from" && $(m + 6) == "port") {
          out($(m + 5), $(m + 7), $(m + 3))
        }
      }'
  )
fi

# The record of earlier runs fills in the logins the logs no longer hold;
# then it is written again with the sessions alive now (only those).
[[ -d "$ACC_RUN_DIR" ]] || mkdir -m 0700 "$ACC_RUN_DIR"
if [[ -f "$ACC_SESS_LOGINS" ]]; then
  while read -r pid st k u; do
    [[ "$pid" =~ ^[0-9]+$ && "$k" =~ ^${pid}\|[^|]+\|[0-9]+$ ]] && valid_username "$u" || continue
    [[ -z "${LOGIN["$k"]:-}" && "$(acc_proc_start "$pid")" == "$st" ]] && LOGIN["$k"]="$u"
  done <"$ACC_SESS_LOGINS"
fi
if tmp=$(mktemp "${ACC_SESS_LOGINS}.XXXXXX"); then
  for k in "${!LOGIN[@]}"; do
    pid=${k%%|*}; st=$(acc_proc_start "$pid") && echo "$pid $st $k ${LOGIN[$k]}"
  done >"$tmp"
  mv -f "$tmp" "$ACC_SESS_LOGINS"
fi

# HAProxy: "LOCALPORT|SERVERPORT" of a connection to a server -> its client "A:P".
declare -A HA
if [[ -S "$HA_MASTER" ]] && command -v socat >/dev/null 2>&1; then
  while read -r lpdp src; do
    [[ "$lpdp" =~ ^[0-9]+\|[0-9]+$ && -n "$src" ]] && HA[$lpdp]="$src"
  done < <(
    for pid in $(echo "show proc" | socat -t 5 stdio "unix-connect:${HA_MASTER}" 2>/dev/null \
                   | awk '$2 == "worker" && $1 ~ /^[0-9]+$/ {print $1}'); do
      echo "@!${pid} show sess all" | socat -t 10 stdio "unix-connect:${HA_MASTER}" 2>/dev/null
    done | awk '
      /^0x[0-9a-f]+: / { src = ""; lp = ""; for (i = 1; i <= NF; i++) if ($i ~ /^source=/) src = substr($i, 8); next }
      /^  backend=/ { lp = ""
        if (match($0, /addr=[^ ]+/)) { a = substr($0, RSTART + 5, RLENGTH - 5); n = split(a, x, ":"); lp = x[n] }
        next }
      /^  server=/ && src != "" && src !~ /^unix/ && lp ~ /^[0-9]+$/ && lp != "0" && match($0, /addr=[^ ]+/) {
        a = substr($0, RSTART + 5, RLENGTH - 5); n = split(a, x, ":")
        if (x[n] ~ /^[0-9]+$/) print lp "|" x[n], src
      }'
  )
fi

# ssh-ws: the port it connects to Dropbear from -> its client "A:P", from its
# two kinds of line (some written with colour codes, removed first):
#   [CONNECT] [id] CLIENT -> 127.0.0.1:109 (proxy-port:P)                  (WS)
#   [TCP-CONNECT] [id] Inbound connection from CLIENT -> ... (SSH port: P) (TCP)
# The last line for a port wins: that is the connection holding it now
# (resolve only follows a port ssh-ws holds at this moment).
declare -A WS
if [[ -f "$WSLOG" ]]; then
  while read -r pport client; do
    [[ "$pport" =~ ^[0-9]+$ && -n "$client" ]] && WS[$pport]="$client"
  done < <(sed -E 's/\x1b\[[0-9;]*m//g' "$WSLOG" 2>/dev/null | awk '
             $3 == "[CONNECT]" && /proxy-port:/ {
               pp = $0; sub(/.*proxy-port:/, "", pp); gsub(/[^0-9]/, "", pp); print pp, $5; next }
             $3 == "[TCP-CONNECT]" && $7 == "from" && /SSH port: / {
               pp = $0; sub(/.*SSH port: /, "", pp); gsub(/[^0-9]/, "", pp); print pp, $8 }')
fi

# OHP (ohp-setup, 9080 -> OpenSSH 444): its loopback port -> its client
# "A:P", one file per open tunnel. Without it every OHP session was "?",
# counted as one address at most: Limit IP never saw a second device.
declare -A OHP
OHP_RUN=/run/vpnauto-ohp
if [[ -d "$OHP_RUN" ]]; then
  for f in "$OHP_RUN"/[0-9]*; do
    [[ -f "$f" && "${f##*/}" =~ ^[0-9]{1,5}$ ]] || continue
    read -r c <"$f" 2>/dev/null || continue
    [[ "$c" =~ ^(\[[0-9a-fA-F:.]+\]|[0-9.]+):[0-9]{1,5}$ ]] && OHP["${f##*/}"]="$c"
  done
fi

# Established TCP sockets, read once: "LOCAL PEER PROC PIDS".
SS=$(ss -tnpH state established 2>/dev/null | awk '{
       if (!match($0, /users:\(\("[^"]+"/)) next
       proc = substr($0, RSTART + 9, RLENGTH - 10); rest = $0; pids = ""
       while (match(rest, /pid=[0-9]+/)) { pids = pids (pids == "" ? "" : ",") substr(rest, RSTART + 4, RLENGTH - 4); rest = substr(rest, RSTART + RLENGTH) }
       print $3, $4, proc, pids }')

loopback() { [[ "$1" == 127.* || "$1" == "::1" ]]; }

# Who holds a loopback connection now: "LOCALPORT|PEERPORT" -> process.
# (In awk: a busy server has thousands of sockets.)
declare -A OWN
while read -r k proc; do
  [[ -n "$k" ]] && OWN["$k"]="$proc"
done < <(awk '
  function addr(x,   a) { a = x; sub(/:[0-9]+$/, "", a); gsub(/[][]/, "", a); sub(/^::ffff:/, "", a); return a }
  function port(x,   p) { p = x; sub(/^.*:/, "", p); return p }
  function lo(a) { return a ~ /^127\./ || a == "::1" }
  lo(addr($1)) && lo(addr($2)) { print port($1) "|" port($2), $3 }' <<<"$SS")

# Ports ssh-ws listens on (HAProxy and customers connect to them).
declare -A WSPORT
while read -r local; do WSPORT["${local##*:}"]=1; done < <(ss -tlnpH 2>/dev/null | awk '/users:\(\("ssh-ws"/ {print $4}')

# The customer's address behind a session peer "A|P" that connected to local
# port D (in RIP); "?" when it cannot be told.
resolve() {
  local a p d="$2" c via k w
  a="${1%|*}"; p="${1##*|}"
  for _ in 1 2 3 4; do
    loopback "$a" || { RIP="$a"; return; }
    c=""; via="${OWN["${p}|${d}"]:-}"
    case "$via" in
      haproxy) c="${HA["${p}|${d}"]:-}" ;;
      ssh-ws)  c="${WS[$p]:-}" ;;
      python3) c="${OHP[$p]:-}" ;;
    esac
    [[ -n "$c" ]] || break
    k=$(key "$c"); a="${k%|*}"; p="${k##*|}"
    # Behind ssh-ws: the next hop is whoever connected to one of its ports.
    d=""
    if [[ "$via" == ssh-ws ]]; then
      for w in "${!WSPORT[@]}"; do [[ -n "${OWN["${p}|${w}"]:-}" ]] && { d="$w"; break; }; done
    fi
  done
  RIP="?"
}

# Cloudflare's edge addresses (WS through the CDN) count as one address:
# one customer reaches HAProxy from many of them. Cached per address.
declare -A CDNC
cdn_addr() {
  [[ -n "${CDNC[$1]:-}" ]] \
    || CDNC[$1]=$(awk -v cdn4="$AS_CDN4" -v cdn6="$AS_CDN6" -v a="$1" "${AS_CDN_AWK}"'BEGIN { print is_cdn(a) }')
  [[ "${CDNC[$1]}" == 1 ]]
}

# Ports Dropbear and OpenSSH listen on: their other sockets are the
# customers' own forwarded connections, not sessions.
declare -A LPORT
while read -r local proc; do
  LPORT["${local##*:}|${proc}"]=1
done < <(ss -tlnpH 2>/dev/null | awk '{ if (match($0, /users:\(\("[^"]+"/)) print $4, substr($0, RSTART + 9, RLENGTH - 10) }')

# Per customer: their addresses (IPS), and per "user|address" the pids of
# those sessions (SPIDS). Every customer's sessions go to ACC_SESS_LIST.
declare -A IPS UNKNOWN SPIDS
SLIST=$(mktemp "${ACC_SESS_LIST}.XXXXXX") || SLIST=/dev/null
while read -r local peer proc pids; do
  case "$proc" in
    dropbear)          lp="${local##*:}|dropbear" ;;
    sshd|sshd-session) lp="${local##*:}|sshd" ;;
    *) continue ;;
  esac
  [[ -n "${LPORT[$lp]:-}" ]] || continue
  k=$(key "$peer"); u=""
  for pid in ${pids//,/ }; do
    u="${LOGIN["${pid}|${k}"]:-}"; [[ -n "$u" ]] && break
  done
  [[ -n "$u" ]] || continue
  resolve "$k" "${local##*:}"
  [[ "$RIP" != "?" ]] && cdn_addr "$RIP" && RIP="cdn"
  # banwhite: an address on the owner's whitelist is not counted below, but
  # the real address is still written to the session list - that list is
  # what Check Users Login shows the owner, and a row reading "white"
  # instead of an address would tell them nothing. That is the point of the
  # list: the office or the warnet leaves by one address, and a customer
  # with Limit 1 logging in from there must not be read as a shared
  # account. Tested after cdn_addr so the CDN handling stays as it was.
  w=0
  [[ "$RIP" != "?" && "$RIP" != "cdn" ]] && pt_white_test "$RIP" && w=1
  echo "$u $RIP ${k##*|} ${pids}" >>"$SLIST"
  [[ -n "${LIMIT[$u]:-}" ]] || continue
  if [[ "$RIP" == "?" ]]; then
    UNKNOWN[$u]=1
  elif (( ! w )); then
    case " ${IPS[$u]:-} " in *" $RIP "*) ;; *) IPS[$u]="${IPS[$u]:-} $RIP" ;; esac
    SPIDS["${u}|${RIP}"]+=" ${pids//,/ }"
  fi
done <<<"$SS"
[[ "$SLIST" != /dev/null ]] && mv -f "$SLIST" "$ACC_SESS_LIST"
(( ${#LIMIT[@]} > 0 )) || exit 0

# Seconds since the newest of these pids started (the smallest age).
newest_age() {
  local pid a min=""
  for pid in $1; do
    a=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ "$a" =~ ^[0-9]+$ ]] || continue
    [[ -z "$min" ]] || (( a < min )) && min=$a
  done
  echo "${min:-999999999}"
}

# The addresses over the limit: all but the LIMIT whose latest session is the
# newest. A customer whose phone changed network keeps the new connection;
# the one left behind on the old address (it lingers until a timeout) goes.
extra_ips() {
  local user="$1" limit="$2" ip
  for ip in ${IPS[$user]}; do
    echo "$(newest_age "${SPIDS["${user}|${ip}"]}") ${ip}"
  done | sort -n | awk -v l="$limit" 'NR > l {print $2}'
}

# End the sessions of one address: only Dropbear and OpenSSH session
# processes, checked by name. Returns 0 when one was ended or all were gone
# already (it timed out meanwhile), 1 when one is still there and was not.
kick_ip() {
  local pid comm left=0
  for pid in $1; do
    [[ "$pid" =~ ^[0-9]+$ && -e "/proc/${pid}" ]] || continue
    comm=$(cat "/proc/${pid}/comm" 2>/dev/null)
    case "$comm" in
      # OpenSSH: ending one of the two processes ends the other within
      # milliseconds; a kill that finds it gone is not a failure.
      dropbear|sshd|sshd-session) kill -TERM "$pid" 2>/dev/null || [[ ! -e "/proc/${pid}" ]] || left=1 ;;
      # Gone, or the number now belongs to another program: that session is over.
      *) ;;
    esac
  done
  (( ! left ))
}

# Lock USER for BAN_MIN minutes: status 'suspended', note
# iplimit-until:<epoch> (xp-ssh lifts it then; an unlock or a lock from the
# menu replaces it), the password locked and every session ended. Only an
# account still active, and only a customer's Unix user.
BAN_MIN=$(pt_ban_min)
ban_user() {
  local user="$1" n
  acc_is_customer_user "$user" || return 1
  n=$(db_query "UPDATE accounts SET status='suspended',
                  note='iplimit-until:$(( $(date +%s) + BAN_MIN * 60 ))', updated_at=strftime('%s','now')
                WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND status='active';
                SELECT changes();")
  [[ "$n" == 1 ]] || return 1
  # A password that stays open is no lock: the app logs in again at once.
  if ! usermod -L "$user" >/dev/null 2>&1; then
    db_exec "UPDATE accounts SET status='active', note='', updated_at=strftime('%s','now')
             WHERE protocol='ssh' AND username='$(sql_escape "$user")' AND note LIKE 'iplimit-until:%';"
    return 1
  fi
  acc_ssh_kick "$user"
  db_audit "iplimit_lock" "ssh" "$user" "lock=${BAN_MIN}m"
  return 0
}

for user in "${!LIMIT[@]}"; do
  ips="${IPS[$user]:-}"
  read -ra list <<<"$ips"
  cnt=${#list[@]}
  (( cnt == 0 )) && [[ -n "${UNKNOWN[$user]:-}" ]] && cnt=1
  extra=""
  (( cnt > LIMIT[$user] )) && extra=$(extra_ips "$user" "${LIMIT[$user]}" | paste -sd' ' -)
  if (( DRY )); then
    (( cnt > 0 )) && echo "${user}: ${cnt}/${LIMIT[$user]}${ips:+ (${ips# })}${UNKNOWN[$user]:+ +unknown}${extra:+ -> would end sessions from: ${extra}}"
    continue
  fi
  (( cnt > LIMIT[$user] )) || continue
  # Over the limit at a run in the last 10 minutes too (read before this
  # run's line is written).
  repeat=$(db_query "SELECT COUNT(*) FROM audit_log WHERE action='ip_limit_kick' AND protocol='ssh'
                       AND username='$(sql_escape "$user")' AND ts >= strftime('%s','now') - 600;")
  stuck=0
  for ip in $extra; do kick_ip "${SPIDS["${user}|${ip}"]}" || stuck=1; done
  # A session of an extra address could not be ended one by one: every
  # session, as before. (All of them gone already: nothing more to do.)
  (( stuck )) && { acc_ssh_kick "$user"; extra="all"; }
  db_audit "ip_limit_kick" "ssh" "$user" "ips=${cnt}/${LIMIT[$user]}${ips:+ (${ips# })} ended=${extra}"
  if [[ "$repeat" =~ ^[0-9]+$ ]] && (( repeat > 0 )) && acc_locked ban_user "$user"; then
    tg_send "<b>[ SSH IP LIMIT ]</b>%0AUsername: <code>${user}</code>%0AIPs: ${cnt}/${LIMIT[$user]}%0AAction: locked ${BAN_MIN} min"
  else
    tg_send "<b>[ SSH IP LIMIT ]</b>%0AUsername: <code>${user}</code>%0AIPs: ${cnt}/${LIMIT[$user]}%0AEnded: ${extra}"
  fi
done
exit 0
