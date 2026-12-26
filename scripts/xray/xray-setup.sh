#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Install or repair Xray (VMess, VLESS, Trojan) behind HAProxy
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: xray-setup [install|status]
# Safe to run again: the binary is downloaded only when the pinned version
# is missing, and each config is replaced only after it has been validated.
# One Xray per protocol: units xray@vmess, xray@vless, xray@trojan, each
# reading /etc/default/xray/<protocol>/ (lib/xray.sh).
# What customers notice while it runs:
#  - HAProxy is reloaded, not restarted: SSH/WS/TLS customers stay.
#  - Xray restarts only for a new binary, unit or config layout; account
#    changes later go through its API without a restart.
#  - SlowDNS is left alone: haproxy-cfg adds the Xray routes to dns_mux,
#    which SlowDNS forwards to, with a reload (no SlowDNS restart).
# ========================================================
. /usr/sbin/vpnauto/lib/xray.sh
require_root

XR_RELEASE="https://github.com/XTLS/Xray-core/releases/download/${XR_VERSION}"
XS_RESTART=0

xs_zip_and_sum() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "Xray-linux-64.zip ${XR_SHA256_AMD64}" ;;
    aarch64|arm64) echo "Xray-linux-arm64-v8a.zip ${XR_SHA256_ARM64}" ;;
    *) return 1 ;;
  esac
}

xs_binary() {
  if [[ -x "$XR_BIN" ]] && "$XR_BIN" version 2>/dev/null | head -1 | grep -qF "Xray ${XR_VERSION#v} " \
     && [[ -s "${XR_ASSETS}/geoip.dat" ]]; then
    ok "Xray ${XR_VERSION} already installed."
    return 0
  fi
  local zs zip sum tmp got
  zs=$(xs_zip_and_sum) || { err "Unsupported architecture: $(uname -m)"; return 1; }
  read -r zip sum <<<"$zs"
  command -v unzip >/dev/null 2>&1 || apt-get install -y unzip >/dev/null 2>&1
  tmp=$(mktemp -d) || return 1
  info "Downloading Xray ${XR_VERSION} (${zip})..."
  if ! curl -fsSL --max-time 300 -o "${tmp}/${zip}" "${XR_RELEASE}/${zip}"; then
    rm -rf "$tmp"; err "Download failed."; return 1
  fi
  # Pinned checksum: a changed or tampered download is never installed.
  got=$(sha256sum "${tmp}/${zip}" | cut -d' ' -f1)
  if [[ "$got" != "$sum" ]]; then
    rm -rf "$tmp"; err "Checksum mismatch for ${zip} (got ${got}); nothing installed."; return 1
  fi
  if ! unzip -q -o "${tmp}/${zip}" xray geoip.dat geosite.dat -d "${tmp}/x"; then
    rm -rf "$tmp"; err "Could not unpack ${zip}."; return 1
  fi
  mkdir -p "$XR_ASSETS"
  install -m 0755 "${tmp}/x/xray" "${XR_BIN}.new" && mv -f "${XR_BIN}.new" "$XR_BIN"
  XS_RESTART=1
  install -m 0644 "${tmp}/x/geoip.dat" "${tmp}/x/geosite.dat" "$XR_ASSETS/"
  rm -rf "$tmp"
  ok "Xray $("$XR_BIN" version | head -1 | awk '{print $2}') installed (sha256 verified)."
}

xs_user_dirs() {
  local p
  if ! getent passwd xray >/dev/null; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin xray \
      || { err "Could not create the xray system user."; return 1; }
    # net-guard looks the xray uid up when it applies its rules: without a
    # new run, Xray's customers could reach this server's own and private
    # addresses until the next reboot or update.
    [[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard >/dev/null 2>&1
  fi
  mkdir -p "$XR_CONF_DIR" "$XR_LOG_DIR" "$XR_STATE"
  for p in $XR_PROTOS; do mkdir -p "$(xr_dir "$p")"; chmod 755 "$(xr_dir "$p")"; done
  chmod 755 "$XR_CONF_DIR"; chmod 700 "$XR_STATE"
  chown xray:xray "$XR_LOG_DIR"; chmod 750 "$XR_LOG_DIR"
  touch "$XR_ACCESS_LOG" "$XR_ERROR_LOG"; chown xray:xray "$XR_ACCESS_LOG" "$XR_ERROR_LOG"
  chmod 640 "$XR_ACCESS_LOG" "$XR_ERROR_LOG"
}

# The template unit: xray@vmess, xray@vless, xray@trojan.
xs_unit() {
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=Xray %i (vpnauto)
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
# Unprivileged: every inbound is on 127.0.0.1 above 1024 (HAProxy holds the
# public ports), so Xray needs no capability at all.
User=xray
Group=xray
Environment=XRAY_LOCATION_ASSET=${XR_ASSETS}
# MPTCP off: Linux's IPv4 MPTCP had a remote-root bug, and Go builds of
# Xray before v26.10.31 listened with it. Kept for a pinned older release.
Environment=GODEBUG=multipathtcp=0
# The access log in UTC whatever the server's zone (xr_log_window): Go reads
# the zone once at start, so a later change of it skewed Limit IP's window.
Environment=TZ=UTC
# <protocol>.json, outbounds.json and rules.json of this protocol, merged
# in that order (see xr_conf_files).
ExecStart=${XR_BIN} run -config ${XR_CONF_DIR}/%i/%i.json -config ${XR_CONF_DIR}/%i/outbounds.json -config ${XR_CONF_DIR}/%i/rules.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=${XR_LOG_DIR}
# The API socket (/run/xray-%i/api.sock): only xray and root may enter.
RuntimeDirectory=xray-%i
RuntimeDirectoryMode=0750

[Install]
WantedBy=multi-user.target
EOF
  if ! cmp -s "$tmp" "$XR_UNIT"; then
    install -m 0644 "$tmp" "$XR_UNIT"; systemctl daemon-reload
    XS_RESTART=1
  fi
  rm -f "$tmp"

  # Xray keeps the log files open, hence copytruncate (the three processes
  # share them).
  cat >/etc/logrotate.d/xray <<EOF
${XR_LOG_DIR}/*.log {
    daily
    rotate 2
    maxsize 50M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
EOF
}

xs_all_active() {
  local u
  for u in $(xr_units); do systemctl is-active --quiet "$u" || return 1; done
  return 0
}

do_install() {
  local u
  xs_binary || return 1
  xs_user_dirs || return 1
  xs_unit || return 1
  db_init
  # Not xr_sync: that skips a server where Xray is not set up yet.
  acc_locked _xr_sync || { err "Could not write the Xray config."; return 1; }
  for u in $(xr_units); do systemctl enable "$u" >/dev/null 2>&1; done
  # A healthy Xray with the same binary and unit is left running: a restart
  # drops every connected Xray user.
  for u in $(xr_units); do
    if (( XS_RESTART )) || ! systemctl is-active --quiet "$u"; then
      systemctl restart "$u"
    fi
  done
  sleep 1
  if ! xs_all_active; then
    err "Xray did not start: journalctl -u 'xray@*' -n 20"
    return 1
  fi
  ok "Xray running (127.0.0.1 only; HAProxy holds the public ports)."
  # Routes go live only once Xray answers behind them.
  /usr/sbin/haproxy-cfg || { err "HAProxy config not updated; Xray is not reachable yet."; return 1; }
  return 0
}

do_status() {
  ui_header "XRAY STATUS"
  ui_kv "Version" "$("$XR_BIN" version 2>/dev/null | head -1 | awk '{print $2}')"
  local p n
  for p in $XR_PROTOS; do
    n=$(db_query "SELECT COUNT(*) FROM accounts WHERE protocol='${p}' AND status='active';")
    ui_kv "$(xr_label "$p")" "$(systemctl is-active "$(xr_unit "$p")" 2>/dev/null), ${n:-0} active"
  done
  ui_foot
}

case "${1:-install}" in
  install|repair) do_install ;;
  status) do_status ;;
  *) echo "Usage: xray-setup [install|status]"; exit 2 ;;
esac
