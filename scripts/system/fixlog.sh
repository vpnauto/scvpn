#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Log maintenance, every hour: no log may fill the disk
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: fixlog              trim every log over its cap (fixlog.timer, hourly)
#        fixlog --install    write the hourly timer, the journal's caps and the
#                            quiet settings of the per-minute jobs (installer,
#                            menu-update); safe to run again
#
# A log bigger than LOG_MAX_MB keeps its last LOG_KEEP_LINES lines, in place:
# every writer here appends (O_APPEND), so the file does not grow back to its
# old size, and its owner and mode stay. The logs other scripts read keep
# enough: auth.log (limit-ip-ssh, ssh-ws) and Xray's access log
# (limit-ip-xray reads its last 2 minutes). Rotated logs older than
# ROTATED_KEEP_DAYS days are deleted.
#
# The journal is capped by journald itself (JOURNAL_MAX, JOURNAL_DAYS),
# whatever writes to it. The per-minute jobs (autoexpire, limit-ip-ssh) and
# the hourly backup keep only warnings and errors there: systemd's
# "Starting / Finished" lines for them were 4000 a day of nothing.
# Override the numbers in /usr/sbin/vpnauto/clean.conf.
# ========================================================
LOG_MAX_MB=10
LOG_KEEP_LINES=5000
ROTATED_KEEP_DAYS=7
JOURNAL_MAX=200M
JOURNAL_DAYS=7
[[ -f /usr/sbin/vpnauto/clean.conf ]] && . /usr/sbin/vpnauto/clean.conf
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh

# The size cap, in place (log_trim in lib/common.sh: it cannot be turned
# against another file through a symlink in a service's log folder).
trim() {
  declare -F log_trim >/dev/null || return 0
  log_trim "$1" $(( LOG_MAX_MB * 1048576 )) "$LOG_KEEP_LINES"
  return 0
}

run() {
  local f
  shopt -s nullglob
  for f in /var/log/{auth.log,secure,syslog,messages,kern.log,user.log,cron.log,daemon.log,debug} \
           /var/log/{haproxy.log,ssh-ws.log,badvpn-build.log} \
           /var/log/nginx/*.log /var/log/squid/*.log /var/log/xray/*.log /var/log/openvpn/*.log \
           /var/log/openvpn*.log; do
    trim "$f"
  done
  # Rotated copies (syslog.1, auth.log.2.gz, ...); the journal's own files
  # (*.journal) are journald's business.
  find /var/log -xdev -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.[0-9].log' -o -name '*.old' \) \
       -mtime +"$ROTATED_KEEP_DAYS" -delete 2>/dev/null
  return 0
}

# Writes FILE from stdin only when it differs; true when it changed. A
# file that could not be written sets FIX_FAIL (--install then exits 1, so
# menu-update reports and retries it instead of calling it done).
FIX_FAIL=0
put() {
  local f="$1" new
  new=$(cat)
  [[ -f "$f" && "$(cat "$f")" == "$new" ]] && return 1
  if ! { mkdir -p "$(dirname "$f")" && printf '%s\n' "$new" >"$f"; }; then
    echo "fixlog: could not write ${f}" >&2; FIX_FAIL=1; return 1
  fi
  return 0
}

install_units() {
  local reload=0 u
  put /etc/systemd/system/fixlog.service <<'EOF' && reload=1
[Unit]
Description=Log maintenance (size caps)

[Service]
Type=oneshot
ExecStart=/usr/sbin/fixlog
Nice=10
IOSchedulingClass=idle
EOF
  put /etc/systemd/system/fixlog.timer <<'EOF' && reload=1
[Unit]
Description=Run log maintenance hourly

[Timer]
OnCalendar=hourly
OnBootSec=10min
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  # Quiet per-minute jobs: their own output becomes a warning (so an error
  # still shows), systemd's info lines about them are dropped.
  for u in autoexpire limit-ip-ssh backup; do
    [[ -f "/etc/systemd/system/${u}.service" ]] || continue
    put "/etc/systemd/system/${u}.service.d/90-quiet.conf" <<'EOF' && reload=1
[Service]
# Keep warnings and errors only (see fixlog).
SyslogLevel=warning
LogLevelMax=notice
EOF
  done
  (( reload )) && systemctl daemon-reload
  systemctl enable --quiet fixlog.timer 2>/dev/null
  if (( reload )); then systemctl restart fixlog.timer; else systemctl start fixlog.timer; fi

  # 2026-12-11: a VPS stopped answering, and "journalctl -b -1" held not one
  # kernel line: /var/log/journal did not exist, so journald ran volatile
  # and the reboot that recovered the server erased the evidence with it.
  # Storage=persistent (and the directory it writes to) keeps the last
  # boot's log across a crash or a forced reboot.
  mkdir -p /var/log/journal
  chown root:systemd-journal /var/log/journal 2>/dev/null
  chmod 2755 /var/log/journal 2>/dev/null
  if put /etc/systemd/journald.conf.d/90-vpnauto.conf <<EOF
[Journal]
# vpnauto (fixlog): the journal survives a reboot, so the log of the boot
# that went wrong is still readable after it (see the comment above).
Storage=persistent
# The journal never takes more than this.
SystemMaxUse=${JOURNAL_MAX}
SystemKeepFree=1G
SystemMaxFileSize=32M
MaxRetentionSec=${JOURNAL_DAYS}day
RuntimeMaxUse=64M
EOF
  then
    # journald keeps every service's log stream across its restart.
    systemctl restart systemd-journald || FIX_FAIL=1
  fi
  # The hourly timer is the point of --install: not running, it failed.
  systemctl is-active --quiet fixlog.timer \
    || { echo "fixlog: fixlog.timer is not active (journalctl -u fixlog.timer)" >&2; FIX_FAIL=1; }
  return "$FIX_FAIL"
}

case "${1:-}" in
  --install) install_units; rc=$?; run; exit "$rc" ;;
  "")        run ;;
  *) echo "Usage: fixlog [--install]"; exit 1 ;;
esac
