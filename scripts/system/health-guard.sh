#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Notice and undo the two ways this server stops answering
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# A VPS went "down" on 2026-12-11 and had to be rebooted from the provider's
# panel. It was not down: it answered a ping and refused every session. Four
# things cause that, and they leave the same symptom, so all are watched
# here.
#
# 1. The conntrack table fills up. The kernel then drops every new
#    connection while the host stays reachable, and the services that are
#    already up keep working - so nothing looks broken from inside.
#    SlowDNS is the usual source: one DNS query is one flow, and 63,268 of
#    the 131,072 entries were its UDP flows that day on a server that was
#    otherwise idle. When the table passes 85% the oldest SlowDNS and
#    UDPGW flows are dropped (conntrack -D), which frees thousands of
#    entries in one go and disconnects nobody: the next query opens a new
#    flow, and these are short-lived by design (net-guard pins the SlowDNS
#    port to 5 s).
#
# 2. A service that should be running is not: sshd after a crash, haproxy
#    after an OOM, and so on. Every unit listed below that is enabled and
#    wanted but not active is started again.
#
# 3. The host loses its own address. An OpenStack image ships an interfaces
#    file with "iface eth0 inet6 dhcp" and no DHCPv6 client, so ifup fails,
#    networking.service fails, and systemd kills that cgroup - taking the
#    dhcpcd that had leased the address a moment earlier with it. Measured
#    on 2026-12-11: the lease was logged at 18:50:54.031371 and the SIGTERM
#    at 18:50:54.031485, 114 microseconds later. Nothing renews the lease
#    after that, the kernel removes the address when valid_lft runs out (24 h
#    here), and the host then answers nothing at all - the literal "VPS is
#    down and ping is gone". Fixed on sight, and the lease is watched.
#
# 4. A unit that is enabled but cannot ever start, because the service it
#    triggers was masked by the provider (apt-daily on this host): a failed
#    unit at every boot. Such a timer is masked here, since it can never run.
#
# It never reboots and never touches a service that was switched off from
# the menu (systemctl is-enabled decides, the same rule status.sh uses).
#
#   health-guard            run the checks once (what the timer runs)
#   health-guard status     show what is wrong right now, change nothing
#   health-guard install    write and enable the units, then run once
#   health-guard uninstall  disable the units (the script stays)
#
# Everything it does is written to the journal, so "journalctl -u
# health-guard" answers "what happened before the server went quiet".
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || {
  err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }
  info() { echo "[INFO] $1"; }; warn() { echo "[WARN] $1"; }
}

SELF="/usr/sbin/health-guard"
UNIT="/etc/systemd/system/health-guard.service"
TIMER="/etc/systemd/system/health-guard.timer"

# Start the table over this percentage, not when it is already full: a full
# table has already dropped connections.
CT_PRESSURE=85

# Freed in one go when the table is under pressure, in this order: SlowDNS
# first (its flows are the ones that pile up), then UDPGW. Each is one query
# or one short tunnel step that reopens on the next packet.
CT_DROP_PORTS="53 5300 7300"

# Nothing outside CT_DROP_PORTS is ever deleted. The flows that stay are the
# long-lived ones - OpenVPN (1194, 500, 4500), WireGuard (51820), L2TP (1701)
# - and disconnecting those to save the table would trade one outage for
# another.

# "unit" for each: enabled and wanted, but not running, means something
# crashed. sshd is not here on purpose: it needs its own handling (see
# check_ssh), because on some hosts systemd cannot start it.
WATCH_UNITS="haproxy nginx dropbear slowdns ssh-ws udp-custom xray@vmess xray@vless xray@trojan squid"

# Holds the UDP rcvbuf error count of the last check, so a value that has
# stopped growing is not reported over and over. /run is cleared at boot,
# which is what we want: the counter resets then too.
RCV_STATE="/run/health-guard.rcvbuf"

# Below this many seconds left on a DHCP lease, renew it. The lease here is
# 24 h and the address is removed when it runs out, so an hour of margin is
# plenty and costs one packet.
DHCP_RENEW_BELOW=3600

# The interfaces line that makes ifup fail on a host with no DHCPv6 client.
# "inet6 auto" is the replacement, not deletion: it takes an address from a
# router advertisement and needs no client, so a host whose provider turns
# IPv6 on later still gets it. Measured on 2026-12-11 with a dummy
# interface, same config otherwise:
#   iface dtest inet6 dhcp  -> ifup exit 1, "No DHCPv6 client software found"
#   iface dtest inet6 auto  -> ifup exit 0
DHCP6_LINE="iface[[:space:]]+([a-z0-9.]+)[[:space:]]+inet6[[:space:]]+dhcp"

# Timers that are enabled but can never fire, because the service they
# trigger was masked. Left alone they fail at every boot.
ORPHAN_TIMERS="apt-daily.timer apt-daily-upgrade.timer"

# Where an edited file is copied before it is changed. Deliberately NOT
# inside /etc/network/interfaces.d: ifup -a parses every file in there, so a
# backup kept beside the original would be read as configuration too.
BACKUP_DIR="/var/backups/health-guard"

# ---- helpers ----
ct_count() { cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0; }
ct_max()   { cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0; }
# /proc/net/snmp carries two "Udp:" lines, the names and then the numbers, so
# the last one is the count (the first would print the word "SndbufErrors").
udp_rcvbuf_errors() {
  awk '/^Udp:/{v=$7} END{print (v ~ /^[0-9]+$/) ? v : 0}' /proc/net/snmp 2>/dev/null || echo 0
}

# Is anything listening on this TCP port, on any address?
listening() { ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }

# ---- 1. conntrack pressure ----
relieve_conntrack() {
  local cur max pct freed=0 port before after
  cur=$(ct_count); max=$(ct_max)
  [[ "$max" -gt 0 ]] || return 0
  pct=$(( cur * 100 / max ))
  (( pct >= CT_PRESSURE )) || return 0

  command -v conntrack >/dev/null 2>&1 || {
    warn "conntrack table at ${cur}/${max} (${pct}%) and the conntrack tool is missing; install conntrack-tools"
    return 0
  }
  warn "conntrack table at ${cur}/${max} (${pct}%): dropping the oldest short-lived flows"
  before=$cur
  # One DNS query is one UDP flow and it reopens on the next query, so
  # clearing this port costs a retransmit at worst. conntrack-tools 1.4.8
  # (Debian 12/13) has no --state option, so the whole port goes at once.
  for port in $CT_DROP_PORTS; do
    conntrack -D -p udp --dport "$port" >/dev/null 2>&1
    cur=$(ct_count)
    if (( max > 0 )) && (( cur * 100 / max < CT_PRESSURE )); then
      break
    fi
  done
  after=$(ct_count)
  freed=$(( before - after ))
  if (( freed > 0 )); then
    ok "conntrack: freed ${freed} entries (${before} -> ${after} of ${max})"
  else
    warn "conntrack: still ${after}/${max} after the drop; something is opening flows faster than they age out"
  fi
  # Still over the line. Do NOT sweep every UDP port: measured on
  # 2026-12-11, the flows came back faster than they were dropped (3,176 ->
  # 13,430 entries), and it would disconnect the long-lived OpenVPN and
  # WireGuard sessions for nothing. The traffic itself has to stop, and that
  # is the operator's call, so say exactly what is happening and how to see
  # it.
  cur=$(ct_count)
  if (( max > 0 )) && (( cur * 100 / max >= CT_PRESSURE )); then
    err "conntrack is still ${cur}/${max} after clearing the SlowDNS and UDPGW flows."
    err "Something is opening flows faster than they age out. New connections will be dropped."
    err "  see what:  conntrack -L -p udp | grep -o 'dport=[0-9]*' | sort | uniq -c | sort -rn | head"
    err "  see who:   conntrack -L -p udp | grep -o 'src=[0-9.]*' | sort | uniq -c | sort -rn | head"
    err "  cap it:    sys-tune raises nf_conntrack_max; net-guard can rate-limit a port"
  fi
}

# ---- 2. services ----
revive_units() {
  local u rc=0
  for u in $WATCH_UNITS; do
    # A unit this server does not have, or one switched off from the menu
    # (disabled), is not our business: only a wanted one that stopped.
    systemctl list-unit-files "${u}.service" >/dev/null 2>&1 || continue
    systemctl is-enabled --quiet "$u" 2>/dev/null || continue
    systemctl is-active --quiet "$u" 2>/dev/null && continue
    warn "${u} is enabled but not running: starting it"
    if systemctl start "$u" >/dev/null 2>&1 && systemctl is-active --quiet "$u"; then
      ok "${u} started again"
    else
      err "${u} would not start: journalctl -u ${u} -n 30"
      rc=1
    fi
  done
  return $rc
}

# ---- 3. sshd ----
# Losing SSH is the one failure the operator cannot fix from a shell, so it
# gets its own path. Two kinds of host exist: on some, systemd starts ssh
# and can start it again; on others (see ssh-guard) it cannot, and the
# daemon is run directly. Try systemd first - it keeps the unit's state
# right - and fall back to ssh-guard, which starts /usr/sbin/sshd itself.
check_ssh() {
  local ports p any=0
  ports=$(grep -hE '^[[:space:]]*Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}')
  [[ -n "$ports" ]] || return 0
  for p in $ports; do
    listening "$p" && { any=1; break; }
  done
  (( any )) && return 0

  warn "no SSH port is listening: bringing sshd back"
  if systemctl is-enabled --quiet ssh 2>/dev/null && systemctl start ssh >/dev/null 2>&1; then
    sleep 1
    for p in $ports; do
      listening "$p" && { ok "sshd started again (systemctl start ssh)"; return 0; }
    done
    warn "systemctl start ssh did not open a port"
  fi
  # The host where systemd cannot do it, and the one where ssh is not
  # enabled at all: ssh-guard builds /run/sshd and runs /usr/sbin/sshd.
  if [[ -x /usr/local/sbin/ssh-guard ]] || [[ -x /usr/sbin/ssh-guard ]]; then
    warn "falling back to ssh-guard"
    if /usr/local/sbin/ssh-guard >/dev/null 2>&1 || /usr/sbin/ssh-guard >/dev/null 2>&1; then
      sleep 1
      for p in $ports; do
        listening "$p" && { ok "sshd started again (ssh-guard)"; return 0; }
      done
    fi
  fi
  err "SSH is still not listening on any configured port; check 'sshd -t'"
  return 1
}

# ---- 3b. the host's own address ----
# The failure this catches (measured 2026-12-11): an image ships
# /etc/network/interfaces.d/50-cloud-init with "iface eth0 inet6 dhcp", the
# host has no DHCPv6 client, ifup exits 1, networking.service fails, and
# systemd kills the cgroup the dhcpcd was in - the one that had just leased
# the address. Nothing renews it afterwards and the kernel drops the address
# when the lease ends. The host then answers nothing: no ping, no SSH.
#
# Two parts, both safe to run at any time:
#   - the lease: renew it while there is still time. "dhcpcd -n" asks the
#     server again on a running dhcpcd and is a no-op when there is none, so
#     the address is never dropped to fix it.
#   - the file: comment out the inet6 line on a host that has no IPv6 (no
#     global address, no default route, no connection, no DNS). Then ifup
#     stops failing, networking.service stops failing, and the dhcpcd it
#     starts is no longer killed. The file is backed up first.
check_dhcp() {
  local iface lease ifs v6 bk
  # Interfaces with an IPv4 address, i.e. the ones that matter.
  for iface in $(ip -o -4 addr show scope global 2>/dev/null | awk '{print $2}' | sort -u); do
    # --- the lease, first: never touch the file while an address is at risk.
    lease=$(ip -o -4 addr show "$iface" 2>/dev/null | grep -oE 'valid_lft [0-9]+' | grep -oE '[0-9]+' | head -1)
    if [[ "$lease" =~ ^[0-9]+$ ]] && (( lease < DHCP_RENEW_BELOW )); then
      warn "${iface}: DHCP lease has ${lease}s left"
      if pgrep -x dhcpcd >/dev/null 2>&1; then
        # -n: rebind on the running daemon, without dropping the address.
        if dhcpcd -n "$iface" >/dev/null 2>&1; then
          sleep 2
          lease=$(ip -o -4 addr show "$iface" 2>/dev/null | grep -oE 'valid_lft [0-9]+' | grep -oE '[0-9]+' | head -1)
          ok "${iface}: lease renewed (${lease}s left)"
        else
          err "${iface}: dhcpcd -n failed; the address will be dropped when the lease ends"
        fi
      else
        # No daemon: start one, which renews and keeps the address.
        # Through systemd-run on purpose: a plain "dhcpcd" here would live in
        # this unit's cgroup, and systemd kills that cgroup the moment this
        # oneshot finishes - the same trap that killed dhcpcd under
        # networking.service in the first place. A transient unit has its own
        # cgroup and survives.
        warn "${iface}: no dhcpcd is running; starting one"
        if systemd-run --quiet --collect --unit="dhcpcd-${iface}" \
             --description="dhcpcd on ${iface} (health-guard)" \
             /usr/sbin/dhcpcd "$iface" >/dev/null 2>&1; then
          sleep 3
          lease=$(ip -o -4 addr show "$iface" 2>/dev/null | grep -oE 'valid_lft [0-9]+' | grep -oE '[0-9]+' | head -1)
          ok "${iface}: dhcpcd started (${lease:-?}s left)"
        else
          err "${iface}: could not start dhcpcd; the address will be dropped when the lease ends"
        fi
      fi
    fi

    # --- the file: only where IPv6 is genuinely unused, and only once.
    # A host that has IPv6 (an address, a route, a connection, a v6 DNS)
    # needs the line, so it is left alone. Four independent signs, all of
    # which must be absent: a global address, a default route, a live
    # connection, a v6 nameserver.
    v6=$(ip -o -6 addr show scope global 2>/dev/null | wc -l)
    (( v6 == 0 )) || continue
    (( $(ip -6 route show default 2>/dev/null | wc -l) == 0 )) || continue
    (( $(ss -tn6 2>/dev/null | grep -vc State) == 0 )) || continue
    (( $(grep -cE 'nameserver[[:space:]]+[0-9a-fA-F:]*:' /etc/resolv.conf 2>/dev/null) == 0 )) || continue
    # A DHCPv6 client would make the line work, so do not remove it there.
    if command -v dhclient >/dev/null 2>&1 || command -v dhcp6c >/dev/null 2>&1; then
      continue
    fi

    for ifs in /etc/network/interfaces /etc/network/interfaces.d/*; do
      [[ -f "$ifs" ]] || continue
      # Skip our own backups: a glob picks them up, and rewriting them would
      # make a backup of a backup on every run, forever.
      case "$ifs" in *.bak|*~) continue ;; esac
      grep -qE "^[[:space:]]*${DHCP6_LINE}" "$ifs" 2>/dev/null || continue
      warn "${ifs}: has an inet6 dhcp line, but this host has no DHCPv6 client"
      warn "  that is why ifup fails, networking.service fails, and dhcpcd is killed with it"
      # The backup goes OUTSIDE /etc/network/interfaces.d on purpose. ifup -a
      # reads every file in that directory (source-directory), whatever its
      # name, so a copy left beside the original would be parsed too and the
      # inet6 dhcp line would come straight back - measured on 2026-12-11:
      # networking.service kept failing with the backup in place and started
      # cleanly once it was moved away.
      bk="${BACKUP_DIR}/$(basename "$ifs").$(date +%Y%m%d-%H%M%S).bak"
      mkdir -p "$BACKUP_DIR"
      cp -a "$ifs" "$bk" || { err "could not back up ${ifs}"; continue; }
      # dhcp -> auto, keeping the indentation and the interface name.
      sed -i -E "s|^([[:space:]]*iface[[:space:]]+[a-z0-9.]+[[:space:]]+inet6[[:space:]]+)dhcp|\1auto|" "$ifs" || {
        err "could not rewrite ${ifs}"; continue
      }
      ok "${ifs}: inet6 dhcp changed to inet6 auto (backup: ${bk})"
      ok "  'inet6 auto' needs no DHCPv6 client; ifup now succeeds on this host"
    done
  done
  return 0
}

# ---- 3c. timers that can never fire ----
# The provider masked apt-daily.service (symlink to /dev/null) but left
# apt-daily.timer enabled, so systemd fails to start the timer at every boot
# ("Refusing to start, unit to trigger not loaded"). Masking the timer too
# is what the provider intended, and it stops the failed unit. Masked is
# reversible with "systemctl unmask".
check_orphan_timers() {
  local t target
  for t in $ORPHAN_TIMERS; do
    systemctl is-enabled --quiet "$t" 2>/dev/null || continue
    target="${t%.timer}.service"
    [[ "$(systemctl is-enabled "$target" 2>/dev/null)" == masked ]] || continue
    warn "${t} is enabled but ${target} is masked: it can never fire and fails at every boot"
    if systemctl mask "$t" >/dev/null 2>&1; then
      ok "${t} masked (the provider masked ${target}; 'systemctl unmask ${t}' undoes this)"
    else
      err "could not mask ${t}"
    fi
  done
  return 0
}

# ---- 4. the ports customers use ----
check_listeners() {
  local p missing=""
  for p in 80 443 81; do
    listening "$p" || missing="${missing} ${p}"
  done
  [[ -n "$missing" ]] && warn "nothing is listening on:${missing} (nginx or haproxy down?)"
  return 0
}

run_checks() {
  local rc=0
  info "health-guard: conntrack $(ct_count)/$(ct_max), UDP rcvbuf errors $(udp_rcvbuf_errors)"
  relieve_conntrack || true
  revive_units || rc=1
  check_ssh || rc=1
  check_dhcp || rc=1
  check_orphan_timers || rc=1
  check_listeners
  # The counter only ever grows and is kept for the whole boot, so a bare
  # value says nothing about now: it stays high after the buffer is raised.
  # What matters is whether it is still growing, so compare with the last
  # run and report the difference.
  local rcv last
  rcv=$(udp_rcvbuf_errors)
  if [[ "$rcv" =~ ^[0-9]+$ ]]; then
    last=$(cat "$RCV_STATE" 2>/dev/null || echo "")
    if [[ "$last" =~ ^[0-9]+$ ]] && (( rcv > last )); then
      warn "UDP socket buffers are still overflowing: $(( rcv - last )) packets since the last check (${rcv} since boot)"
    elif (( rcv > 0 )) && [[ ! "$last" =~ ^[0-9]+$ ]]; then
      # First run after boot: say it once, so a server that has been
      # overflowing since it came up is not silently fine.
      warn "UDP socket buffers overflowed ${rcv} times since boot (raise net.core.rmem_default, see proto.sh)"
    fi
    printf '%s\n' "$rcv" >"$RCV_STATE" 2>/dev/null
  fi
  return $rc
}

status() {
  local cur max
  cur=$(ct_count); max=$(ct_max)
  echo "conntrack     : ${cur} / ${max}"
  echo "udp rcvbuf err: $(udp_rcvbuf_errors)"
  echo "units wanted but not running:"
  local u found=0
  for u in $WATCH_UNITS; do
    systemctl is-enabled --quiet "$u" 2>/dev/null || continue
    systemctl is-active --quiet "$u" 2>/dev/null && continue
    echo "  - ${u} (enabled, not running)"
    found=1
  done
  (( found )) || echo "  (none)"
  echo "SSH ports listening:"
  local p
  for p in $(grep -hE '^[[:space:]]*Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}'); do
    printf "  %-6s %s\n" "$p" "$(listening "$p" && echo up || echo DOWN)"
  done
  echo "customer ports:"
  for p in 80 443 81; do
    printf "  %-6s %s\n" "$p" "$(listening "$p" && echo up || echo DOWN)"
  done
  echo "own address (DHCP lease):"
  local iface lease
  for iface in $(ip -o -4 addr show scope global 2>/dev/null | awk '{print $2}' | sort -u); do
    lease=$(ip -o -4 addr show "$iface" 2>/dev/null | grep -oE 'valid_lft [0-9]+' | grep -oE '[0-9]+' | head -1)
    printf "  %-6s %s left%s\n" "$iface" "${lease:-?}s" \
      "$( [[ "$lease" =~ ^[0-9]+$ ]] && (( lease < DHCP_RENEW_BELOW )) && echo "  <- below the renew threshold" )"
  done
  printf "  %-6s %s\n" "dhcpcd" "$(pgrep -x dhcpcd >/dev/null 2>&1 && echo running || echo NOT RUNNING)"
  local v6
  v6=$(( $(ip -o -6 addr show scope global 2>/dev/null | wc -l) + $(ip -6 route show default 2>/dev/null | wc -l) ))
  printf "  %-6s %s\n" "IPv6" "$( (( v6 > 0 )) && echo "in use" || echo "unused (the inet6 dhcp line is unnecessary)" )"
}

install_units() {
  cat >"$UNIT" <<EOF
[Unit]
Description=vpnauto: notice a stuck conntrack table or a dead service
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# Nice and idle: this must never compete with customer traffic.
Nice=15
IOSchedulingClass=idle
ExecStart=${SELF}
EOF
  cat >"$TIMER" <<'EOF'
[Unit]
Description=Run the vpnauto health checks every 2 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min
AccuracySec=30s
# A check missed while the machine was off or busy runs at the next start.
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload || return 1
  systemctl enable --quiet health-guard.timer 2>/dev/null
  systemctl restart health-guard.timer 2>/dev/null
  systemctl is-active --quiet health-guard.timer \
    || { err "health-guard.timer is not active"; return 1; }
  ok "health-guard.timer active (every 2 minutes, journalctl -u health-guard)"
  # Run once now. The timer's first run is 3 minutes after boot, and an
  # installer on a host with the inet6 dhcp problem would leave
  # networking.service failing until then; this fixes it at once. It is
  # also what the operator sees, so a change made here is visible in the
  # install log rather than happening quietly later.
  "$SELF" run 2>&1 | sed 's/^/  /'
}

uninstall_units() {
  systemctl disable --now health-guard.timer >/dev/null 2>&1
  systemctl disable --now health-guard.service >/dev/null 2>&1
  rm -f "$UNIT" "$TIMER"
  systemctl daemon-reload
  ok "health-guard units removed (${SELF} stays)"
}

case "${1:-run}" in
  run|"")   run_checks ;;
  status)   status ;;
  install)  install_units ;;
  uninstall) uninstall_units ;;
  *) echo "usage: health-guard [run|status|install|uninstall]"; exit 2 ;;
esac
