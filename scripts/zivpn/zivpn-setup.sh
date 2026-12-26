#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Install, repair or remove the ZiVPN server
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: zivpn-setup install | refresh | status | cert | fw | include-ssh on|off
#        | uninstall [--purge]
#   install   download the pinned release (sha256 checked), write the user,
#             config, certificate, unit and the port-range redirect, start
#             it, load the accounts. Safe to run again.
#   refresh   the same, only when ZiVPN is installed (menu-update).
#   cert      copy the panel's certificate in (cert-deploy runs this).
#   fw        load the redirect table again (nftables.service runs this).
#   include-ssh on|off
#             Include ZIVPN to SSH: an SSH account's username is a ZiVPN
#             password too (Potato's /etc/.allowzivpn).
#   uninstall remove it; --purge also deletes its accounts.
# The range ZV range (6000-19999) goes to ZiVPN, not to UDP Custom, while
# ZiVPN is installed.
# ========================================================
. /usr/sbin/vpnauto/lib/proto.sh
. /usr/sbin/vpnauto/lib/zivpn.sh
require_root
RESTART=0
ZV_NFT_DROPIN="/etc/systemd/system/nftables.service.d/vpnauto-zivpn.conf"

zs_unit_text() {
  local deny n
  deny="localhost link-local multicast"
  for n in $(np_blocked_nets); do deny+=" ${n}"; done
  cat <<EOT
[Unit]
Description=ZiVPN UDP server (vpnauto, udp $(zv_port))
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${ZV_USER}
Group=${ZV_USER}
WorkingDirectory=${ZV_DIR}
Environment=VPNAUTO_PROTO=zivpn ZIVPN_LOG_LEVEL=info
ExecStartPre=-+/usr/sbin/zivpn-setup fw
ExecStart=${ZV_BIN} server -c ${ZV_CONF}
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=${NP_UA_DIR}
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictNamespaces=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
# Customers tunnel through this process: not to this server's services
# nor to private networks.
IPAddressDeny=${deny}

[Install]
WantedBy=multi-user.target
EOT
}

zs_dropin_text() {
  cat <<EOT
[Service]
ExecStartPost=-/usr/sbin/zivpn-setup fw
ExecReload=-/usr/sbin/zivpn-setup fw
ExecStopPost=-/usr/sbin/zivpn-setup fw
EOT
}

zs_install() {
  local arch sum why rc t
  arch=$(np_arch) || { err "Unsupported architecture: $(uname -m)"; return 1; }
  [[ "$arch" == amd64 ]] && sum=$ZV_SHA256_AMD64 || sum=$ZV_SHA256_ARM64
  [[ -f "$ZV_SETTINGS" ]] || printf 'PORT=%s\nRANGE=%s\nAUTH=passwords\nINCLUDE_SSH=off\n' "$ZV_DEFAULT_PORT" "$ZV_DEFAULT_RANGE" >"$ZV_SETTINGS"
  if ! zv_running && ! why=$(np_port_free udp "$(zv_port)"); then err "$why"; return 1; fi
  # The range is redirected to ZiVPN: a UDP service already listening in it
  # (OpenVPN moved there...) would go dead.
  if ! zv_running; then
    local busy lo hi
    IFS=- read -r lo hi <<<"$(zv_range)"
    if [[ "$lo" =~ ^[0-9]+$ && "$hi" =~ ^[0-9]+$ ]]; then
      busy=$(ss -ulnH 2>/dev/null | awk -v a="$lo" -v b="$hi" \
        '$4 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ {n = split($4, x, ":"); p = x[n] + 0; if (p >= a && p <= b) print p}' | sort -nu | paste -sd' ')
      [[ -z "$busy" ]] || { err "udp ${busy} already in use inside ZiVPN's range $(zv_range): move that service or set RANGE= in ${ZV_SETTINGS}"; return 1; }
    fi
  fi
  { command -v conntrack >/dev/null 2>&1 && command -v nft >/dev/null 2>&1; } \
    || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends conntrack nftables >/dev/null 2>&1
  info "ZiVPN ${ZV_VERSION}..."
  np_fetch_bin "${ZV_URL}/udp-zivpn-linux-${arch}" "$sum" "$ZV_BIN"; rc=$?
  (( rc == 2 )) && return 1
  (( rc == 0 )) && RESTART=1
  np_sys_user "$ZV_USER" || { err "Could not create the ${ZV_USER} user."; return 1; }
  install -d -m 0750 -g "$ZV_USER" "$ZV_DIR"
  np_copy_cert "$ZV_DIR" "$ZV_USER"; rc=$?
  (( rc == 2 )) && { err "Could not install the certificate."; return 1; }
  (( rc == 0 )) && RESTART=1
  db_init
  np_ua_prepare zivpn "$ZV_USER" || return 1
  acc_locked np_ua_write zivpn "$ZV_USER"
  np_udp_sysctl
  t=$(ZV_NONE=$(tr -dc 'a-z0-9' </dev/urandom | head -c 24) acc_locked zv_config_text) || return 1
  if [[ "$(zv_auth)" == command ]] || [[ ! -f "$ZV_CONF" ]] || \
     ! cmp -s <(jq -S 'del(.auth.config)' <<<"$t") <(jq -S 'del(.auth.config)' "$ZV_CONF" 2>/dev/null); then
    if ! cmp -s <(printf '%s\n' "$t") "$ZV_CONF"; then
      printf '%s\n' "$t" >"${ZV_CONF}.tmp" && chgrp "$ZV_USER" "${ZV_CONF}.tmp" && chmod 0640 "${ZV_CONF}.tmp" \
        && mv -f "${ZV_CONF}.tmp" "$ZV_CONF" && RESTART=1
    fi
  fi
  np_write_unit "$ZV_UNIT" "$(zs_unit_text)" && RESTART=1
  np_write_unit "$ZV_NFT_DROPIN" "$(zs_dropin_text)"
  systemctl enable --quiet "$ZV_SERVICE" 2>/dev/null
  if (( RESTART )) || ! zv_running; then systemctl restart "$ZV_SERVICE"; fi
  [[ "$(zv_auth)" == passwords ]] && acc_locked zv_sync
  [[ -x /usr/sbin/udp-custom-setup ]] && udp-custom-setup refresh >/dev/null 2>&1
  sleep 2
  if zv_running; then
    ok "ZiVPN running: udp $(zv_port), range $(zv_range), login: $(zv_auth)."
    info "The provider's firewall (if any) must let udp $(zv_range) and $(zv_port) in."
  else
    err "ZiVPN did not start: journalctl -u ${ZV_SERVICE} -n 20"; return 1
  fi
}

zs_cert() {
  local rc
  zv_installed || return 0
  np_copy_cert "$ZV_DIR" "$ZV_USER"; rc=$?
  (( rc == 0 )) && zv_running && systemctl restart "$ZV_SERVICE" && ok "ZiVPN has the new certificate."
  return 0
}

zs_status() {
  ui_header "ZIVPN STATUS"
  if ! zv_installed; then ui_kv "ZiVPN" "not installed" "$YELLOW"; ui_foot; return 0; fi
  ui_kv "Version" "$ZV_VERSION"
  ui_kv "Service" "$(systemctl is-active "$ZV_SERVICE" 2>/dev/null)"
  ui_kv "Port" "udp $(zv_port), range $(zv_range)"
  ui_kv "Login" "$(zv_auth)"
  ui_kv "With SSH" "$(zv_include_ssh && echo "ON (SSH usernames log in too)" || echo OFF)"
  ui_kv "Redirect" "$(nft list table ip "$ZV_TABLE" >/dev/null 2>&1 && echo loaded || echo missing)"
  ui_kv "Accounts" "$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='zivpn' AND status='active';") active"
  ui_kv "Online" "$(zv_online | wc -l)"
  ui_foot
}

zs_include_ssh() {
  case "${1:-}" in
    on|off) ;;
    *) echo "Usage: zivpn-setup include-ssh on|off"; return 2 ;;
  esac
  zv_installed || { err "ZiVPN is not installed."; return 1; }
  if [[ "$1" == on && "$(zv_auth)" != passwords ]]; then
    err "Include ZIVPN to SSH needs AUTH=passwords in ${ZV_SETTINGS}."; return 1
  fi
  db_init
  # An SSH username equal to a ZiVPN account's password: two customers
  # would share one ZiVPN login. Refused until one of them is changed.
  if [[ "$1" == on ]]; then
    local clash
    clash=$(db_query "SELECT s.username FROM accounts s JOIN accounts z ON z.protocol='zivpn'
                        AND z.status!='deleted' AND lower(z.secret)=lower(s.username)
                      WHERE s.protocol='ssh' AND s.status!='deleted' ORDER BY s.username;" | paste -sd' ')
    if [[ -n "$clash" ]]; then
      err "These SSH usernames are also ZiVPN passwords: ${clash}. Change those ZiVPN passwords first."
      return 1
    fi
  fi
  zv_set INCLUDE_SSH "$1" || return 1
  acc_locked zv_sync || { err "ZiVPN did not take the change."; return 1; }
  if [[ "$1" == on ]]; then ok "Include ZIVPN to SSH: ON (an SSH account's username is its ZiVPN password)."
  else ok "Include ZIVPN to SSH: OFF."; fi
}

zs_uninstall() {
  systemctl disable --now --quiet "$ZV_SERVICE" 2>/dev/null
  nft delete table ip "$ZV_TABLE" 2>/dev/null
  rm -f "$ZV_UNIT" "$ZV_NFT_DROPIN"; systemctl daemon-reload
  rm -f "$ZV_BIN"; rm -rf "$ZV_DIR"
  rm -f "${NP_UA_DIR}/zivpn.users" "${NP_UA_DIR}/zivpn.seen"
  getent passwd "$ZV_USER" >/dev/null && userdel "$ZV_USER" >/dev/null 2>&1
  getent group "$ZV_USER" >/dev/null && groupdel "$ZV_USER" >/dev/null 2>&1
  if [[ "${1:-}" == "--purge" ]]; then
    db_init; np_uninstall_rows zivpn; rm -f "$ZV_SETTINGS"
    ok "ZiVPN removed with its accounts."
  else
    ok "ZiVPN removed. Its accounts stay in the panel and come back with: zivpn-setup install"
  fi
  [[ -x /usr/sbin/udp-custom-setup ]] && udp-custom-setup refresh >/dev/null 2>&1
  return 0
}

case "${1:-}" in
  install|repair) zs_install ;;
  refresh) zv_installed || exit 0; zs_install >/dev/null ;;
  status) zs_status ;;
  cert) zs_cert ;;
  fw) if zv_installed; then zv_fw_rules | nft -f -; fi ;;
  include-ssh) zs_include_ssh "${2:-}" ;;
  uninstall) zs_uninstall "${2:-}" ;;
  *) echo "Usage: zivpn-setup install|refresh|status|cert|fw|include-ssh on|off|uninstall [--purge]"; exit 2 ;;
esac
