#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Automatic cache & log cleaner
#              Cleans apt cache, journal, tmp, logs.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh

# Tunables (override via /usr/sbin/vpnauto/clean.conf)
#
# These match fixlog.sh on purpose. Both read the same conf file, so a
# "LOG_KEEP_LINES" set by the owner reaches both; the defaults must agree
# too, or the same file is trimmed to a different length depending on which
# job ran last. fixlog runs hourly at 10 MB / 5000 lines, this one daily -
# it is the safety net for the day fixlog is disabled or fails, not the
# main trimmer.
LOG_KEEP_LINES=5000      # lines kept when a log is trimmed
LOG_TRIM_MB=10           # trim a log only if it is bigger than this
ROTATED_KEEP_DAYS=7      # delete rotated archives older than this
TMP_AGE_DAYS=2           # delete /tmp + /var/tmp entries older than this
JOURNAL_MAX_SIZE=200M    # journal disk cap
JOURNAL_MAX_TIME=7d      # journal age cap
APT_LISTS_MB=200         # clean /var/lib/apt/lists only above this size

[[ -f /usr/sbin/vpnauto/clean.conf ]] && . /usr/sbin/vpnauto/clean.conf

human() {
  awk -v b="${1:-0}" 'BEGIN{
    if (b+0 >= 1073741824) printf "%.2f GB", b/1073741824;
    else if (b+0 >= 1048576) printf "%.2f MB", b/1048576;
    else if (b+0 >= 1024) printf "%.2f KB", b/1024;
    else printf "%d B", b+0 }'
}

disk_free_bytes() { df -k / 2>/dev/null | awk 'NR==2 {print $4 * 1024}'; }


# --- individual cleaners ----------------------------------------------------
clean_apt() {
  info "Cleaning apt cache and unused packages..."
  apt-get clean >/dev/null 2>&1
  apt-get autoclean >/dev/null 2>&1
  apt-get autoremove -y --purge >/dev/null 2>&1
  rm -rf /var/lib/apt/lists/*.lz4 2>/dev/null

  # /var/lib/apt/lists holds the package indexes, and it is the biggest
  # thing apt leaves behind: measured 2026-12-11 on 124.158.117.227, 154 MB
  # against 91 MB of cache. The old code removed only the *.lz4 files in
  # there, so the bulk stayed.
  #
  # It is cleared only above APT_LISTS_MB, and only its own contents.
  #
  # The threshold matters more than it looks. Several scripts here run
  # "apt-get install" with NO "apt-get update" first (udpgw-setup, xray-setup,
  # backup.sh, menu-host, api-setup and others), and those installs use the
  # lists in this folder. Emptying it would make them fail on a host whose
  # index is old - the very host the cleaner just ran on. The lists are
  # therefore left alone until they are genuinely large; 200 MB is far above
  # the ~154 MB a Debian 13 mirror writes, so a normal run never touches
  # them, and only a host that has let them grow pays for the tidying.
  local mb
  mb=$(du -sm /var/lib/apt/lists 2>/dev/null | awk '{print $1+0}')
  if (( mb > APT_LISTS_MB )); then
    # -mindepth 1: the folder itself must stay, apt expects it to exist.
    find /var/lib/apt/lists -mindepth 1 -delete 2>/dev/null
    ok "apt lists cleared (was ${mb} MB; the next apt update refills them)."
  fi
  ok "apt cache cleaned."
}

clean_journal() {
  if command -v journalctl >/dev/null 2>&1; then
    info "Vacuuming systemd journal (max ${JOURNAL_MAX_SIZE}, ${JOURNAL_MAX_TIME})..."
    journalctl --vacuum-size="$JOURNAL_MAX_SIZE" >/dev/null 2>&1
    journalctl --vacuum-time="$JOURNAL_MAX_TIME" >/dev/null 2>&1
    ok "journal vacuumed."
  fi
}

clean_tmp() {
  info "Removing /tmp and /var/tmp entries older than ${TMP_AGE_DAYS} days..."
  # Skip systemd-private-*: running services (OpenVPN, logind, rsyslog) keep
  # their private /tmp there, and systemd-tmpfiles leaves them alone too.
  local d
  # Old files only, then directories left empty: a directory's own time
  # does not change while files inside it are rewritten (tmux sockets, a
  # running program's work dir), so removing it whole by that time could
  # pull it from under a live program.
  # (-delete turns on -depth, which disables -prune: hence -path, whose *
  # also matches the "/" of everything inside systemd-private-*.)
  for d in /tmp /var/tmp; do
    find "$d" -mindepth 1 ! -path "${d}/systemd-private-*" \
      -type f -mtime +"${TMP_AGE_DAYS}" -delete 2>/dev/null
    find "$d" -mindepth 1 ! -path "${d}/systemd-private-*" \
      -type d -empty -mtime +"${TMP_AGE_DAYS}" -delete 2>/dev/null
  done
  # Our own work dirs (with plain copies of the database) that a killed
  # backup or restore left behind; a running one is never 6 hours old.
  find /root -maxdepth 1 -type d \( -name '.backup_work*' -o -name '.restore_work*' \) \
    -mmin +360 -exec rm -rf {} + 2>/dev/null
  ok "temporary files cleaned."
}

clean_logs() {
  info "Trimming oversized logs (keep ${LOG_KEEP_LINES} lines, threshold ${LOG_TRIM_MB} MB)..."
  local limit=$(( LOG_TRIM_MB * 1048576 )) f
  # The same set fixlog.sh covers. The old list here stopped at auth, syslog,
  # nginx and haproxy, so this safety net missed the busiest logs on a proxy:
  # xray, squid and openvpn. Measured 2026-12-11: xray/access.log and
  # squid/access.log are exactly the files that grow without bound here.
  shopt -s nullglob
  for f in /var/log/{auth.log,secure,syslog,messages,kern.log,user.log,cron.log,daemon.log,debug} \
           /var/log/{haproxy.log,ssh-ws.log,badvpn-build.log} \
           /var/log/nginx/*.log /var/log/squid/*.log /var/log/xray/*.log /var/log/openvpn/*.log \
           /var/log/openvpn*.log; do
    [[ -f "$f" ]] || continue
    # Not "tail > $f.tmp": a fixed name in a folder others can write to
    # (Ubuntu's /var/log, root:syslog 775) let them plant a symlink there
    # that root then wrote through. See log_trim in lib/common.sh.
    log_trim "$f" "$limit" "$LOG_KEEP_LINES" && ok "  trimmed $f"
  done
  shopt -u nullglob
  # delete rotated archives older than ROTATED_KEEP_DAYS
  find /var/log -xdev -type f \( -name '*.gz' -o -name '*.1' -o -name '*.[0-9]' \) \
       -mtime +"$ROTATED_KEEP_DAYS" -delete 2>/dev/null
  ok "logs trimmed."
}

clean_caches() {
  info "Dropping kernel page cache/dentries/inodes (safe, RAM only)..."
  sync
  echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
  echo 2 > /proc/sys/vm/drop_caches 2>/dev/null
  echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
  ok "page cache dropped."
}

# --- full pass --------------------------------------------------------------
clean_all() {
  local before after
  before=$(disk_free_bytes)
  ui_header "CACHE & LOG CLEANER"
  clean_apt
  clean_journal
  clean_tmp
  clean_logs
  clean_caches
  after=$(disk_free_bytes)
  ui_rule
  ui_kv "Free before" "$(human "$before")"
  ui_kv "Free after"  "$(human "$after")"
  if (( after > before )); then
    ok "Reclaimed: $(human $((after - before)))"
  else
    info "No significant space reclaimed."
  fi
  ui_foot
}

# --- timer control ----------------------------------------------------------
timer_state() {
  if systemctl is-enabled clean.timer >/dev/null 2>&1; then echo "enabled"; else echo "disabled"; fi
}

timer_toggle() {
  case "$(timer_state)" in
    enabled) systemctl disable --now clean.timer >/dev/null 2>&1 && ok "Auto-clean disabled." ;;
    *)       systemctl enable --now clean.timer >/dev/null 2>&1 && ok "Auto-clean enabled (daily)." ;;
  esac
  sleep 1
}

# The screen. A loop, not the recursive shape the other screens here use.
#
# It used to call itself at the end of every branch - "menu_clean" after
# clean_all, after an invalid answer, after anything. Each call went deeper
# and never returned, and the shell forked a new process per level: with
# input that is not a terminal (a pipe, a closed stdin) "read" fails at
# once, the default branch treats that as a wrong answer and calls
# menu_clean again, and the depth grows without bound. Measured on
# 124.158.117.227, 2026-12-11: feeding 500 wrong answers printed the header
# 57 times and kept going. The same shape once left 500 "bash /usr/sbin/
# menu" processes and stopped the host accepting new SSH sessions.
#
# The answers now come from pt_ask, so a terminal's own reply cannot be
# read as a choice (the "61;4;6;7;...;52c" problem fixed in common.sh on
# 2026-12-11), and end-of-file exits through pt_ask instead of looping.
menu_clean() {
  while true; do
    clear
    ui_header "CACHE / LOG CLEANER"
    ui_status "Auto-clean" "$([[ "$(timer_state)" == enabled ]] && echo "${GREEN}[ ON ]${NC}" || echo "${RED}[ OFF ]${NC}")"
    ui_kv "Disk free" "$(df -h / 2>/dev/null | awk 'NR==2 {print $4 " / " $2 " (" $5 " used)"}')"
    ui_kv "Log limit" "$([[ "$(timer_state)" == enabled ]] && echo "${LOG_TRIM_MB} MB / ${LOG_KEEP_LINES} lines, hourly" || echo "${LOG_TRIM_MB} MB / ${LOG_KEEP_LINES} lines, daily")"
    ui_rule
    ui_opt 1 "Full clean now (apt + journal + tmp + logs + cache)"
    ui_opt 2 "apt cache only"
    ui_opt 3 "journal only"
    ui_opt 4 "logs only"
    ui_opt 5 "tmp only"
    ui_opt 6 "Toggle daily auto-clean timer"
    ui_rule
    ui_opt 0 "Back to FEATURES"
    ui_foot
    pt_ask " Select option : " REPLY_OPT 6
    case "$REPLY_OPT" in
      1) clear ; clean_all ; pt_enter ;;
      2) clear ; clean_apt ; pt_enter ;;
      3) clear ; clean_journal ; pt_enter ;;
      4) clear ; clean_logs ; pt_enter ;;
      5) clear ; clean_tmp ; pt_enter ;;
      6) timer_toggle ;;
      0|x|X) clear ; menu-system ; return 0 ;;
      *) pt_wrong ;;
    esac
  done
}

# Direct run (systemd timer calls with --auto; interactive run opens the menu)
if [[ "${1:-}" == "--auto" ]]; then
  require_root
  clean_apt
  clean_journal
  clean_tmp
  clean_logs
  exit 0
fi

# Bound the depth: see menu_depth_guard in lib/common.sh. The loop above
# already cannot grow on its own, but this is the second lock - the other
# screens carry it too, and it is what stops a chain of menus started
# without a terminal.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
menu_clean
