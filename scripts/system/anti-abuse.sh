#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Anti-abuse: stop port scans, floods and spam from the box
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
#
# WHAT THIS STOPS
#   * Port scans and floods leaving the box (TCP SYN and UDP), by rate per
#     destination host and per destination port.
#   * Traffic to ports that only ever bring abuse (23 telnet, 445 SMB,
#     11211 memcached, ...).
#   * SMTP (25) when the owner wants it shut, so the box cannot be used to
#     send spam.
#
# WHAT IT DELIBERATELY DOES NOT STOP
#   * BitTorrent. The owner's call, 2026-12-11: the plan's bandwidth is
#     unlimited, so peer-to-peer traffic is wanted and blocking it would
#     work against the product. There is still a setting for it
#     (anti-abuse torrent block) for a host that must not carry it, but the
#     default here is allow.
#   * Anything on the customer-facing ports (SSH, web, DNS, the tunnels).
#     Rate-limiting those would throttle the service itself.
#
# WHY NOT THE OLD VERSION (bbfeb21, removed 2026-12-08)
#   Its rules used "-m connbytes" to look only at the first packets of a
#   flow. That match is NOT available on every kernel: measured 2026-12-11
#   on 124.158.117.227 (kernel 6.12.43+deb13-amd64), "connbytes" is
#   rejected while hashlimit, string, multiport and conntrack are all
#   accepted. Loading a ruleset that uses it fails as a whole, so the whole
#   anti-abuse was silently absent. This version is built from matches that
#   were verified present, and it checks each part before loading it (see
#   ab_load_fam) so one unsupported match can never take the rest down.
#
set -u

SELF=/usr/sbin/anti-abuse
CHAIN=VPNAUTO-ABUSE
AB_CONF=/usr/sbin/vpnauto/anti-abuse.conf
AB_UNIT=/etc/systemd/system/vpnauto-anti-abuse.service
AB_DROPIN=/etc/systemd/system/nftables.service.d/vpnauto-anti-abuse.conf

C_R=$'\e[0;31m'; C_G=$'\e[0;32m'; C_Y=$'\e[1;33m'; C_N=$'\e[0m'
err(){ echo "${C_R}[ERROR]${C_N} $*"; }
ok(){  echo "${C_G}[OK]${C_N} $*"; }
warn(){ echo "${C_Y}[WARN]${C_N} $*"; }

# Never rate-limited: the ports the service itself runs on. Web (80, 443,
# 8080, 8443), DNS (53, 853 over TLS: many customers share one resolver),
# and for UDP: DNS, NTP and QUIC. The SSH ports are added by ab_free_tcp
# below - they are read from the running configuration, because this panel
# lets the owner add and move them and a list written here would go stale.
TCP_FREE_BASE="53,80,443,853,8080,8443"
UDP_FREE="53,123,443"

# ab_free_tcp: TCP_FREE_BASE plus every port sshd and dropbear listen on.
#
# Rate-limiting a customer's own SSH session throttles the service itself,
# and the ports are not fixed: measured 2026-12-11 on 124.158.117.227, sshd
# answers on 22, 222, 444, 555, 777, 2222, 2269 and 3303, and the panel
# changes them. Reading them here keeps the rule right after every change;
# the earlier version of this file only had the service ports, so all eight
# were inside the limit.
ab_free_tcp() {
  local p ports=""
  if command -v sshd >/dev/null 2>&1; then
    while read -r p; do [[ "$p" =~ ^[0-9]+$ ]] && ports+="${p},"; done < <(
      sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
  fi
  # Port lines of the config files too: "sshd -T" reports what the daemon
  # resolved, which is empty when it cannot run (a broken config, a chroot).
  local f
  for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    [[ -f "$f" ]] || continue
    while read -r p; do [[ "$p" =~ ^[0-9]+$ ]] && ports+="${p},"; done < <(
      awk 'tolower($1) == "port" {print $2}' "$f" 2>/dev/null)
  done
  # Dropbear keeps its ports in one line: "DROPBEAR_PORT=143 DROPBEAR_EXTRA_ARGS=..."
  for f in /etc/default/dropbear /etc/conf.d/dropbear; do
    [[ -f "$f" ]] || continue
    while read -r p; do [[ "$p" =~ ^[0-9]+$ ]] && ports+="${p},"; done < <(
      sed -n 's/.*DROPBEAR_PORT=\([0-9]\+\).*//p; s/.*-p[[:space:]]\+\([0-9]\+\).*//p' "$f" 2>/dev/null)
  done
  # The same port arrives from more than one place (sshd -T AND the config
  # file AND dropbear), so the list is sorted and de-duplicated. Without
  # this it held 22 entries instead of 14, which broke the 15-port limit of
  # "multiport" and made the whole "scan" part unloadable - measured
  # 2026-12-11, right after this function was added.
  local all n
  all=$(printf '%s,%s' "$TCP_FREE_BASE" "$ports" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -un | paste -sd,)

  # "multiport" takes at most 15 ports, and a ruleset that breaks the limit
  # is rejected as a whole - which would leave no anti-abuse at all. The
  # list is therefore cut to 15 and the owner is told.
  n=$(printf '%s' "$all" | tr ',' '\n' | wc -l)
  if (( n > 15 )); then
    warn "ab_free_tcp: ${n} ports, multiport takes 15; the rest stay inside the limit."
    all=$(printf '%s' "$all" | tr ',' '\n' | head -n 15 | paste -sd,)
  fi
  printf '%s' "$all"
}
# Ports that only bring abuse.
RISKY_TCP="23,2323,135,139,445,11211"
RISKY_UDP="19,111,137,138,161,389,1900,11211"

[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

# A setting from the file (never sourced): KEY, allowed values, default.
ab_get() {
  local key="$1" allowed="$2" def="$3" v=""
  [[ -f "$AB_CONF" ]] && v=$(sed -n "s/^${key}=//p" "$AB_CONF" 2>/dev/null | head -n 1 | tr -d '[:space:]')
  case " $allowed " in *" $v "*) printf '%s' "$v" ;; *) printf '%s' "$def" ;; esac
}
ab_on()         { [[ "$(ab_get ABUSE "on off" on)" == on ]]; }
ab_smtp_block() { [[ "$(ab_get SMTP "open block" open)" == block ]]; }
# Default ALLOW: see the header. The owner's bandwidth is unlimited.
ab_torrent_block() { [[ "$(ab_get TORRENT "allow block" allow)" == block ]]; }
ab_set() {
  local key="$1" val="$2"
  mkdir -p "${AB_CONF%/*}"
  [[ -f "$AB_CONF" ]] || : >"$AB_CONF"
  grep -v "^${key}=" "$AB_CONF" >"${AB_CONF}.tmp" 2>/dev/null || : >"${AB_CONF}.tmp"
  printf '%s=%s\n' "$key" "$val" >>"${AB_CONF}.tmp"
  mv -f "${AB_CONF}.tmp" "$AB_CONF"
  chmod 600 "$AB_CONF" 2>/dev/null
}

# ab_rules FAMILY PART: just the "-A" rule lines for one part, no table
# header. Kept separate from the header so the parts can be tested one by
# one and then put together in one ruleset.
ab_rules() {
  local fam="$1" part="$2" icmp="icmp --icmp-type echo-request" s tcpfree
  tcpfree="$(ab_free_tcp)"
  [[ "$fam" == 6 ]] && icmp="ipv6-icmp --icmpv6-type echo-request"
  local new="-m conntrack --ctstate NEW"
  local hl="-m hashlimit --hashlimit-htable-expire 10000"

  case "$part" in
    ports)
      echo "-A ${CHAIN} -p tcp -m multiport --dports ${RISKY_TCP} ${new} -m comment --comment vpnauto-risky -j DROP"
      echo "-A ${CHAIN} -p udp -m multiport --dports ${RISKY_UDP} ${new} -m comment --comment vpnauto-risky -j DROP"
      if ab_smtp_block; then
        echo "-A ${CHAIN} -p tcp --dport 25 ${new} -m comment --comment vpnauto-smtp -j REJECT --reject-with tcp-reset"
      fi
      ;;
    scan)
      # Rate limits. The free ports are excluded, so the service's own
      # traffic never meets these rules. "dstip" stops one host flooding
      # many destinations; "dstport" stops many sources hitting one port.
      #
      # THE LIMITS ARE DELIBERATELY GENEROUS, and this is why. The panel is
      # a proxy: Xray and the SSH tunnels make outbound connections on the
      # customers' behalf, and those connections are exactly what these
      # rules see in OUTPUT. Measured 2026-12-11 on 124.158.117.227: the
      # box is not a gateway (FORWARD carries nothing, there is no
      # MASQUERADE) but tun0/tun1 are up and Xray is running, so customer
      # traffic leaves through OUTPUT.
      #
      # A limit tight enough to look tidy on paper would throttle the
      # product: many customers reaching one host would meet the per-host
      # limit, and the owner would see "some sites are slow" with nothing
      # in the logs. These numbers sit far above any real browsing pattern
      # (which is what they must never touch) and far below a flood. What
      # actually catches abuse here is the risky-port block above and the
      # SMTP switch; these limits are the second line.
      echo "-A ${CHAIN} -p tcp --syn -m multiport ! --dports ${tcpfree} ${hl} --hashlimit-above 200/sec --hashlimit-burst 500 --hashlimit-mode dstip --hashlimit-name vpnauto_tcp_host -m comment --comment vpnauto-scan -j DROP"
      echo "-A ${CHAIN} -p tcp --syn -m multiport ! --dports ${tcpfree} ${hl} --hashlimit-above 600/sec --hashlimit-burst 1200 --hashlimit-mode dstport --hashlimit-name vpnauto_tcp_port -m comment --comment vpnauto-scan -j DROP"
      echo "-A ${CHAIN} -p udp ${new} -m multiport ! --dports ${UDP_FREE} ${hl} --hashlimit-above 200/sec --hashlimit-burst 500 --hashlimit-mode dstip --hashlimit-name vpnauto_udp_host -m comment --comment vpnauto-scan -j DROP"
      echo "-A ${CHAIN} -p udp ${new} -m multiport ! --dports ${UDP_FREE} ${hl} --hashlimit-above 1000/sec --hashlimit-burst 2000 --hashlimit-mode dstport --hashlimit-name vpnauto_udp_port -m comment --comment vpnauto-scan -j DROP"
      echo "-A ${CHAIN} -p ${icmp} ${hl} --hashlimit-above 50/sec --hashlimit-burst 100 --hashlimit-mode dstip --hashlimit-name vpnauto_ping -m comment --comment vpnauto-scan -j DROP"
      ;;
    torrent)
      # Off by default. Only used when the owner sets TORRENT=block.
      for s in "BitTorrent protocol" "d1:ad2:id20:" "d1:rd2:id20:" "info_hash=" "peer_id="; do
        echo "-A ${CHAIN} -p tcp -m string --algo bm --string \"${s}\" -m comment --comment vpnauto-torrent -j DROP"
        echo "-A ${CHAIN} -p udp -m string --algo bm --string \"${s}\" -m comment --comment vpnauto-torrent -j DROP"
      done
      ;;
  esac
}

# ab_ruleset FAMILY PART...: the whole ruleset text, header and footer
# included, as iptables-restore wants it.
ab_ruleset() {
  local fam="$1" p; shift
  echo "*filter"
  echo ":${CHAIN} - [0:0]"
  echo "-F ${CHAIN}"
  echo "-A ${CHAIN} -o lo -j RETURN"
  for p in "$@"; do ab_rules "$fam" "$p"; done
  echo "COMMIT"
}

ab_ipt() { [[ "$1" == 6 ]] && echo ip6tables || echo iptables; }

# Parts to load for this family, given the settings.
ab_parts() {
  local parts="ports scan"
  ab_torrent_block && parts+=" torrent"
  printf '%s' "$parts"
}

# ab_load_fam FAMILY: put the rules in place, checking each part first.
#
# The chain is created, each part is TESTED with iptables-restore --test,
# and only the parts that pass are loaded. This is what keeps one
# unsupported match (the old version's connbytes) from taking the whole
# ruleset down with it - the failure mode that made anti-abuse silently
# absent on this host.
ab_load_fam() {
  local fam="$1" ipt loaded="" p
  ipt=$(ab_ipt "$fam")
  command -v "$ipt" >/dev/null 2>&1 || return 0
  command -v "${ipt}-restore" >/dev/null 2>&1 || return 0

  "$ipt" -w -N "$CHAIN" 2>/dev/null

  for p in $(ab_parts); do
    if ab_ruleset "$fam" "$p" | "${ipt}-restore" -w --noflush --test 2>/dev/null; then
      loaded+=" $p"
    else
      warn "${ipt}: the '${p}' part is not supported by this kernel, skipped."
    fi
  done
  loaded="${loaded# }"
  [[ -z "$loaded" ]] && { warn "${ipt}: nothing to load."; return 1; }

  # Build the whole ruleset from the parts that passed and load it in one
  # go. Loading them one at a time would not work: each restore carries its
  # own "-F ${CHAIN}", so every part would wipe the one before it and only
  # the last would survive.
  ab_ruleset "$fam" $loaded | "${ipt}-restore" -w --noflush || { err "${ipt}: rules not loaded."; return 1; }

  for p in OUTPUT FORWARD; do
    "$ipt" -w -C "$p" -j "$CHAIN" 2>/dev/null || "$ipt" -w -I "$p" 1 -j "$CHAIN" 2>/dev/null
  done
  return 0
}

ab_flush_fam() {
  local ipt p
  ipt=$(ab_ipt "$1")
  command -v "$ipt" >/dev/null 2>&1 || return 0
  for p in OUTPUT FORWARD; do
    while "$ipt" -w -C "$p" -j "$CHAIN" 2>/dev/null; do
      "$ipt" -w -D "$p" -j "$CHAIN" 2>/dev/null || break
    done
  done
  "$ipt" -w -F "$CHAIN" 2>/dev/null
  "$ipt" -w -X "$CHAIN" 2>/dev/null
  return 0
}

ab_apply() {
  local rc=0
  if ! ab_on; then ab_flush_fam 4; ab_flush_fam 6; return 0; fi
  ab_load_fam 4 || rc=1
  ab_load_fam 6 || rc=1
  return $rc
}

ab_loaded() { iptables -w -C OUTPUT -j "$CHAIN" 2>/dev/null; }

ab_install() {
  mkdir -p "${AB_DROPIN%/*}"
  # nftables.service runs "flush ruleset", which also empties iptables-nft's
  # tables; the rules have to be put back afterwards.
  cat >"$AB_DROPIN" <<EOF
# vpnauto: nftables.conf flushes every table; restore anti-abuse.
[Service]
ExecStartPost=-${SELF} apply
ExecReload=-${SELF} apply
ExecStopPost=-${SELF} apply
EOF
  cat >"$AB_UNIT" <<EOF
[Unit]
Description=vpnauto: anti-abuse rules for customers' tunnels
Wants=network-pre.target
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF} apply
ExecStop=${SELF} flush

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload 2>/dev/null
  # A unit left masked by the removal block in menu-update (it used
  # "systemctl disable" and the file was deleted, so systemd kept a mask)
  # cannot be started at all - "Unit is masked". Unmask before enabling.
  if [[ "$(systemctl is-enabled vpnauto-anti-abuse.service 2>/dev/null)" == masked ]]; then
    systemctl unmask vpnauto-anti-abuse.service 2>/dev/null
  fi
  systemctl enable --quiet vpnauto-anti-abuse.service 2>/dev/null
  # Applied in place when already running: a restart would run "flush"
  # first and leave a gap with no rules at all.
  if systemctl is-active --quiet vpnauto-anti-abuse.service; then
    ab_apply
  else
    systemctl start vpnauto-anti-abuse.service
  fi
}

ab_uninstall() {
  systemctl disable --now --quiet vpnauto-anti-abuse.service 2>/dev/null
  ab_flush_fam 4; ab_flush_fam 6
  rm -f "$AB_UNIT" "$AB_DROPIN" "$AB_CONF"
  rmdir "${AB_DROPIN%/*}" 2>/dev/null
  systemctl daemon-reload 2>/dev/null
  return 0
}

# Packets each part has stopped since the rules were loaded, both families.
ab_counts() {
  local part="$1" n=0 c ipt
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    while read -r c; do [[ "$c" =~ ^[0-9]+$ ]] && n=$(( n + c )); done < <(
      "$ipt" -w -L "$CHAIN" -n -v -x 2>/dev/null | awk -v t="/* vpnauto-${part} */" 'index($0, t) {print $1}')
  done
  echo "$n"
}

ab_status() {
  local tstate
  ab_torrent_block && tstate="blocked" || tstate="allowed (owner's choice: unlimited bandwidth)"
  printf ' %-12s: %s\n' "Anti-Abuse" "$(ab_on && echo ON || echo OFF)$(ab_on && ! ab_loaded && echo ' (rules not loaded: anti-abuse apply)')"
  printf ' %-12s: %s\n' "Torrent" "$tstate"
  printf ' %-12s: %s\n' "SMTP (25)" "$(ab_smtp_block && echo blocked || echo open)"
  if ab_loaded; then
    printf ' %-12s: %s\n' "Scan/flood" "$(ab_counts scan) packets stopped"
    printf ' %-12s: %s\n' "Risky ports" "$(ab_counts risky) packets stopped"
    ab_smtp_block && printf ' %-12s: %s\n' "SMTP" "$(ab_counts smtp) connections refused"
    ab_torrent_block && printf ' %-12s: %s\n' "Torrent" "$(ab_counts torrent) packets stopped"
  fi
  return 0
}

case "${1:-apply}" in
  apply)     ab_apply ;;
  flush)     ab_flush_fam 4; ab_flush_fam 6 ;;
  install)   ab_install ;;
  on|off)    ab_set ABUSE "$1" && ab_apply ;;
  torrent)   case "${2:-}" in
               allow|block) ab_set TORRENT "$2" && ab_apply ;;
               *) echo "usage: anti-abuse torrent allow|block"; exit 2 ;;
             esac ;;
  smtp)      case "${2:-}" in
               block|open) ab_set SMTP "$2" && ab_apply ;;
               *) echo "usage: anti-abuse smtp block|open"; exit 2 ;;
             esac ;;
  status)    ab_status ;;
  uninstall) ab_uninstall ;;
  *) echo "usage: anti-abuse [apply|install|on|off|torrent allow|block|smtp block|open|status|flush|uninstall]"; exit 2 ;;
esac
