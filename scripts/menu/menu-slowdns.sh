#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SlowDNS (FEATURES 19): SSH and Xray, or OpenVPN, over DNS (ePro's
#              server for HTTP Custom) on udp/53, as on Potato:
#              its nameserver, SSH <-> OpenVPN, stop / start (the first
#              start sets it up), and (not on Potato) changing
#              the nameserver
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
require_root
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
pt_locale
pt_menu_start

# --- Paths & constants ---
SD_DIR="/usr/sbin/vpnauto/slowdns"
SD_BIN="/usr/sbin/dnstt-server"
SD_CONF="${SD_DIR}/slowdns.conf"
SD_PORT="53"            # primary: public udp/53 (the NS delegation target)
SD_PORT2="5300"         # secondary: udp/5300, redirected to PORT by net-guard
# "Change SSH to OpenVPN": the OpenVPN TCP server (it listens on 1194).
SD_OVPN_FWD="127.0.0.1:1194"
SD_OVPN_CONF="/etc/openvpn/server/server-tcp-1194.conf"
# The SSH target: HAProxy's dns_mux, which routes as port 80 does (SSH to
# Dropbear; VMess, VLESS and Trojan to Xray by path), written by haproxy-cfg
# on every server; Dropbear itself where haproxy.cfg has no dns_mux yet.
sd_pick_fwd() {
  if grep -qs '^frontend dns_mux' /etc/haproxy/haproxy.cfg; then
    SD_FWD="127.0.0.1:10022"
  else
    SD_FWD="127.0.0.1:109"
  fi
}
sd_pick_fwd
# The server, its keys and its unit come from slowdns-setup: ePro Dev
# Team's SlowDNS server on amd64 (HTTP Custom 8.x needs it), upstream dnstt
# on arm64, run sandboxed (bin/epro/README.md).
SD_SETUP="/usr/sbin/slowdns-setup"

sd_domain() { grep -E '^NSDOMAIN=' "$SD_CONF" 2>/dev/null | cut -d= -f2-; }
sd_forward() { grep -E '^FORWARD=' "$SD_CONF" 2>/dev/null | tail -1 | cut -d= -f2-; }
sd_ovpn_mode() { [[ "$(sd_forward)" == "$SD_OVPN_FWD" ]]; }
sd_service_active() { svc_active slowdns; }

# --------------------------------------------------------
sd_write_conf() {
  local dom="$1"
  mkdir -p "$SD_DIR"; chmod 755 "$SD_DIR"
  {
    echo "# SlowDNS (DNSTT) configuration"
    echo "# NSDOMAIN is the zone that must delegate its NS record to this server."
    echo "NSDOMAIN=${dom}"
    echo "FORWARD=${SD_FWD}"
    echo "PORT=${SD_PORT}"
    echo "PORT2=${SD_PORT2}"
  } > "$SD_CONF"
  chmod 644 "$SD_CONF"
}

# FORWARD replaced, the rest of slowdns.conf kept.
sd_set_forward() {
  local tmp
  tmp=$(mktemp "${SD_CONF}.XXXXXX") || return 1
  if { grep -v '^FORWARD=' "$SD_CONF"; echo "FORWARD=$1"; } >"$tmp"; then
    chmod 644 "$tmp"; mv -f "$tmp" "$SD_CONF"
  else
    rm -f "$tmp"; return 1
  fi
}

# Firewall rules are not modified (net-guard only adds the 5300 redirect). What must happen is freeing udp/53:
# systemd-resolved listens on 127.0.0.53 only, which does not block a global
# bind, but it is disabled here so nothing competes for port 53.
sd_free_port53() {
  if svc_active systemd-resolved; then
    info "Stopping systemd-resolved so udp/53 is free for SlowDNS..."
    # Keep the original (usually a link to resolved's stub file) once.
    if [[ ! -e /etc/resolv.conf.vpnauto.orig && ! -L /etc/resolv.conf.vpnauto.orig ]]; then
      cp -P /etc/resolv.conf /etc/resolv.conf.vpnauto.orig 2>/dev/null
    fi
    systemctl disable --now systemd-resolved >/dev/null 2>&1
    # A regular file, not a link into /run/systemd/resolve: with resolved
    # disabled that directory is empty after a reboot, and the server was
    # left with no DNS at all (no certificate renewal, apt or Telegram).
    rm -f /etc/resolv.conf
    printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' >/etc/resolv.conf
    chmod 644 /etc/resolv.conf
  fi
}

# The records the nameserver needs at the domain's DNS provider.
sd_dns_hint() {
  local dom ip
  dom="$(sd_domain)"
  ip="$(get_public_ip)"; [[ -n "$ip" ]] || ip="$(get_ip)"
  echo -e " ${WHITE}At your DNS provider, the nameserver must point here:${NC}"
  echo -e "  ${CYAN}A${NC}    ns-slow.${dom#*.}  ->  ${ip}"
  echo -e "  ${CYAN}NS${NC}   ${dom}  ->  ns-slow.${dom#*.}"
  echo -e " ${YELLOW}Cloudflare:${NC} the A record must be ${WHITE}DNS only${NC} (grey cloud)."
}

# --------------------------------------------------------
# 2 "Start SlowDNS": install / repair whatever is missing (the server,
# its keys, the nameserver, the unit), then start it at boot and now.
sd_start() {
  local dom f
  echo ""
  if [[ -z "$(sd_domain)" ]]; then
    echo -e " ${WHITE}Use a SUBDOMAIN you can delegate to this server, e.g. ns.example.com${NC}"
    pt_ask " Nameserver (NS) : " dom
    dom="$(echo "$dom" | tr -d ' ')"; dom="${dom,,}"
    if [[ -z "$dom" ]]; then info "Cancelled."; sleep 1; return 0; fi
    # It goes unquoted into the unit's EnvironmentFile and command line.
    if ! valid_domain "$dom"; then err "Not a valid domain: ${dom}"; pt_enter; return 0; fi
  fi

  mkdir -p "$SD_DIR"; chmod 755 "$SD_DIR"
  # The pinned server for this machine (a different build is replaced; it
  # restarts below anyway), and keys when there are none.
  if [[ ! -x "$SD_BIN" ]]; then
    "$SD_SETUP" binary || { pt_enter; return 0; }
  else
    "$SD_SETUP" binary || warn "Keeping the installed server build."
  fi
  "$SD_SETUP" keys || { pt_enter; return 0; }

  if [[ -n "${dom:-}" ]]; then
    sd_write_conf "$dom"
  else
    # The SSH target as above (Dropbear moves to dns_mux; a target with
    # nothing behind it is fixed), the zone kept. OpenVPN (while its server
    # is installed) is a valid target too.
    f="$(sd_forward)"
    if [[ "$f" != "$SD_FWD" ]] && ! [[ "$f" == "$SD_OVPN_FWD" && -f "$SD_OVPN_CONF" ]]; then
      info "Forward target fixed: ${SD_FWD}."
      sd_set_forward "$SD_FWD"
    fi
  fi

  "$SD_SETUP" unit || { pt_enter; return 0; }
  # The udp/PORT2 redirect follows slowdns.conf (written just above).
  [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard >/dev/null 2>&1
  sd_free_port53
  systemctl enable slowdns >/dev/null 2>&1
  systemctl restart slowdns >/dev/null 2>&1
  # Type=simple: give dnstt a moment to fail (bad zone, port 53 taken).
  sleep 2

  if sd_service_active; then
    if sd_ovpn_mode; then f="OpenVPN"; else f="SSH"; fi
    ok "SlowDNS is running on udp/${SD_PORT} and udp/${SD_PORT2} -> ${f} ($(sd_forward))."
    sd_dns_hint
  else
    err "SlowDNS did not start. Recent logs:"
    journalctl -u slowdns -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
    # A DNS server that cannot bind udp/53 usually failed because systemd-
    # resolved or another stub resolver holds it.
    if ss -ulnH 2>/dev/null | grep -qE '[:.]53([[:space:]]|$)'; then
      warn "udp/53 is already in use: $(ss -ulnpH 2>/dev/null | grep -E '[:.]53([[:space:]]|$)' | head -1)"
    fi
  fi
  pt_enter
}

# 2 "Stop SlowDNS": stopped, and off after a reboot too.
sd_stop() {
  echo ""
  if ! pt_yes " Stop SlowDNS? Its customers are disconnected. (y/N): "; then
    info "Cancelled."; sleep 1; return 0
  fi
  systemctl disable --now slowdns >/dev/null 2>&1
  if sd_service_active; then
    err "SlowDNS is still running: journalctl -u slowdns -n 20"; pt_enter
  else
    ok "SlowDNS stopped; it stays off after a reboot."; sleep 1
  fi
}

# 1 "Change SSH to OpenVPN" / "Change OpenVPN to SSH": what SlowDNS
# forwards to. dnstt reads it when it starts, so a running SlowDNS restarts
# (its customers reconnect).
sd_switch() {
  local to fwd was=0 bak
  if [[ -z "$(sd_domain)" ]]; then
    warn "SlowDNS is not set up yet: start it first (2)."; sleep 2; return 0
  fi
  if sd_ovpn_mode; then
    sd_pick_fwd; to="SSH"; fwd="$SD_FWD"
  else
    if [[ ! -f "$SD_OVPN_CONF" ]]; then
      warn "OpenVPN (TCP 1194) is not installed on this server."; sleep 2; return 0
    fi
    to="OpenVPN"; fwd="$SD_OVPN_FWD"
  fi
  echo ""
  if sd_service_active; then
    was=1
    if ! pt_yes " Switch SlowDNS to ${to}? Its customers are disconnected. (y/N): "; then
      info "Cancelled."; sleep 1; return 0
    fi
  fi
  bak="${SD_CONF}.bak"; cp -p "$SD_CONF" "$bak"
  if ! sd_set_forward "$fwd"; then err "Could not write ${SD_CONF}."; pt_enter; return 0; fi
  if (( was )); then
    systemctl restart slowdns >/dev/null 2>&1
    # Type=simple: "restart" succeeds even if dnstt exits a moment later.
    sleep 2
    if ! sd_service_active; then
      err "SlowDNS did not stay up with ${to}. Log:"
      journalctl -u slowdns -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
      cp -p "$bak" "$SD_CONF"
      systemctl restart slowdns >/dev/null 2>&1; sleep 2
      if sd_service_active; then warn "Back on the previous target: $(sd_forward)."
      else err "SlowDNS is down: journalctl -u slowdns -n 20 --no-pager"; fi
      pt_enter; return 0
    fi
  fi
  ok "SlowDNS now forwards to ${to} (${fwd})."
  sleep 1
}

# 3 "Change Nameserver" (the operator's addition to the copied screen):
# the zone SlowDNS answers for (NSDOMAIN). Before the first start it is
# only saved, and "Start SlowDNS" uses it. A running SlowDNS restarts with
# it (its customers reconnect); if it does not stay up, the old one is put
# back. The keys stay, so clients keep the same public key.
sd_change_ns() {
  local cur dom bak tmp
  cur="$(sd_domain)"
  echo ""
  [[ -n "$cur" ]] && printf ' Current Nameserver : \033[32m%s\033[0m\n' "$cur"
  echo -e " ${WHITE}Use a SUBDOMAIN you can delegate to this server, e.g. ns.example.com${NC}"
  pt_ask " New Nameserver (NS) : " dom
  dom="$(echo "$dom" | tr -d ' ')"; dom="${dom,,}"
  if [[ -z "$dom" ]]; then info "Cancelled."; sleep 1; return 0; fi
  # It goes unquoted into the unit's EnvironmentFile and command line.
  if ! valid_domain "$dom"; then err "Not a valid domain: ${dom}"; pt_enter; return 0; fi
  if [[ "$dom" == "$cur" ]]; then info "The nameserver is ${dom} already."; sleep 1; return 0; fi

  if [[ ! -f "$SD_CONF" ]]; then
    sd_write_conf "$dom"
    ok "Nameserver set to ${dom}. Start SlowDNS (2) to run it."
    sd_dns_hint
    pt_enter; return 0
  fi

  if sd_service_active && ! pt_yes " SlowDNS restarts with the new nameserver; its customers reconnect. Continue? (y/N): "; then
    info "Cancelled."; sleep 1; return 0
  fi
  bak="${SD_CONF}.bak"; cp -p "$SD_CONF" "$bak"
  tmp=$(mktemp "${SD_CONF}.XXXXXX") || { err "Could not write ${SD_CONF}."; pt_enter; return 0; }
  if { grep -v '^NSDOMAIN=' "$SD_CONF"; echo "NSDOMAIN=${dom}"; } >"$tmp"; then
    chmod 644 "$tmp"; mv -f "$tmp" "$SD_CONF"
  else
    rm -f "$tmp"; err "Could not write ${SD_CONF}."; pt_enter; return 0
  fi

  if sd_service_active; then
    systemctl restart slowdns >/dev/null 2>&1
    # Type=simple: "restart" succeeds even if dnstt exits a moment later.
    sleep 2
    if ! sd_service_active; then
      err "SlowDNS did not stay up with ${dom}. Log:"
      journalctl -u slowdns -n 8 --no-pager 2>/dev/null | sed 's/^/    /'
      cp -p "$bak" "$SD_CONF"
      systemctl restart slowdns >/dev/null 2>&1; sleep 2
      if sd_service_active; then warn "Back on the previous nameserver: $(sd_domain)."
      else err "SlowDNS is down: journalctl -u slowdns -n 20 --no-pager"; fi
      pt_enter; return 0
    fi
  fi
  ok "Nameserver changed to ${dom}."
  sd_dns_hint
  pt_enter
}

# --------------------------------------------------------
draw() {
  local ns
  clear
  echo ""
  pt_brand
  echo ""
  ns="$(sd_domain)"
  if [[ -n "$ns" ]]; then printf '  Nameserver : \033[32m%s\033[0m\n' "$ns"
  else printf '  Nameserver : \033[31m%s\033[0m\n' "Not set"; fi
  echo ""
  if sd_ovpn_mode; then pt_bopt 1 "Change OpenVPN to SSH"; else pt_bopt 1 "Change SSH to OpenVPN"; fi
  if sd_service_active; then pt_bopt 2 "Stop SlowDNS"; else pt_bopt 2 "Start SlowDNS"; fi
  pt_bopt 3 "Change Nameserver"
  pt_bopt 4 "Back to Menu"
  pt_bopt x "Exit"
  pt_line
}

while true; do
  draw
  # This screen's prompt is lower case on Potato.
  pt_ask " Select from options [1-4 or x] : " REPLY_OPT
  REPLY_OPT="${REPLY_OPT//[[:space:]]/}"
  case "$REPLY_OPT" in
    1) sd_switch ;;
    2) if sd_service_active; then sd_stop; else sd_start; fi ;;
    # Back to FEATURES (or the menu that opened this screen).
    3) sd_change_ns ;;
    4) pt_back menu-features ;;
    x|X) pt_exit ;;
    *) pt_wrong ;;
  esac
done
