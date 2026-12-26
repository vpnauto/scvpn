#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SSH rescue guard: brings sshd back if it is not listening,
#              and keeps customers to tunnels on OpenSSH (tunnel_only)
#              Installed to /usr/sbin/ssh-guard by install.sh, run at the
#              end of the install, on every boot (ssh-guard.timer) and by
#              menu-update after an update.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# NOTE: this file is the single source of truth. install.sh installs this copy
# (from the checkout, or from raw.githubusercontent when run standalone).
# Do not keep a second copy of this logic inside install.sh.
# Rescue net: run a couple of minutes after the install and on every boot.
# The real test is "is something listening on one of sshd's ports", not "is
# the unit active": on some provider images sshd runs outside systemd, where
# the unit is inactive/disabled while SSH works fine. Asking the unit would
# then neither detect a real outage nor fix one. Every configured port
# counts, not just 22: an admin who moved OpenSSH off 22 had it restarted
# twice, its systemd-managed listener killed and a stray sshd started
# outside systemd on every boot and update.
#
# Installed by install.sh. Nothing else on the host writes /run/sshd, which
# is why a plain sshd restart fails with "Missing privilege separation
# directory: /run/sshd" after every reboot on those images.
mkdir -p /run/sshd 2>/dev/null
chmod 0755 /run/sshd 2>/dev/null
# sshd's ports: its effective config (Port lines, drop-ins, ListenAddress
# with a port); sshd_config's Port lines when sshd cannot tell (a rejected
# config); 22 when neither names one.
ssh_ports() {
  local p
  p=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null \
        | awk '$1 == "port" {print $2} $1 == "listenaddress" {sub(/.*:/, "", $2); print $2}')
  [[ -n "$p" ]] || p=$(awk 'tolower($1) == "port" {print $2}' /etc/ssh/sshd_config 2>/dev/null)
  [[ -n "$p" ]] || p=22
  # shellcheck disable=SC2086 # one port per word
  printf '%s\n' $p | grep -E '^[0-9]{1,5}$' | sort -nu
}
ssh_ok() {
  local re; re=$(ssh_ports | paste -sd'|' -)
  [[ -n "$re" ]] || re=22
  ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.](${re})\$"
}
under_systemd() { [[ -d /run/systemd/system ]] && ! grep -qa 'container=' /proc/1/environ 2>/dev/null; }
# systemd runs sshd (ssh.service, or sshd.service on other distributions).
unit_active() {
  under_systemd && { systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; }
}

# The config is only worth reverting when sshd itself rejects it. "sshd -t"
# alone is not a good test: it also prints "Missing privilege separation
# directory", which the mkdir above has just fixed and which has nothing to do
# with the file's content. "sshd -T" prints the effective config, so its
# stderr carries real complaints only - and it also catches a config that
# "sshd -t" accepts but the sshd.service unit cannot start.
config_ok() {
  command -v sshd >/dev/null 2>&1 || return 0
  # The exit status: a deprecated option only prints a warning.
  # "sshd -T" is enough on its own. Measured 2026-12-11: it rejects the same
  # files "sshd -t" rejects (a Port inside a Match block, an unusable
  # ListenAddress), and it needs /run/sshd just as "sshd -t" does - which
  # this script creates before asking. Asking both would add nothing.
  sshd -T -C user=root,host=localhost,addr=127.0.0.1 >/dev/null 2>&1
}

# sshd takes at most 16 listen sockets and every "Port" line costs two (IPv4
# and IPv6). More lines than that make it refuse to start with "fatal: Too
# many listen sockets", and "sshd -t" does not catch it. Restoring the backup
# in that case would not help either, because the backup has the same lines,
# so the extra Port lines are trimmed first, newest ones last kept.
sockets_ok() {
  local n
  # Every address sshd would listen on (Port lines of the drop-ins and
  # ListenAddress included); the Port lines alone when sshd cannot tell.
  n=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null | grep -c '^listenaddress ')
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then (( n <= 16 )); return; fi
  n=$(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null)
  (( ${n:-0} <= 8 ))
}

# Port lines are rewritten in place, where the first one already stood, and
# never appended to the end of the file. Appending looks harmless and is not:
# a "Match" block anywhere in sshd_config would then swallow the Port lines,
# and sshd refuses to start with "Directive 'Port' is not allowed within a
# Match block" - the one failure that leaves no way back in. Measured
# 2026-12-11 on a copy: Port appended after a Match block -> sshd -t exit
# 255. There is no Match block in the main file today, so this was a trap
# waiting for the first one, not a live fault.
trim_extra_ports() {
  local n; n=$(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config 2>/dev/null || echo 0)
  (( n <= 8 )) && return 0
  local p
  # keep port 22 unconditionally, then the first configured ones
  local lines; lines=$(grep -E '^Port[[:space:]]' /etc/ssh/sshd_config | awk '{print $2}')
  local out="22" c=1
  for p in $lines; do
    [[ "$p" == "22" ]] && continue
    (( c >= 8 )) && break
    out="$out $p"; c=$(( c + 1 ))
  done
  grep -qE '^Port[[:space:]]+22$' /etc/ssh/sshd_config || out="22 $out"

  # A copy to fall back on, and a place to build the new file, so the real
  # one is replaced in a single move and never left half-written.
  local bak="/etc/ssh/sshd_config.bak-ssh-guard" tmp="/etc/ssh/sshd_config.new-ssh-guard"
  cp -a /etc/ssh/sshd_config "$bak" 2>/dev/null || {
    logger -t ssh-guard "trim: could not back up sshd_config; leaving it alone"
    return 0
  }
  # Rewrite the Port lines at the position of the first one, drop the rest.
  local first; first=$(grep -nE '^Port[[:space:]]' /etc/ssh/sshd_config | head -1 | cut -d: -f1)
  # The "|| true" is not decoration. grep -v exits 1 when it filters out every
  # line, and that happens whenever the file holds nothing but Port lines -
  # which is exactly this host. Without it the group would look like it had
  # failed, the new file would be deleted, and the trim would silently do
  # nothing (measured 2026-12-11: 12 Port lines stayed 12, while the same
  # function trimmed correctly as soon as one non-Port line was present).
  {
    head -n "$(( first - 1 ))" /etc/ssh/sshd_config
    for p in $out; do echo "Port $p"; done
    tail -n "+$(( first + 1 ))" /etc/ssh/sshd_config | grep -vE '^Port[[:space:]]' || true
  } >"$tmp" 2>/dev/null
  [[ -s "$tmp" ]] || { rm -f "$tmp"; return 0; }

  # Only accept it when sshd does: the whole point is that the host still
  # answers on SSH afterwards.
  if ! sshd -t -f "$tmp" >/dev/null 2>&1; then
    logger -t ssh-guard "trim: the rewritten sshd_config is not accepted by sshd; keeping the old one"
    rm -f "$tmp"
    return 0
  fi
  chmod --reference=/etc/ssh/sshd_config "$tmp" 2>/dev/null
  mv -f "$tmp" /etc/ssh/sshd_config || { rm -f "$tmp"; return 0; }
  logger -t ssh-guard "trimmed Port lines to $(grep -cE '^Port[[:space:]]' /etc/ssh/sshd_config) (sshd socket limit, backup: $bak)"
  return 0
}

# ---- OpenSSH: customers get tunnels only ----
# Customers (every account but root) keep local forwarding (-L, -D: what
# the VPN apps use) and get nothing else: no listening ports here (-R: one
# could take an internal port while Xray restarts), no Unix socket, agent,
# X11 or tun forwarding. Where root may log in with a password at all, it
# may not from this server itself (loopback, its own addresses) or from the
# OpenVPN customers' subnets: customers' tunnels come from there, so
# guessing root's password through one gets nowhere (a key still works).
# systemd's local sshd socket (a login there has no address) is masked;
# nothing in this panel uses it. The file is rewritten only when something
# changed, and sshd reloaded (sessions stay) only when "sshd -t" accepts
# the result; otherwise the old file is put back.
DROPIN=/etc/ssh/sshd_config.d/90-vpnauto-guard.conf
# stdin: addresses or networks, one per line -> "NET,NET" collapsed.
collapse_nets() {
  python3 -I -c '
import ipaddress, sys
nets = []
for line in sys.stdin:
    try:
        nets.append(ipaddress.ip_network(line.strip(), strict=False))
    except ValueError:
        pass
out = []
for v in (4, 6):
    out += ipaddress.collapse_addresses(n for n in nets if n.version == v)
print(",".join(str(n) for n in out))
' 2>/dev/null
}
sshd_reload() {
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null && return 0
  local p; p=$(cat /run/sshd.pid 2>/dev/null)
  [[ "$p" =~ ^[0-9]+$ && "$(cat "/proc/${p}/comm" 2>/dev/null)" == sshd ]] && kill -HUP "$p" 2>/dev/null
  return 0
}
tunnel_only() {
  command -v sshd >/dev/null 2>&1 && [[ -f /etc/ssh/sshd_config ]] || return 0
  grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config || return 0
  local g own vpn new old=""
  # Root's setting for everyone else decides (this file never matches the
  # address asked about). Anything stricter than "yes" already stops
  # password guessing. sshd unable to answer: nothing is changed.
  g=$(sshd -T -C user=root,host=vpnauto-check,addr=192.0.2.1,laddr=192.0.2.2,lport=22 2>/dev/null \
        | awk '$1 == "permitrootlogin" {print $2}')
  [[ -n "$g" ]] || return 0
  new=$(printf '%s\n' "# vpnauto (ssh-guard): customers get tunnels only; no root" \
          "# password login from this server itself. Rewritten by ssh-guard." \
          "Match User *,!root" "    AllowTcpForwarding local" "    AllowStreamLocalForwarding no" \
          "    X11Forwarding no" "    AllowAgentForwarding no" "    PermitTunnel no")
  if [[ "$g" == yes ]]; then
    own=$(ip -o addr show scope global 2>/dev/null | grep -v ' temporary' | awk '{sub(/\/.*/, "", $4); print $4}' | sort -u | paste -sd, -)
    # The OpenVPN subnets from the running tun devices and from the server
    # configs ("server 10.9.0.0 255.255.255.0"), so a server not up yet
    # counts as well.
    vpn=$( { ip -o addr show 2>/dev/null | awk '$2 ~ /^tun/ {print $4}'
             awk '$1 == "server" && NF >= 3 {print $2 "/" $3}' /etc/openvpn/server/*.conf 2>/dev/null; } | collapse_nets)
    own="${own}${vpn:+${own:+,}${vpn}}"
    new+=$'\n'"Match Address 127.0.0.0/8,::1${own:+,${own}}"$'\n'"    PermitRootLogin prohibit-password"
  fi
  [[ -f "$DROPIN" ]] && old=$(cat "$DROPIN")
  if [[ "$old" != "$new" ]]; then
    mkdir -p "${DROPIN%/*}"
    printf '%s\n' "$new" >"$DROPIN"; chmod 644 "$DROPIN"
    if sshd -t >/dev/null 2>&1; then
      sshd_reload
    else
      if [[ -n "$old" ]]; then printf '%s\n' "$old" >"$DROPIN"; else rm -f "$DROPIN"; fi
      logger -t ssh-guard "sshd refused the tunnel-only rules; left as they were"
    fi
  fi
  if under_systemd && [[ ! -L /etc/systemd/system/sshd-unix-local.socket ]] \
     && systemctl cat sshd-unix-local.socket >/dev/null 2>&1; then
    systemctl mask --now sshd-unix-local.socket >/dev/null 2>&1
  fi
  return 0
}

if ssh_ok; then tunnel_only; exit 0; fi

# 1) The unit may just be stopped (or never enabled). Try it first.
if under_systemd; then
  systemctl unmask ssh sshd >/dev/null 2>&1
  systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1
  systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1
  sleep 2
  ssh_ok && { logger -t ssh-guard "sshd restarted through its unit"; exit 0; }

  # The unit did not help and the config is fine: the unit itself is the
  # problem, so further systemctl attempts are pointless. Go straight to the
  # direct start below instead of needlessly throwing away a good config.
  if config_ok; then
    ssh_ok && exit 0
  fi
fi

# 2) Still down AND the config is actually rejected: put the known-good one
# back. Never touch a healthy sshd_config (the earlier guard did, which is how
# a working install ended up with bare OpenSSH defaults: no Port lines, no
# Banner; port 22 survived only through systemd socket activation).
# Too many Port lines is not a broken config in the usual sense: the file is
# fine, there are just more ports than sshd can open. Trim instead of
# reverting, otherwise the (good) config is replaced by an older good one and
# the extra ports silently disappear.
if ! sockets_ok; then
  trim_extra_ports
fi

if ! config_ok; then
  for bak in /etc/ssh/sshd_config.vpnauto.bak /etc/ssh/sshd_config.dpkg-old \
             /etc/ssh/sshd_config.orig /etc/ssh/sshd_config.bak-vpnauto; do
    if [[ -f "$bak" ]]; then
      cp -f "$bak" /etc/ssh/sshd_config
      logger -t ssh-guard "sshd_config was rejected; restored $bak"
      break
    fi
  done
  grep -qE '^Port[[:space:]]+22$' /etc/ssh/sshd_config 2>/dev/null || echo 'Port 22' >>/etc/ssh/sshd_config
  mkdir -p /run/sshd 2>/dev/null
fi
if under_systemd; then
  systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1
fi
sleep 2
ssh_ok && exit 0

# 3) Last resort, so the operator is never locked out: start sshd directly.
# A plain login task has no controlling terminal and double-forks itself, so
# it survives this script exiting. The next reboot uses the unit again.
#
# Only kill a running sshd when the config is fine; if it is broken, stopping
# the working daemon first would turn a restart problem into a lockout. In
# that case sshd is asked to reload instead (it keeps serving if it refuses).
# Never while systemd runs it: SIGTERM ends ssh.service cleanly (no
# Restart=on-failure), and the stray sshd started below would hold the
# ports a later "systemctl restart ssh" needs.
if unit_active; then
  logger -t ssh-guard "ssh.service is active but none of sshd's ports ($(ssh_ports | paste -sd' ' -)) listens; left to systemd"
  exit 1
fi
if pgrep -x sshd >/dev/null 2>&1; then
  if config_ok; then
    # The listener only: before OpenSSH 9.8 every login session is also
    # named "sshd", and the admin's own session must survive.
    lp=$(cat /run/sshd.pid 2>/dev/null)
    [[ "$lp" =~ ^[0-9]+$ && "$(cat "/proc/${lp}/comm" 2>/dev/null)" == sshd ]] || lp=$(pgrep -o -x sshd)
    [[ -n "$lp" ]] && kill "$lp" >/dev/null 2>&1
    sleep 1
  else
    kill -HUP "$(pgrep -o -x sshd)" >/dev/null 2>&1
    sleep 2
    ssh_ok && { logger -t ssh-guard "sshd kept running (config rejected, reload not applied)"; exit 0; }
  fi
fi
# Under systemd, ssh-guard itself runs in a short-lived job (ssh-guard.service,
# vpnauto-autoupdate, vpnauto-post-update): when that job ends systemd kills every
# process it started, a setsid sshd included, so the rescue sshd gets a
# transient unit of its own. setsid stays for hosts without systemd.
started=0
if under_systemd && command -v systemd-run >/dev/null 2>&1; then
  systemctl stop vpnauto-rescue-sshd.service >/dev/null 2>&1
  systemctl reset-failed vpnauto-rescue-sshd.service >/dev/null 2>&1
  systemd-run --quiet --collect --unit=vpnauto-rescue-sshd \
    --description="sshd started by ssh-guard (rescue)" /usr/sbin/sshd -D >/dev/null 2>&1 && started=1
fi
(( started )) || setsid /usr/sbin/sshd >/dev/null 2>&1 || command sshd >/dev/null 2>&1
sleep 2
if ssh_ok; then
  logger -t ssh-guard "sshd started directly (systemd unit is not usable on this host)"
  exit 0
fi
logger -t ssh-guard "could not restore sshd; manual fix required"
exit 1
