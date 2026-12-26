#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: HTTP API for websites (install, token)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: api-setup install | uninstall [--purge] | refresh | status
#        api-setup token-show | token-new | print-server
#
# The API (/vps/... on every HTTP and HTTPS port of HAProxy) lets a website
# create and manage accounts. Its paths, request bodies and answers are
# those of Potato Tunneling's "API 2.0", so a website written for those
# panels works here unchanged; /vps/docs/ documents it. Like there, the
# token is the only key: any client IP may call. Pieces:
#   vpnauto-api.socket   /run/vpnauto-api.sock, group haproxy: HAProxy sends
#                      /vps/ requests here (haproxy-cfg adds the route)
#   vpnauto-api.service  the HTTP server (Python, written below), user
#                      vpnauto-api, no network, read-only file system
#   vpnauto-api-exec.socket + vpnauto-api-exec@.service
#                      /run/vpnauto-api-exec.sock, group vpnauto-api: one root
#                      api-exec per account change
#   /etc/vpnauto-api     token (root only) and token.sha256 (readable by
#                      vpnauto-api); a new token applies without a restart.
#                      An "allow" file left from the IP allowlist (removed
#                      2026-12) is ignored.
#   /usr/share/vpnauto-api/swagger-ui
#                      Swagger UI files for /vps/docs/ (pinned release)
# ========================================================
. "${VPNAUTO_LIB:-/usr/sbin/vpnauto/lib}/common.sh"
require_root

API_USER="vpnauto-api"
API_CONF="/etc/vpnauto-api"
API_LIB="/usr/lib/vpnauto-api"
API_SERVER="${API_LIB}/server.py"
API_SHARE="/usr/share/vpnauto-api"
API_ASSETS="${API_SHARE}/swagger-ui"
UNIT_DIR="/etc/systemd/system"
SW_VERSION="5.36.0"
# npm "integrity" of swagger-ui-dist-5.36.0.tgz
SW_SHA512="Lt6/Kb0gXmLdiabLhvso4VdJP9V7qJWB0zh0gzeXUV3+CMOTzMmvpJRSXN7EAjfwixwmoi9ezDbLHiexC7lA9A=="
SW_FILES="swagger-ui.css swagger-ui-bundle.js swagger-ui-standalone-preset.js favicon-32x32.png favicon-16x16.png LICENSE NOTICE"

api_installed() { [[ -f "${UNIT_DIR}/vpnauto-api.socket" && -f "$API_SERVER" ]]; }

# ---- token ----
# The token is kept in full for the menu (root only) and as SHA-256 for the
# server, which never sees the token itself.
token_write() {
  local tok="$1"
  ( umask 077; printf '%s\n' "$tok" >"${API_CONF}/token.tmp" ) || return 1
  mv -f "${API_CONF}/token.tmp" "${API_CONF}/token"
  ( umask 027; printf '%s\n' "$(printf '%s' "$tok" | sha256sum | cut -d' ' -f1)" >"${API_CONF}/token.sha256.tmp" ) || return 1
  chown root:"$API_USER" "${API_CONF}/token.sha256.tmp" && chmod 0640 "${API_CONF}/token.sha256.tmp"
  mv -f "${API_CONF}/token.sha256.tmp" "${API_CONF}/token.sha256"
}
token_new() { token_write "vpnauto_$(gen_pass 40)"; }
token_show() { cat "${API_CONF}/token" 2>/dev/null; }

conf_dir() {
  install -d -m 0750 -o root -g "$API_USER" "$API_CONF"
  # The hash is written again from the token: a restore brings the token only.
  if [[ -s "${API_CONF}/token" ]]; then token_write "$(token_show)" || return 1
  else token_new || return 1; fi
  # api-exec's own ISP/city cache, before it used server_isp/server_city.
  rm -f "${API_CONF}/geo.json"
  return 0
}

# ---- Swagger UI ----
swagger_install() {
  local have tmp ok_files=1 f
  have=$(cat "${API_ASSETS}/.version" 2>/dev/null)
  [[ "$have" == "$SW_VERSION" ]] && return 0
  tmp=$(mktemp -d) || return 1
  if curl -fsSL --max-time 120 -o "${tmp}/sw.tgz" \
       "https://registry.npmjs.org/swagger-ui-dist/-/swagger-ui-dist-${SW_VERSION}.tgz" \
     && [[ "$(openssl dgst -sha512 -binary "${tmp}/sw.tgz" | base64 -w0)" == "$SW_SHA512" ]]; then
    mkdir -p "${tmp}/x"
    local -a members=()
    for f in $SW_FILES; do members+=("package/${f}"); done
    tar -xzf "${tmp}/sw.tgz" -C "${tmp}/x" --no-same-owner "${members[@]}" 2>/dev/null
    for f in $SW_FILES; do [[ -s "${tmp}/x/package/${f}" ]] || ok_files=0; done
    if (( ok_files )); then
      install -d -m 0755 "$API_ASSETS"
      for f in $SW_FILES; do install -m 0644 "${tmp}/x/package/${f}" "${API_ASSETS}/${f}"; done
      printf '%s\n' "$SW_VERSION" >"${API_ASSETS}/.version"
      rm -rf "$tmp"; return 0
    fi
  fi
  rm -rf "$tmp"
  warn "Swagger UI ${SW_VERSION} could not be downloaded; the docs page loads it from jsDelivr instead."
  return 1
}

# ---- units ----
write_units() {
  cat >"${UNIT_DIR}/vpnauto-api.socket" <<'EOF'
[Unit]
Description=vpnauto HTTP API socket (HAProxy /vps/)

[Socket]
ListenStream=/run/vpnauto-api.sock
SocketUser=root
SocketGroup=haproxy
SocketMode=0660
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
EOF
  cat >"${UNIT_DIR}/vpnauto-api.service" <<EOF
[Unit]
Description=vpnauto HTTP API
Requires=vpnauto-api.socket
After=vpnauto-api.socket

[Service]
Type=simple
User=${API_USER}
Group=${API_USER}
ExecStart=/usr/bin/python3 -I ${API_SERVER}
Restart=on-failure
RestartSec=2
# It only talks over Unix sockets: no network, nothing writable.
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
# Other users' processes (and their command lines) stay hidden from it.
ProtectProc=invisible
ProcSubset=pid
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  cat >"${UNIT_DIR}/vpnauto-api-exec.socket" <<'EOF'
[Unit]
Description=vpnauto API account helper socket

[Socket]
ListenStream=/run/vpnauto-api-exec.sock
SocketUser=root
SocketGroup=vpnauto-api
SocketMode=0660
Accept=yes
MaxConnections=16
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
EOF
  cat >"${UNIT_DIR}/vpnauto-api-exec@.service" <<'EOF'
[Unit]
Description=vpnauto API account helper
CollectMode=inactive-or-failed

[Service]
Type=simple
ExecStart=/usr/sbin/api-exec
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=110
EOF
}

write_server() {
  install -d -m 0755 "$API_LIB"
  print_server >"${API_SERVER}.tmp" || return 1
  python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${API_SERVER}.tmp" \
    || { rm -f "${API_SERVER}.tmp"; err "server.py does not parse"; return 1; }
  chmod 0644 "${API_SERVER}.tmp"; mv -f "${API_SERVER}.tmp" "$API_SERVER"
}

# ---- commands ----
do_install() {
  command -v python3 >/dev/null 2>&1 || {
    info "Installing python3..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1 \
      || { err "python3 could not be installed."; return 1; }
  }
  getent group haproxy >/dev/null || { err "HAProxy is not installed."; return 1; }
  [[ -x /usr/sbin/api-exec ]] || { err "/usr/sbin/api-exec is missing: update the scripts first."; return 1; }
  rm -f /usr/sbin/vpnauto/api.removed
  if ! getent passwd "$API_USER" >/dev/null; then
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin \
      --user-group "$API_USER" || { err "useradd ${API_USER} failed"; return 1; }
  fi
  conf_dir || return 1
  write_server || return 1
  swagger_install
  write_units
  systemctl daemon-reload
  systemctl enable --now vpnauto-api-exec.socket vpnauto-api.socket >/dev/null 2>&1 \
    || { err "The API sockets did not start: journalctl -u vpnauto-api.socket"; return 1; }
  systemctl enable vpnauto-api.service >/dev/null 2>&1
  systemctl restart vpnauto-api.service
  sleep 1
  systemctl is-active --quiet vpnauto-api.service \
    || { err "vpnauto-api did not start: journalctl -u vpnauto-api"; return 1; }
  # HAProxy: route /vps/ to the API (a reload, customers stay connected).
  /usr/sbin/haproxy-cfg || { err "HAProxy was not updated; the API is not reachable yet."; return 1; }
  ok "API installed."
  do_status
}

do_uninstall() {
  systemctl disable --now vpnauto-api.service vpnauto-api.socket vpnauto-api-exec.socket >/dev/null 2>&1
  rm -f "${UNIT_DIR}/vpnauto-api.socket" "${UNIT_DIR}/vpnauto-api.service" \
        "${UNIT_DIR}/vpnauto-api-exec.socket" "${UNIT_DIR}/vpnauto-api-exec@.service"
  systemctl daemon-reload
  [[ -x /usr/sbin/haproxy-cfg ]] && /usr/sbin/haproxy-cfg >/dev/null
  rm -rf "$API_LIB" "$API_SHARE"
  # Removed on purpose: post-update (menu-update) installs it again only
  # after "api-setup install".
  [[ -d /usr/sbin/vpnauto ]] && : >/usr/sbin/vpnauto/api.removed
  if [[ "${1:-}" == "--purge" ]]; then
    rm -rf "$API_CONF"
    getent passwd "$API_USER" >/dev/null && userdel "$API_USER" 2>/dev/null
  fi
  ok "API removed${1:+ (token deleted)}."
}

# After a script update: new server code, same token and settings.
do_refresh() {
  api_installed || return 0
  local before after
  before=$(api_files_sum)
  conf_dir && write_server && write_units && systemctl daemon-reload || return 1
  swagger_install >/dev/null 2>&1
  after=$(api_files_sum)
  # Restarted only when its code or units changed (requests wait on the
  # socket for the second it takes).
  [[ "$before" == "$after" ]] || systemctl try-restart vpnauto-api.service
  return 0
}

# One checksum over the server code and its units.
api_files_sum() {
  cat "$API_SERVER" "${UNIT_DIR}/vpnauto-api.socket" "${UNIT_DIR}/vpnauto-api.service" \
      "${UNIT_DIR}/vpnauto-api-exec.socket" "${UNIT_DIR}/vpnauto-api-exec@.service" 2>/dev/null | md5sum
}

do_status() {
  local d; d=$(get_domain)
  ui_header "WEBSITE API"
  if api_installed; then
    ui_kv "Status" "$(systemctl is-active vpnauto-api.service 2>/dev/null)"
  else
    ui_kv "Status" "not installed" "$YELLOW"; ui_foot; return 0
  fi
  ui_kv "Base URL"  "https://${d}/vps/"
  ui_kv ""          "http://${d}/vps/"
  ui_kv "Docs"      "https://${d}/vps/docs/index.html"
  ui_kv "Header"    "Authorization: <token>"
  ui_kv "Token"     "$(token_show)" "$CYAN"
  ui_rule
  echo -e " ${YELLOW}Any IP may call the API: the token is the only key, keep it"
  echo -e " secret (use it from your website's server, never in a browser).${NC}"
  ui_foot
}

print_server() {
  cat <<'PYEOF'
"""Website API of this panel (written by api-setup).

Runs as the unprivileged user vpnauto-api on a Unix socket that only HAProxy
can reach (HAProxy routes /vps/ to it on the HTTP and HTTPS ports and sets
X-Vpnauto-Client to the real client address). Account changes are handed to
the root helper api-exec over /run/vpnauto-api-exec.sock.

The paths, request bodies and answers are those of the "API 2.0" websites
are written for, so one website drives this panel and the panels it was
written for: {"meta": {"code", "status", "ip_address", "message"},
"data": {...}}, meta.ip_address being this server's public IP, the JSON
written the way Go writes it (no spaces; & < > as \\u0026 \\u003c \\u003e).

Auth: the token alone, from any client address ("Authorization: <token>"
or "Authorization: Bearer <token>"; /etc/vpnauto-api/token.sha256 holds its
SHA-256). An address that sends many wrong tokens gets 429 instead of 401
for a while, but the right token still passes from it: customers' tunnels
leave from this server's own address, which a website on this server
shares. The documentation under /vps/docs/ is public.
"""
import hashlib
import hmac
import html
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import urlsplit, unquote

CONF = os.environ.get("VPNAUTO_API_CONF", "/etc/vpnauto-api")
EXEC_SOCK = os.environ.get("VPNAUTO_API_EXEC", "/run/vpnauto-api-exec.sock")
ASSETS = os.environ.get("VPNAUTO_API_ASSETS", "/usr/share/vpnauto-api/swagger-ui")
LISTEN = os.environ.get("VPNAUTO_API_LISTEN", "")  # a Unix socket path, for tests
CLIENT_HEADER = "X-Vpnauto-Client"
VERSION = "2.9"
MAX_BODY = 16384
EXEC_TIMEOUT = 120
FAIL_LIMIT, FAIL_WINDOW = 20, 600          # wrong tokens per IP, seconds
FAILS_MAX = 20000                           # addresses counted at most
EXEC_SLOTS = threading.BoundedSemaphore(4)  # account changes at once
FACTS_TTL = 60                              # seconds the server IP and brand are kept
DEFAULT_BRAND = "vpnauto"
UNAUTHORIZED = "Status Unauthorization!, Please check your [key]"

SWAGGER_VERSION = "5.36.0"
# Used only when the files could not be downloaded at install time.
SWAGGER_SRI = {
    "swagger-ui.css": "sha384-z/AtSaOHGn5MJ5auAHXUypohywlIWLBZo1jeGmhdpVIbCnFhxAH92cwdV41oyINc",
    "swagger-ui-bundle.js": "sha384-fUpRgC19yPykTqzdrUbdAg8NTiu16NEKf9U12J+IJWCg8/1mEI8f2+PEIz60Wyd+",
    "swagger-ui-standalone-preset.js": "sha384-My2aDM4r2Mbm3ybHcubKm9O9U8FEjvF/O5nGvE9YK5dzqOTbWEKa79RPJ1krdMaF",
}
ASSET_TYPES = {
    "swagger-ui.css": "text/css; charset=utf-8",
    "swagger-ui-bundle.js": "application/javascript; charset=utf-8",
    "swagger-ui-standalone-preset.js": "application/javascript; charset=utf-8",
    "favicon-32x32.png": "image/png",
    "favicon-16x16.png": "image/png",
}

RE_USER = re.compile(r"[A-Za-z0-9_]{3,32}")
RE_PASS = re.compile(r"[A-Za-z0-9._-]{3,64}")
RE_UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
RE_TIME = re.compile(r"[0-9]{1,6}[mhd]")
# A password imported from Potato (restore: 1-128 printable characters).
# Accepted here only where it may be the account's own one sent back
# (unlock, PATCH): api-exec keeps it when it is, and holds any other value
# to PASS_RULE.
RE_PASS_KEPT = re.compile(r"[ -~]{1,128}")
USER_RULE = "3-32 characters: letters, numbers, _"
PASS_RULE = "3-64 characters: letters, numbers, . _ -"


class ApiError(Exception):
    """An answer other than success: HTTP status, message, and meta.code
    (the HTTP status unless given)."""

    def __init__(self, http, msg, code=None):
        super().__init__(msg)
        self.http, self.msg = http, msg
        self.code = http if code is None else code


# ---------------------------------------------------------------- input
def get(body, name, required=True):
    v = body.get(name)
    if v is None or (isinstance(v, str) and v.strip() == ""):
        if required:
            raise ApiError(400, f"{name} is required")
        return None
    return v


def opt(body, name, default=None):
    v = get(body, name, False)
    return default if v is None else v


def num(v, name, lo, hi):
    if isinstance(v, bool):
        raise ApiError(400, f"{name} must be a number")
    if isinstance(v, int):
        n = v
    elif isinstance(v, float) and v.is_integer():
        n = int(v)
    elif isinstance(v, str) and re.fullmatch(r"[0-9]{1,7}", v.strip()):
        n = int(v.strip())
    else:
        raise ApiError(400, f"{name} must be a number")
    if not lo <= n <= hi:
        raise ApiError(400, f"{name} must be {lo}-{hi}")
    return str(n)


def user(v, name="username"):
    if not isinstance(v, str) or not RE_USER.fullmatch(v):
        raise ApiError(400, f"{name} must be {USER_RULE}")
    return v


def password(v, name="password"):
    if not isinstance(v, str) or not RE_PASS.fullmatch(v):
        raise ApiError(400, f"{name} must be {PASS_RULE}")
    return v


def password_or_kept(v, name="password"):
    """A new password (PASS_RULE) or, maybe, the account's own imported one."""
    if isinstance(v, str) and not RE_PASS.fullmatch(v) and RE_PASS_KEPT.fullmatch(v):
        return v
    return password(v, name)


def secret(proto, v, name):
    if proto in ("vmess", "vless"):
        if not isinstance(v, str) or not RE_UUID.fullmatch(v):
            raise ApiError(400, f"{name} must be a UUID")
        return v.lower()
    return password(v, name)


def timelimit(v):
    if not isinstance(v, str) or not RE_TIME.fullmatch(v.strip()):
        raise ApiError(400, "timelimit must look like 30m, 2h or 1d")
    return v.strip()


def days(v, name="expired"):
    return num(v, name, 1, 3650)


def limitip(v):
    return num(v, "limitip", 0, 9999)


def kuota(v):
    return num(v, "kuota", 0, 999999)


def reset_bw(v):
    if not isinstance(v, str) or v.strip().lower() not in ("yes", "no"):
        raise ApiError(400, 'reset_bw must be "yes" or "no"')
    return v.strip().lower()


# --------------------------------------------------------------- routes
ROUTES = []


def route(method, path, kind, ok, body, fn):
    """One endpoint. KIND names its documentation (DOC_KINDS), OK the model
    of its answer, BODY its JSON body as (name, description, required,
    model), as the reference documentation has them. FN builds the api-exec
    request from the path parameters and the body (or raises ApiError)."""
    names = re.findall(r"{(\w+)}", path)
    rx = re.compile("^" + re.sub(r"{(\w+)}", r"([^/]+)", path) + "$")
    ROUTES.append({"method": method, "path": path, "rx": rx, "names": names,
                   "kind": kind, "ok": ok, "body": body, "fn": fn})


B_SSH = ("request", "body json", True, "models.SshVpnInput")
B_XRAY = ("request", "for uuidv2 optional", True, "models.XrayCreateInput")
B_TRIAL = ("request", "10m", True, "models.TrialAccount")
B_RENEW = ("kuota", "fill in", False, "models.RenewAccountInput")
B_MODIFY = ("kuota", "fill in", False, "models.ModifyAccountInput")
B_IP = ("request", "body json", True, "models.IPStyle")
B_IPALL = ("request", "body json", True, "models.IPAllStyle")
B_BW = ("request", "reset_bw = yes or no", True, "models.BWStyle")
B_BWALL = ("request", "reset_bw = yes or no", True, "models.BWAllStyle")
CHANGED = "models.FeaturesChangeStyle"


def add_account_routes(p):
    """The endpoints of one protocol: sshvpn, vmess, vless, trojan, the
    reference API's."""
    ssh = p == "sshvpn"
    xray = not ssh
    style = "models.SshVpnStyle" if ssh else "models.Create_xray"

    def ex(action, *args):
        # The api-exec request: ssh-ACTION or xr-ACTION PROTO.
        if ssh:
            return ["ssh-" + action, *args]
        return ["xr-" + action, p, *args]

    def path_user(pp):
        return user(pp["username"])

    if ssh:
        route("POST", "/vps/sshvpn", "create", style, B_SSH, lambda pp, b: ex(
            "create", user(get(b, "username")), password(get(b, "password")),
            limitip(get(b, "limitip")), days(get(b, "expired"))))
    else:
        # uuidv2 is optional: a UUID of one's own (Trojan: a password).
        route("POST", f"/vps/{p}all", "create", style, B_XRAY, lambda pp, b: ex(
            "create", user(get(b, "username")), limitip(get(b, "limitip")),
            days(get(b, "expired")), kuota(get(b, "kuota")),
            "" if opt(b, "uuidv2") is None else secret(p, opt(b, "uuidv2"), "uuidv2")))

    # A random username; timelimit 30m, 2h, 1d (at most 7d). Optional, not in
    # the reference: limitip (default 1) and, but for SSH, kuota (GB, 0).
    route("POST", "/vps/trialsshvpn" if ssh else f"/vps/trial{p}all",
          "trial", style, B_TRIAL, lambda pp, b: ex(
              "trial", timelimit(get(b, "timelimit")), limitip(opt(b, "limitip", 1)),
              *([] if ssh else [kuota(opt(b, "kuota", 0))])))

    route("GET", f"/vps/checkconfig{p}/{{username}}", "check", style, None,
          lambda pp, b: ex("get", path_user(pp)))
    route("DELETE", f"/vps/delete{p}/{{username}}", "delete", "models.DeleteAccount", None,
          lambda pp, b: ex("delete", path_user(pp)))
    # expired = days added (from the current expiry, or from now if it has
    # passed). Xray: the traffic used is reset, and "kuota" in
    # the body (GB) sets the quota too; SSH has no quota.
    route("PATCH", f"/vps/renew{p}/{{username}}/{{expired}}", "renew", "models.RenewAccountStyle", B_RENEW,
          lambda pp, b: ex("renew", path_user(pp), days(pp["expired"]),
                           *([] if ssh or opt(b, "kuota") is None else [kuota(opt(b, "kuota"))])))
    route("PATCH", f"/vps/lock{p}/{{username}}", "lock", "models.LockandUnlocked", None,
          lambda pp, b: ex("lock", path_user(pp)))
    if ssh:
        # The password in the path becomes the account's password.
        route("PATCH", "/vps/unlocksshvpn/{username}/{password}", "lock", "models.LockandUnlocked", None,
              lambda pp, b: ex("unlock", path_user(pp), password_or_kept(pp["password"])))
    else:
        route("PATCH", f"/vps/unlock{p}/{{username}}", "lock", "models.LockandUnlocked", None,
              lambda pp, b: ex("unlock", path_user(pp)))
    # pass_uuid: the new password (SSH, Trojan) or UUID.
    route("PATCH", f"/vps/modify{p}", "modify", "models.ModifyAccountStyle", B_MODIFY,
          lambda pp, b: ex("modify", user(get(b, "username")),
                           secret(p, get(b, "pass_uuid"), "pass_uuid") if xray
                           else password(get(b, "pass_uuid"), "pass_uuid")))
    route("POST", f"/vps/changelimip{p}", "limip", CHANGED, B_IP,
          lambda pp, b: ex("limitip", user(get(b, "username")), limitip(get(b, "limitip"))))
    route("POST", f"/vps/changelimipall{p}", "limipall", CHANGED, B_IPALL,
          lambda pp, b: ex("limitip", "*", limitip(get(b, "limitip"))))
    if not ssh:  # SSH traffic is not counted per account
        route("POST", f"/vps/changelimbw{p}", "limbw", CHANGED, B_BW,
              lambda pp, b: ex("quota", user(get(b, "username")), kuota(get(b, "kuota")),
                               reset_bw(get(b, "reset_bw"))))
        route("POST", f"/vps/changelimbwall{p}", "limbwall", CHANGED, B_BWALL,
              lambda pp, b: ex("quota", "*", kuota(get(b, "kuota")), reset_bw(get(b, "reset_bw"))))


for _p in ("sshvpn", "vmess", "vless", "trojan"):
    add_account_routes(_p)


# ------------------------------------------------------- /vps/new/ (2.9)
# Potato Tunneling's "API 2.9": /vps/new/{proto}[/trial|/{username}] and
# /vps/new/features/bot_config, answered as {"meta": {"code", "message",
# "success"}, "data": ...}. The checks here are repeated by api-exec
# (api-v2.sh), which does the work.
V2_PROTOS = ("ssh", "openvpn", "vmess", "vless", "trojan", "zivpn")
# Potato's protocols this panel does not have: 503, as a Potato server
# without that service answers (NoobzVPN, Hysteria2, L2TP and WireGuard
# were here 2026-12-08 and taken out 2026-12-09). ZiVPN not installed on
# this server answers 503 from api-exec.
V2_ABSENT = ("hysteria", "l2tp", "noobzvpns", "wireguard")
V2_TAGS = {"ssh": "SSH", "openvpn": "OpenVPN", "vmess": "VMess", "vless": "VLess", "trojan": "Trojan",
           "zivpn": "ZiVPN"}
RE_V2_USER = re.compile(r"[A-Za-z0-9_]{4,17}")
RE_V2_BY = re.compile(r"[A-Za-z0-9 ]{0,17}")
RE_V2_DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")


def v2_lang(headers):
    v = (headers.get("Accept-Language", "") if headers else "").strip().lower()
    return "id" if v[:2] == "id" else "en"


def v2_t(lang, en, id_):
    return id_ if lang == "id" else en


def v2_int(body, name, lo, hi):
    """An integer field (a JSON number, or digits in a string); None when
    absent, null or ""."""
    v = body.get(name)
    if v is None or (isinstance(v, str) and v.strip() == ""):
        return None
    if isinstance(v, bool):
        raise ApiError(400, f"{name} must be a number")
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    if isinstance(v, str) and re.fullmatch(r"-?[0-9]{1,10}", v.strip()):
        v = int(v.strip())
    if not isinstance(v, int):
        raise ApiError(400, f"{name} must be a number")
    if not lo <= v <= hi:
        raise ApiError(400, f"{name} must be {lo} to {hi}")
    return v


def v2_bool(body, name):
    v = body.get(name)
    if v is None or v == "":
        return None
    if isinstance(v, bool):
        return v
    if isinstance(v, str) and v.strip().lower() in ("true", "false"):
        return v.strip().lower() == "true"
    raise ApiError(400, f"{name} must be true or false")


def v2_str(body, name, rx=None, rule=""):
    v = body.get(name)
    if v is None:
        return ""
    if not isinstance(v, str):
        raise ApiError(400, f"{name} must be a string")
    v = v.strip()
    if v and rx is not None and not rx.fullmatch(v):
        raise ApiError(400, f"{name}: {rule}")
    return v


def v2_secret(proto, v, lang, raw=None):
    """pass_uuid, checked. RAW (PATCH): the value as sent, which is passed
    on when it fails the rule but may be the account's own imported
    password (api-exec decides)."""
    if not v:
        return ""
    if proto in ("vmess", "vless"):
        if not RE_UUID.fullmatch(v):
            raise ApiError(400, v2_t(lang, "pass_uuid must be a UUID", "pass_uuid harus UUID"))
        return v.lower()
    if not (RE_PASS.fullmatch(v) and len(v) <= 36):
        if isinstance(raw, str) and RE_PASS_KEPT.fullmatch(raw):
            return raw
        raise ApiError(400, v2_t(lang, "pass_uuid: 3-36 characters (letters, numbers, . _ -)",
                                 "pass_uuid: 3-36 karakter (huruf, angka, . _ -)"))
    return v


def v2_user(v, lang):
    if not isinstance(v, str) or not RE_V2_USER.fullmatch(v):
        raise ApiError(400, v2_t(lang, "username: 4-17 characters (letters, numbers, _)",
                                 "username: 4-17 karakter (huruf, angka, _)"))
    return v


def v2_query(qs):
    """The query string as a dict, the first value of each name."""
    out = {}
    for part in (qs or "").split("&"):
        if not part:
            continue
        k, _, v = part.partition("=")
        k = unquote(k.replace("+", " "))
        if k not in out:
            out[k] = unquote(v.replace("+", " "))
    return out


def v2_list_req(q, lang):
    r = {}
    for name, lo, hi in (("page", 1, 1000000), ("per_page", 1, 100)):
        if q.get(name, "") != "":
            r[name] = v2_int(q, name, lo, hi)
    for name, allowed in (("online", ("true", "false")), ("limit_ip", ("1", "2")), ("max_bw", ("1", "2")),
                          ("banned_until", ("1", "2")), ("type", ("NORMAL", "TRIAL")),
                          ("status_lock", ("LOCKED", "UNLOCKED")), ("status", ("ACTIVE", "RECOVERY"))):
        v = q.get(name, "").strip()
        if v == "":
            continue
        if name == "online":
            v = v.lower()
        if v not in allowed:
            raise ApiError(400, f"{name}: " + " / ".join(allowed))
        r[name] = v
    by = q.get("created_by", "").strip()
    if by:
        if not RE_V2_BY.fullmatch(by):
            raise ApiError(400, "created_by: " + v2_t(lang, "at most 17 letters, numbers and spaces",
                                                      "maksimal 17 huruf, angka dan spasi"))
        r["created_by"] = by
    for k in ("created", "expired", "updated"):
        for e in ("start", "end"):
            v = q.get(f"{k}_{e}", "").strip()
            if v:
                if not RE_V2_DATE.fullmatch(v):
                    raise ApiError(400, f"{k}_{e}: YYYY-MM-DD")
                r[f"{k}_{e}"] = v
    return r


def v2_create_req(proto, b, lang):
    return {"username": v2_user(b.get("username"), lang),
            "days": v2_int(b, "days", 1, 365) or v2_fail_days(lang),
            "pass_uuid": v2_secret(proto, v2_str(b, "pass_uuid"), lang),
            "limit_ip": v2_int(b, "limit_ip", 0, 9999) or 0,
            "quota": v2_int(b, "quota", 0, 999999) or 0,
            "device": v2_str(b, "device", re.compile(r"PONSEL|STB"), "PONSEL / STB"),
            "created_by": v2_str(b, "created_by", RE_V2_BY,
                                 v2_t(lang, "at most 17 letters, numbers and spaces", "maksimal 17 huruf, angka dan spasi"))}


def v2_fail_days(lang):
    raise ApiError(400, v2_t(lang, "days is required: 1-365", "days wajib: 1-365"))


def v2_trial_req(proto, b, lang):
    u = v2_str(b, "username")
    return {"username": v2_user(u, lang) if u else "",
            "time": v2_int(b, "time", 120, 604800),
            "pass_uuid": v2_secret(proto, v2_str(b, "pass_uuid"), lang),
            "limit_ip": v2_int(b, "limit_ip", 0, 9999) or 0,
            "quota": v2_int(b, "quota", 0, 999999) or 0,
            "created_by": v2_str(b, "created_by", RE_V2_BY,
                                 v2_t(lang, "at most 17 letters, numbers and spaces", "maksimal 17 huruf, angka dan spasi"))}


def v2_patch_req(proto, users, b, lang):
    names = users.split(",")
    if users != "0":
        if "0" in names:
            raise ApiError(400, v2_t(lang, "'0' (all accounts) cannot be mixed with usernames",
                                     "'0' (semua akun) tidak bisa dicampur dengan username"))
        if not 1 <= len(names) <= 500 or not all(RE_USER.fullmatch(n) for n in names):
            raise ApiError(400, v2_t(lang, "Invalid username", "Username tidak valid"))
    r = {"username": users,
         "days": v2_int(b, "days", -3650, 3650),
         "banned": v2_int(b, "banned", -31536000, 31536000),
         "limit_ip": v2_int(b, "limit_ip", -10000, 9999),
         "quota": v2_int(b, "quota", -10000, 999999),
         "is_replace": v2_bool(b, "is_replace"),
         "recover": v2_bool(b, "recover"),
         "unlock": v2_bool(b, "unlock"),
         "reset_bandwidth_usage": v2_bool(b, "reset_bandwidth_usage"),
         "pass_uuid": v2_secret(proto, v2_str(b, "pass_uuid"), lang, b.get("pass_uuid")),
         "created_by": v2_str(b, "created_by", RE_V2_BY,
                              v2_t(lang, "at most 17 letters, numbers and spaces", "maksimal 17 huruf, angka dan spasi"))}
    ban = r["banned"] or 0
    if ban and r["pass_uuid"]:
        raise ApiError(400, v2_t(lang, "banned cannot be combined with pass_uuid", "banned tidak bisa digabung dengan pass_uuid"))
    if ban and r["unlock"]:
        raise ApiError(400, v2_t(lang, "banned cannot be combined with unlock", "banned tidak bisa digabung dengan unlock"))
    if r["is_replace"] and ((r["limit_ip"] or 0) < 0 or (r["quota"] or 0) < 0):
        raise ApiError(400, v2_t(lang, "with is_replace, limit_ip and quota cannot be negative",
                                 "dengan is_replace, limit_ip dan quota tidak boleh negatif"))
    if r["recover"] and (r["unlock"] or ban or r["reset_bandwidth_usage"]):
        raise ApiError(400, v2_t(lang, "recover cannot be combined with unlock, banned or reset_bandwidth_usage",
                                 "recover tidak bisa digabung dengan unlock, banned atau reset_bandwidth_usage"))
    if r["pass_uuid"] and (users == "0" or len(names) > 1):
        raise ApiError(400, v2_t(lang, "pass_uuid cannot be used for many accounts at once",
                                 "pass_uuid tidak bisa untuk banyak akun sekaligus"))
    return {k: v for k, v in r.items() if v is not None}


def v2_bot_req(q):
    r = {}
    for k in ("chat_id", "bot_notif", "bot_backup", "send_bot_notif", "send_bot_backup"):
        v = q.get(k, "").strip()
        if v:
            r[k] = v
    if "chat_id" in r and not re.fullmatch(r"-?[0-9]{1,20}", r["chat_id"]):
        raise ApiError(400, "chat_id must be a number")
    for k in ("bot_notif", "bot_backup"):
        if k in r and not re.fullmatch(r"[0-9]{5,12}:[A-Za-z0-9_-]{30,64}", r[k]):
            raise ApiError(400, f"{k} is not a bot token")
    for k in ("send_bot_notif", "send_bot_backup"):
        if k in r:
            r[k] = r[k].lower()
            if r[k] not in ("true", "false"):
                raise ApiError(400, f"{k} must be true or false")
    return r


def v2_route(method, parts, query, read_body, lang):
    """(api-exec action, request) for /vps/new/... split into PARTS; raises
    ApiError(404/405) for anything else."""
    if parts[:2] == ["features", "bot_config"] and len(parts) == 2:
        if method in ("GET", "HEAD"):
            return "v2-bot-get", {}
        if method == "PATCH":
            return "v2-bot-set", v2_bot_req(query)
        raise ApiError(405, "Method not allowed, use GET, PATCH")
    if not parts or not 1 <= len(parts) <= 2:
        raise ApiError(404, "Endpoint not found")
    proto = parts[0]
    if proto in V2_ABSENT:
        raise ApiError(503, v2_t(lang, f"{proto} is not available on this server",
                                 f"{proto} tidak tersedia di server ini"))
    if proto not in V2_PROTOS:
        raise ApiError(404, "Endpoint not found")
    req = {"proto": proto}
    if len(parts) == 1:
        if method in ("GET", "HEAD"):
            req.update(v2_list_req(query, lang))
            return "v2-list", req
        if method == "POST":
            req.update(v2_create_req(proto, read_body(), lang))
            return "v2-create", req
        raise ApiError(405, "Method not allowed, use GET, POST")
    if parts[1] == "trial" and method == "POST":
        req.update(v2_trial_req(proto, read_body(), lang))
        return "v2-trial", req
    name = parts[1]
    if method == "PATCH":
        req.update(v2_patch_req(proto, name, read_body(), lang))
        return "v2-patch", req
    if not RE_USER.fullmatch(name):
        raise ApiError(400, v2_t(lang, "Invalid username", "Username tidak valid"))
    req["username"] = name
    if method in ("GET", "HEAD"):
        return "v2-get", req
    if method == "DELETE":
        return "v2-delete", req
    raise ApiError(405, "Method not allowed, use GET, DELETE, PATCH")


# ------------------------------------------------------------ swagger
# The documentation is the reference API's, operation for operation (tags,
# summaries, parameters and models as it has them), with this panel's name.
DOC_KINDS = {  # kind: tag, summary (= description)
    "create": ("Create Account", "Create Account"),
    "trial": ("Trial Account", "Create Trial Account"),
    "check": ("Check Config Account", "Check Config Account"),
    "delete": ("Delete Account", "Delete Account"),
    "renew": ("Renew Account", "Renew Account"),
    "lock": ("Lock/Unlock Account", "Lock/Unlock Account"),
    "modify": ("Modify Account", "Modify Account"),
    "limip": ("Change Limit IP Account", "Change Limit IP Account"),
    "limipall": ("Change Limit IP All Account", "Change Limit IP All Account"),
    "limbw": ("Change Limit Quota Account", "Change Limit Quota Account"),
    "limbwall": ("Change Limit Quota All Account", "Change Limit Quota All Account"),
}
STR, INT = {"type": "string"}, {"type": "integer"}


def ref(model):
    return {"$ref": "#/definitions/" + model}


def obj(props, required=()):
    o = {"type": "object"}
    if required:
        o["required"] = sorted(required)
    o["properties"] = dict(sorted(props.items()))
    return o


def strs(*names):
    return {n: STR for n in names}


META = obj({"code": INT, "ip_address": STR, "message": STR, "status": STR})


def answer_model(data):
    return obj({"data": obj(data), "meta": META})


DEFINITIONS = dict(sorted({
    "models.BWAllStyle": obj({"kuota": INT, "reset_bw": STR}, ("kuota", "reset_bw")),
    "models.BWStyle": obj({"kuota": INT, "reset_bw": STR, "username": STR},
                          ("kuota", "reset_bw", "username")),
    "models.Create_xray": obj({"data": ref("models.Data"), "meta": ref("models.Meta")}),
    "models.Data": obj({**strs("CITY", "ISP", "expired", "hostname", "pubkey", "servername", "time",
                               "username", "uuid"),
                        "link": ref("models.Link"), "path": ref("models.Path"),
                        "port": ref("models.Port")}),
    "models.DeleteAccount": answer_model(strs("username")),
    "models.FeaturesChangeStyle": answer_model(strs("message", "username")),
    "models.IPAllStyle": obj({"limitip": INT}, ("limitip",)),
    "models.IPStyle": obj({"limitip": INT, "username": STR}, ("limitip", "username")),
    "models.Link": obj(strs("grpc", "none", "tls", "upntls", "uptls")),
    "models.LockandUnlocked": answer_model(strs("expired", "pass_uuid", "status_lock", "username")),
    "models.Meta": META,
    "models.ModifyAccountInput": obj(strs("pass_uuid", "username"), ("pass_uuid", "username")),
    "models.ModifyAccountStyle": answer_model(strs("pass_uuid", "username")),
    "models.Path": obj(strs("grpc", "multi", "stn", "up")),
    "models.Port": obj(strs("any", "none", "tls")),
    "models.RenewAccountInput": obj({"kuota": INT}),
    "models.RenewAccountStyle": answer_model(strs("from", "quota", "to", "username")),
    "models.ResponseHandlerOld": obj({"data": {"type": "object"}, "meta": META}),
    "models.SshVpnInput": obj({"expired": INT, "limitip": INT, "password": STR, "username": STR},
                              ("expired", "limitip", "password", "username")),
    "models.SshVpnStyle": answer_model({
        **strs("CITY", "ISP", "exp", "hostname", "password", "pubkey", "servername", "time", "username"),
        "payloadws": obj(strs("payloadcdn", "payloadwithpath")),
        "port": obj({**strs("any", "none", "slowdns", "tls", "udpcustom", "udpgw"),
                     "ovpnohp": INT, "ovpntcp": INT, "ovpnudp": INT, "squid": INT, "sshohp": INT})}),
    "models.TrialAccount": obj({"timelimit": STR}, ("timelimit",)),
    "models.XrayCreateInput": obj({"expired": INT, "kuota": INT, "limitip": INT, "username": STR,
                                   "uuidv2": STR}, ("expired", "kuota", "limitip", "username")),
}.items()))


# The /vps/new/ documentation: Potato's 2.9 models and operations.
def _f(t, ex=None, desc=None, **kw):
    o = {"type": t} if t in ("string", "integer", "boolean", "object") else {"$ref": "#/definitions/" + t}
    if desc:
        o["description"] = desc
    if ex is not None:
        o["example"] = ex
    o.update(kw)
    return o


def _arr(t):
    return {"type": "array", "items": _f(t)}


def _m(**props):
    return {"type": "object", "properties": dict(sorted(props.items()))}


V2_SESSION = _m(connected_since=_f("string", "28-06-2026 17:01:28"),
                pid_ip=_f("string", "192.168.1.1 or 13424"), protocol=_f("string", "dropbear"))
V2_DEFS = {
    "dto.BannedReason": _m(session=_arr("dto.LoginSession"), total_login=_f("integer", 1)),
    "dto.BotConfigResponse": _m(chat_id=_f("integer"), send_bot_backup=_f("boolean"), send_bot_notif=_f("boolean"),
                                token_bot_backup=_f("string"), token_bot_notif=_f("string"),
                                username_bot_backup=_f("string"), username_bot_notif=_f("string")),
    "dto.Domain": _m(cloudfront=_f("dto.StatusAndValue"), dns=_f("dto.StatusAndValue"),
                     proxied=_f("dto.StatusAndValue"), wildcard=_f("dto.StatusAndValues")),
    "dto.InputGroupCreate": _m(
        created_by=_f("string", desc="Optional. Max: 17 characters (alphanumeric and spaces only)."),
        days=_f("integer", desc="Required. Value range: 1-365 days."),
        device=_f("string", "", "Optional. PONSEL or STB: limit_ip and quota from the server's defaults "
                               "(/usr/sbin/vpnauto/api-device.conf; PONSEL 2 IP, STB 1 IP, unlimited quota).",
                  enum=["PONSEL", "STB"]),
        limit_ip=_f("integer", desc="Optional. Default: 0 (No limit). Ignored if 'device' is provided."),
        pass_uuid=_f("string", desc="Length: 3-36 characters (VMess/VLESS: a UUID). Generated if empty."),
        quota=_f("integer", desc="Optional. Unit: GB. Default: 0 (Unlimited). Xray only (SSH traffic is not counted)."),
        username=_f("string", desc="Required. Length: 4-17 characters.")),
    "dto.InputGroupPatch": _m(
        banned=_f("integer", 7200, "Ban duration adjustment in SECONDS: positive starts or extends a ban (LOCKED), "
                                   "negative shortens it (unlocked when it ends). Not with pass_uuid or unlock."),
        created_by=_f("string", "potato", "New creator/reseller; applied when the account is UNLOCKED (or unlock is true)."),
        days=_f("integer", 5, "Days to add or remove (negative). A reduction past the end DELETES the account."),
        is_replace=_f("boolean", False, "true: limit_ip and quota REPLACE the current values (not negative)."),
        limit_ip=_f("integer", 2, "Added (or set with is_replace). -10000 = no limit; a reduction stops at 1."),
        pass_uuid=_f("string", "supersecret123/UUID", "New password/UUID; applied when UNLOCKED (or unlock is true). "
                                                      "Not with banned, not for many accounts at once. "
                                                      "The current one sent back is no change (any characters)."),
        quota=_f("integer", 100, "GB added (or set with is_replace). -10000 = unlimited; a reduction stops at 1 GB."),
        recover=_f("boolean", False, "Bring a RECOVERY account back as ACTIVE. days, quota and limit_ip are the new "
                                     "values (days 0 keeps an expiry still in the future). Not with unlock, banned "
                                     "or reset_bandwidth_usage."),
        reset_bandwidth_usage=_f("boolean", False, "Clear the traffic used back to 0B."),
        unlock=_f("boolean", False, "Unlock the account (any lock).")),
    "dto.InputGroupTrial": _m(
        created_by=_f("string", desc="Optional. Max: 17 characters (alphanumeric and spaces only)."),
        limit_ip=_f("integer", desc="Optional. Default: 0 (No limit)."),
        pass_uuid=_f("string", desc="Auto-generated if empty."),
        quota=_f("integer", desc="Optional. Unit: GB. Default: 0 (Unlimited)."),
        time=_f("integer", desc="Active duration in seconds. Min: 120 (max 604800). Default: TRIAL_TIME in "
                                "api-device.conf, else 3600."),
        username=_f("string", desc="Auto-generated if empty.")),
    "dto.ListAccountData": _m(
        banned_reason=_f("dto.BannedReason", desc="Only when banned_until > 0"),
        banned_until=_f("integer", 1781927746), created_at=_f("integer", 1784699748),
        created_by=_f("string", "potato"), expired_at=_f("integer", 1784699748),
        id=_f("string", "abcdefgh-ijkl-mnop-qrst-uvwxyz012345"), limit_ip=_f("integer", 5),
        links=_f("xraytools.ResultLink"), max_bw=_f("integer", 1073741824), max_bw_human=_f("string", "1GB"),
        ns=_f("string", "ns.sub.example.com"), online=_f("dto.OnlineUser"), password=_f("string", "sotoayam"),
        pubkey=_f("string", "pubkey"), remove_reason=_f("dto.RemoveReason", desc="Only for RECOVERY status"),
        status=_f("string", "ACTIVE"), status_lock=_f("string", "UNLOCKED"), type=_f("string", "NORMAL"),
        updated_at=_f("integer", 1784699748), url_config=_f("string"), url_detail=_f("string"),
        use_bw=_f("integer", 1073741824), use_bw_human=_f("string", "1GB"), username=_f("string", "potato")),
    "dto.ListAccountResponse": _m(accounts=_arr("dto.ListAccountData"), pages=_f("dto.PageInfo")),
    "dto.LoginSession": V2_SESSION,
    "dto.OnlineUser": _m(session=_arr("dto.OnlineUserSession"), total_login=_f("integer", 1)),
    "dto.OnlineUserSession": V2_SESSION,
    "dto.PageInfo": _m(current_page=_f("integer", 1), next_page=_f("string", "2"), per_page=_f("integer", 25),
                       prev_page=_f("string", ""), total_data=_f("integer", 45), total_page=_f("integer", 2)),
    "dto.PatchAccountResponse": _m(
        bandwidth_usage=_f("dto.PatchBandwidthUsageResponse"), banned=_f("dto.PatchBannedResponse"),
        created_by=_f("dto.PatchCreatedByResponse"), days=_f("dto.PatchDaysResponse"),
        limit_ip=_f("dto.PatchLimitIPResponse"), pass_uuid=_f("dto.PatchPassUuidResponse"),
        quota=_f("dto.PatchQuotaResponse"), reason=_f("string", ""), recovery=_f("dto.PatchRecoveryResponse"),
        status=_f("boolean", True), status_lock=_f("dto.PatchStatusLockResponse"), username=_f("string", "potato")),
    "dto.PatchBandwidthUsageResponse": _m(after=_f("integer", 0), after_human=_f("string", "0B"),
                                          before=_f("integer", 1073741824), before_human=_f("string", "1GB")),
    "dto.PatchBannedResponse": _m(after=_f("integer", 1771943086), before=_f("integer", 1771941286),
                                  success=_f("boolean", True), value=_f("integer", 1800)),
    "dto.PatchCreatedByResponse": _m(after=_f("string", "potato"), before=_f("string", "john doe"),
                                     success=_f("boolean", True)),
    "dto.PatchDaysResponse": _m(after=_f("integer", 1784699748), before=_f("integer", 1784699748),
                                status=_f("string", "UPDATED", enum=["UPDATED", "DELETED", "ERROR"]),
                                value=_f("integer", 5)),
    "dto.PatchLimitIPResponse": _m(after=_f("integer", 4), before=_f("integer", 2), value=_f("integer", 2)),
    "dto.PatchPassUuidResponse": _m(after=_f("string", "new_pass_uuid"), before=_f("string", "old_pass_uuid"),
                                    success=_f("boolean", True)),
    "dto.PatchQuotaResponse": _m(after=_f("integer", 11811160064), after_human=_f("string", "11GB"),
                                 before=_f("integer", 1073741824), before_human=_f("string", "1GB"),
                                 value=_f("integer", 10737418240)),
    "dto.PatchRecoveryResponse": _m(created_by=_f("string", "potato"), expired_at=_f("integer", 1784699748),
                                    limit_ip=_f("integer", 2), max_bw=_f("integer", 1073741824),
                                    max_bw_human=_f("string", "1GB"), pass_uuid=_f("string", "supersecret123/UUID")),
    "dto.PatchStatusLockResponse": _m(after=_f("string", "UNLOCKED"), before=_f("string", "LOCKED")),
    "dto.PortKeep": _m(none=_f("string", "80, 8080"), none_arr=_arr("integer"), tls=_f("string", "443, 8443"),
                       tls_arr=_arr("integer")),
    "dto.PortOpenVPN": _m(none=_f("string", "80"), none_arr=_arr("integer"), ohp=_f("string", "9088"),
                          squid=_f("string", "3128"), tcp=_f("string", "80, 1194"), tls=_f("string", "443"),
                          tls_arr=_arr("integer"), udp=_f("string", "25000")),
    "dto.PortSSH": _m(none=_f("string", "80, 8080"), none_arr=_arr("integer"), ohp=_f("string", "9080"),
                      slowdns=_f("string", "53, 5300"), squid=_f("string", "3128"), tls=_f("string", "443, 8443"),
                      tls_arr=_arr("integer"), udpcustom=_f("string", "1-65535"), udpgw=_f("string", "7100-7600")),
    "dto.RemoveReason": _m(expired=_f("boolean", False), total_use_bw=_f("integer", 1073741824),
                           total_use_bw_human=_f("string", "1GB")),
    "dto.StatusAndValue": _m(status=_f("boolean", True), value=_f("string", "sub.example.com")),
    "dto.StatusAndValues": _m(status=_f("boolean", True), values=_arr("string")),
    "dto.StyleOpenVPNNew": _m(city=_f("string", "Jakarta"), created_by=_f("string", "potato"),
                              domain=_f("dto.Domain"), expired_at=_f("integer", 1784699748), id=_f("string"),
                              isp=_f("string", "PTN"), limit_ip=_f("integer", 5), max_bw=_f("integer", 0),
                              max_bw_human=_f("string", "0B"), password=_f("string", "sotoayam"),
                              ports=_f("dto.PortOpenVPN"), url_config=_f("string"), url_detail=_f("string"),
                              username=_f("string", "potato")),
    "dto.StyleSSHNew": _m(city=_f("string", "Jakarta"), created_by=_f("string", "potato"), domain=_f("dto.Domain"),
                          expired_at=_f("integer", 1784699748), id=_f("string"), isp=_f("string", "PTN"),
                          limit_ip=_f("integer", 5), max_bw=_f("integer", 0), max_bw_human=_f("string", "0B"),
                          ns=_f("string", "ns.sub.example.com"), password=_f("string", "sotoayam"),
                          ports=_f("dto.PortSSH"), pubkey=_f("string", "pubkey"), url_detail=_f("string"),
                          username=_f("string", "potato")),
    "dto.StyleXRAYNew": _m(city=_f("string", "Jakarta"), created_by=_f("string", "potato"), domain=_f("dto.Domain"),
                           expired_at=_f("integer", 1784699748), id=_f("string"), isp=_f("string", "PTN"),
                           limit_ip=_f("integer", 5), links=_f("xraytools.ResultLink"),
                           max_bw=_f("integer", 1073741824), max_bw_human=_f("string", "1GB"),
                           ports=_f("dto.PortKeep"), url_detail=_f("string"), username=_f("string", "potato"),
                           uuid=_f("string")),
    "response.Meta": _m(code=_f("integer", 200), message=_f("string", "OK"), success=_f("boolean", True)),
    "response.Failure": _m(meta=_f("response.Meta")),
    "xraytools.Link": _m(link=_f("string"), path=_f("string")),
    "xraytools.LinkGRPC": _m(link=_f("string"), serviceName=_f("string")),
    "xraytools.LinkTCP": _m(link=_f("string")),
    "xraytools.ResultLink": _m(grpc=_f("xraytools.LinkGRPC"), httpupgrade=_f("xraytools.Link"),
                               tcp=_f("xraytools.LinkTCP"), ws=_f("xraytools.Link"), xhttp=_f("xraytools.Link")),
}
V2_ERRORS = {"400": "Bad Request", "404": "Not Found", "409": "Conflict", "429": "Too Many Requests",
             "500": "Internal Server Error", "503": "Service Unavailable", "504": "Gateway Timeout"}
V2_LANG = {"type": "string", "default": "en", "enum": ["id", "en"], "description": "Language code",
           "name": "Accept-Language", "in": "header"}
V2_LIST_QUERY = [
    ("page", "integer", "Page number for pagination", None), ("per_page", "integer", "Number of data per page (Max: 100)", None),
    ("online", "boolean", "Filter by online status. If true, returns only currently active users.", None),
    ("limit_ip", "string", "Filter by IP Limit status. 1: Has Limit (>0), 2: Unlimited (=0)", None),
    ("max_bw", "string", "Filter by Bandwidth status. 1: Limited Kuota (>0), 2: Unlimited (=0)", None),
    ("banned_until", "string", "Filter by Ban status. 1: Currently Banned (>0), 2: Not Banned (=0)", None),
    ("type", "string", "Filter by Account Type", ["NORMAL", "TRIAL"]),
    ("status_lock", "string", "Filter by Lock Status", ["LOCKED", "UNLOCKED"]),
    ("status", "string", "Filter by Account Status", ["ACTIVE", "RECOVERY"]),
    ("created_by", "string", "Filter by Creator", None)] + [
    (f"{k}_{e}", "string", f"Filter {k[:-1] if k.endswith('d') else k} date {'from' if e == 'start' else 'until'} (YYYY-MM-DD)", None)
    for k in ("created", "expired", "updated") for e in ("start", "end")]


def _v2_ok(data):
    return {"description": "OK", "schema": {"allOf": [
        {"$ref": "#/definitions/response.Failure"},
        {"type": "object", "properties": {"data": data}}]}}


def _v2_op(tag, summary, params, ok, codes, desc=""):
    resp = {"200": ok} if ok else {"204": {"description": "No Content (SUCCESS)"}}
    for c in codes:
        resp[c] = {"description": V2_ERRORS[c], "schema": ref("response.Failure")}
    op = {"security": [{"Bearer": []}], "consumes": ["application/json"], "produces": ["application/json"],
          "tags": [tag], "summary": summary, "parameters": [V2_LANG] + params, "responses": resp}
    if desc:
        op["description"] = desc
    return op


def v2_doc_paths():
    paths = {}
    body = lambda m: {"description": "body json", "name": "request", "in": "body", "required": True, "schema": ref(m)}
    user = {"type": "string", "description": "Username", "name": "username", "in": "path", "required": True}
    allc = ["400", "409", "429", "500", "503", "504"]
    for p in V2_PROTOS:
        tag = V2_TAGS[p]
        style = {"ssh": "dto.StyleSSHNew", "openvpn": "dto.StyleOpenVPNNew"}.get(p, "dto.StyleXRAYNew")
        note = ("OpenVPN logs in with the SSH accounts on this server: these are the SSH accounts, shown with "
                "OpenVPN's ports and profile link." if p == "openvpn" else "")
        q = []
        for n, t, d, enum in V2_LIST_QUERY:
            x = {"type": t, "description": d, "name": n, "in": "query"}
            if enum:
                x["enum"] = enum
            q.append(x)
        paths[f"/vps/new/{p}"] = {
            "get": _v2_op(tag, "Get Accounts [NEW]", q, _v2_ok(ref("dto.ListAccountResponse")), ["404", "503"], note),
            "post": _v2_op(tag, "Create Account [NEW]", [body("dto.InputGroupCreate")], _v2_ok(ref(style)), allc, note)}
        paths[f"/vps/new/{p}/trial"] = {
            "post": _v2_op(tag, "Trial Account [NEW]", [body("dto.InputGroupTrial")], _v2_ok(ref(style)), allc)}
        multi = dict(user, description="Username. Support multiple users separated by comma WITHOUT space "
                                       "(e.g. user1,user2,user3). Set strictly to '0' to update ALL accounts at once. "
                                       "Mixing '0' with specific usernames (e.g. 0,user1) is forbidden and will "
                                       "return a Bad Request.")
        paths[f"/vps/new/{p}/{{username}}"] = {
            "get": _v2_op(tag, "Get Account [NEW]", [user], _v2_ok(ref("dto.ListAccountData")), ["404", "503"]),
            "delete": _v2_op(tag, "Delete Account [NEW]", [user], None, ["400", "404", "409", "429", "500", "503", "504"],
                             "An ACTIVE account goes to RECOVERY; a RECOVERY account is removed for good."),
            "patch": _v2_op(tag, "Patch Account [NEW]", [multi, body("dto.InputGroupPatch")],
                            _v2_ok({"type": "array", "items": ref("dto.PatchAccountResponse")}),
                            ["400", "404", "409", "429", "500", "503", "504"])}
    bq = [{"type": "string", "description": d, "name": n, "in": "query", **({"enum": ["true", "false"]} if n.startswith("send") else {})}
          for n, d in (("chat_id", "Telegram Chat ID. (**REQUIRED** if not previously configured)"),
                       ("bot_notif", "Token Bot notification"), ("bot_backup", "Token Bot backup"),
                       ("send_bot_notif", "Enable/Disable bot notification"),
                       ("send_bot_backup", "Enable/Disable bot backup"))]
    paths["/vps/new/features/bot_config"] = {
        "get": _v2_op("Features", "Bot Config Get [NEW]", [], _v2_ok(ref("dto.BotConfigResponse")), ["429"]),
        "patch": _v2_op("Features", "Bot Config [NEW]", bq, None, ["400", "429", "500"])}
    return paths


def operation(r):
    tag, text = DOC_KINDS[r["kind"]]
    params = [{"type": "string", "description": "fill in", "name": n, "in": "path", "required": True}
              for n in r["names"]]
    if r["body"]:
        name, desc, required, model = r["body"]
        p = {"description": desc, "name": name, "in": "body"}
        if required:
            p["required"] = True
        p["schema"] = ref(model)
        params.append(p)
    op = {"security": [{"Bearer": []}], "description": text,
          "consumes": ["application/json"], "produces": ["application/json"],
          "tags": [tag], "summary": text}
    if params:
        op["parameters"] = params
    op["responses"] = {"200": {"description": "OK", "schema": ref(r["ok"])},
                       "401": {"description": "Unauthorized", "schema": ref("models.ResponseHandlerOld")}}
    return op


def swagger_doc(brand):
    paths = {}
    for r in sorted(ROUTES, key=lambda r: r["path"]):
        paths.setdefault(r["path"], {})[r["method"].lower()] = operation(r)
    paths.update(v2_doc_paths())
    # host and basePath empty: Swagger UI calls the host and scheme the page
    # was loaded from (domain or IP, http or https).
    return {
        "schemes": [],
        "swagger": "2.0",
        "info": {"description": "", "title": f"{brand} API",
                 "license": {"name": "Apache 2.0", "url": "http://www.apache.org/licenses/LICENSE-2.0.html"},
                 "version": VERSION},
        "host": "",
        "basePath": "",
        "paths": paths,
        "definitions": dict(sorted({**DEFINITIONS, **V2_DEFS}.items())),
        "securityDefinitions": {"Bearer": {"type": "apiKey", "name": "Authorization", "in": "header"}},
    }


_DOC = {"brand": None, "json": b""}


def doc_json(brand):
    if _DOC["brand"] != brand:
        _DOC["json"] = json.dumps(swagger_doc(brand), indent=4, ensure_ascii=False).encode()
        _DOC["brand"] = brand
    return _DOC["json"]


def index_html(brand):
    local = all(os.path.isfile(os.path.join(ASSETS, f)) for f in SWAGGER_SRI)

    def src(f):
        if local:
            return f'"./{f}"'
        url = f"https://cdn.jsdelivr.net/npm/swagger-ui-dist@{SWAGGER_VERSION}/{f}"
        return f'"{url}" integrity="{SWAGGER_SRI[f]}" crossorigin="anonymous"'
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>{html.escape(brand)} API</title>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <link rel="stylesheet" type="text/css" href={src("swagger-ui.css")}>
  <link rel="icon" type="image/png" href="./favicon-32x32.png" sizes="32x32">
  <link rel="icon" type="image/png" href="./favicon-16x16.png" sizes="16x16">
  <style>
    html {{ box-sizing: border-box; overflow-y: scroll; }}
    *, *:before, *:after {{ box-sizing: inherit; }}
    body {{ margin: 0; background: #fafafa; }}
  </style>
</head>
<body>
<div id="swagger-ui"></div>
<script src={src("swagger-ui-bundle.js")}></script>
<script src={src("swagger-ui-standalone-preset.js")}></script>
<script src="./init.js"></script>
</body>
</html>
""".encode()


# Separate file, so a Content-Security-Policy without 'unsafe-inline' fits.
INIT_JS = b"""window.onload = function () {
  window.ui = SwaggerUIBundle({
    url: "doc.json",
    dom_id: "#swagger-ui",
    validatorUrl: null,
    persistAuthorization: false,
    presets: [SwaggerUIBundle.presets.apis, SwaggerUIStandalonePreset],
    plugins: [SwaggerUIBundle.plugins.DownloadUrl],
    layout: "StandaloneLayout",
    docExpansion: "list",
    deepLinking: true,
    defaultModelsExpandDepth: 1
  });
};
"""


def go_json(obj):
    """JSON as Go's encoder writes it: compact, UTF-8, HTML characters escaped."""
    s = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    for a, b in (("&", "\\u0026"), ("<", "\\u003c"), (">", "\\u003e"),
                 (" ", "\\u2028"), (" ", "\\u2029")):
        s = s.replace(a, b)
    return s.encode("utf-8", "replace")


# ------------------------------------------------------- access control
class FileCache:
    """Re-reads a small file when it changes, so a new token applies at once."""

    def __init__(self, path, parse):
        self.path, self.parse = path, parse
        self.key, self.value = None, parse("")
        self.lock = threading.Lock()

    def get(self):
        try:
            st = os.stat(self.path)
            key = (st.st_mtime_ns, st.st_size, st.st_ino)
        except OSError:
            key = None
        with self.lock:
            if key != self.key:
                text = ""
                if key is not None:
                    try:
                        with open(self.path, encoding="utf-8", errors="replace") as f:
                            text = f.read(65536)
                    except OSError:
                        text = ""
                self.key, self.value = key, self.parse(text)
            return self.value


def parse_hashes(text):
    return [h for h in (x.strip().lower() for x in text.splitlines()) if re.fullmatch(r"[0-9a-f]{64}", h)]


TOKENS = FileCache(os.path.join(CONF, "token.sha256"), parse_hashes)
FAILS = {}
FAILS_LOCK = threading.Lock()


def token_ok(header):
    tok = (header or "").strip()
    if tok[:7].lower() == "bearer ":
        tok = tok[7:].strip()
    if not tok or len(tok) > 256:
        return False
    h = hashlib.sha256(tok.encode("utf-8", "replace")).hexdigest()
    ok = False
    for x in TOKENS.get():
        ok |= hmac.compare_digest(h, x)
    return ok


def wrong_token(ip):
    """Counts a wrong token from IP. True once IP sent more than FAIL_LIMIT
    within FAIL_WINDOW seconds: it is answered 429 until that window ends.
    The right token is checked first and passes whatever the count."""
    now = time.monotonic()
    with FAILS_LOCK:
        if len(FAILS) >= FAILS_MAX:
            for k in [k for k, (_, t) in FAILS.items() if now - t > FAIL_WINDOW]:
                del FAILS[k]
            if len(FAILS) >= FAILS_MAX:
                FAILS.clear()
        n, t = FAILS.get(ip, (0, now))
        if now - t > FAIL_WINDOW:
            n, t = 0, now
        n += 1
        FAILS[ip] = (n, t)
    if n == FAIL_LIMIT + 1:
        log(f"{ip}: more than {FAIL_LIMIT} wrong tokens; answered 429 for up to {FAIL_WINDOW // 60} minutes")
    return n > FAIL_LIMIT


# ---------------------------------------------------------- root helper
def run_exec(argv, wait=30):
    """Sends a request to api-exec: (HTTP status, meta.code, message, data)."""
    for a in argv:
        if not isinstance(a, str) or "\0" in a or len(a) > 16384:
            raise ApiError(400, "invalid request")
    payload = b"".join(a.encode() + b"\0" for a in argv)
    if not EXEC_SLOTS.acquire(timeout=wait):
        raise ApiError(503, "server busy, try again")
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(EXEC_TIMEOUT)
        try:
            s.connect(EXEC_SOCK)
            s.sendall(payload)
            s.shutdown(socket.SHUT_WR)
            buf = b""
            while len(buf) < (1 << 20):
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
        finally:
            s.close()
    except OSError as e:
        log(f"api-exec: {e}")
        raise ApiError(503, "account service unavailable")
    finally:
        EXEC_SLOTS.release()
    try:
        res = json.loads(buf.decode("utf-8", "replace"))
        code = int(res["code"])
        http = int(res.get("http", code))
        if not 200 <= http <= 599:
            raise ValueError(http)
        data = res.get("data")
        return http, code, str(res.get("message", "")), data
    except (ValueError, KeyError, TypeError, AttributeError):
        log("api-exec: unreadable answer")
        raise ApiError(500, "internal error")


class Facts:
    """This server's public IP (meta.ip_address) and brand (the docs' title).
    They come from api-exec: this server has no network and cannot read the
    panel's files. Asked again at most once a FACTS_TTL, whoever calls."""

    def __init__(self):
        self.ip, self.brand = "", DEFAULT_BRAND
        self.at = None
        self.lock = threading.Lock()

    def get(self):
        now = time.monotonic()
        if (self.at is None or now - self.at >= FACTS_TTL) and self.lock.acquire(blocking=False):
            try:
                self.at = now
                self.refresh()
            finally:
                self.lock.release()
        return self.ip, self.brand

    def refresh(self):
        try:
            http, _, _, data = run_exec(["facts"], wait=5)
        except ApiError:
            return
        if http != 200 or not isinstance(data, dict):
            return
        try:
            self.ip = str(ipaddress.ip_address(str(data.get("ip", "")).strip()))
        except ValueError:
            pass
        brand = re.sub(r"[\x00-\x1f\x7f]", "", str(data.get("brand", ""))).strip()[:64]
        self.brand = brand or DEFAULT_BRAND


FACTS = Facts()


def log(msg):
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


# ----------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    server_version = "VpnautoAPI"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 30

    def address_string(self):
        return self.client_ip() or "-"

    def log_request(self, code="-", size="-"):
        pass  # api calls are logged in dispatch, without secrets in paths

    def log_message(self, fmt, *args):
        log(f"{self.address_string()} {fmt % args}")

    def client_ip(self):
        v = (self.headers.get(CLIENT_HEADER, "") if getattr(self, "headers", None) else "").strip()
        try:
            a = ipaddress.ip_address(v)
        except ValueError:
            return ""
        if a.version == 6 and a.ipv4_mapped:
            a = a.ipv4_mapped
        return str(a)

    # -- output
    def send_body(self, code, ctype, body, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True

    def send_api(self, http, code, message, data=None):
        ip, _ = FACTS.get()
        meta = {"code": code, "status": "success" if http == 200 and code == 200 else "error",
                "ip_address": ip, "message": message}
        body = go_json({"meta": meta, "data": data if data is not None else {}})
        self.send_body(http, "application/json; charset=utf-8", body, {"Cache-Control": "no-store"})

    def send_v2(self, http, message, data=None):
        """Potato's 2.9 answer: {"meta": {"code", "message", "success"}, "data"};
        a failure has meta only, a 204 no body."""
        if http == 204:
            self.send_response(204)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            return
        out = {"meta": {"code": http, "message": message, "success": 200 <= http < 300}}
        if 200 <= http < 300:
            out["data"] = data if data is not None else {}
        self.send_body(http, "application/json; charset=utf-8", go_json(out), {"Cache-Control": "no-store"})

    def dispatch_v2(self, path, query, ip):
        lang = v2_lang(self.headers)
        parts = [p for p in path[len("/vps/new"):].split("/") if p]
        try:
            action, req = v2_route(self.command, parts, query, self.read_body, lang)
            req["lang"] = lang
            http, _, message, data = run_exec([action, json.dumps(req, separators=(",", ":"))])
        except ApiError as e:
            http, message, data = e.http, e.msg, None
        # The shape of the path, without names or tokens.
        shape = parts[:2] if parts[:1] == ["features"] or parts[1:2] == ["trial"] else parts[:1] + ["{username}"] * (len(parts) > 1)
        log(f"{ip} {self.command} /vps/new/{'/'.join(shape)} -> {http}")
        self.send_v2(http, message, data)

    # -- input
    def read_body(self):
        te = self.headers.get("Transfer-Encoding", "").lower()
        if "chunked" in te:
            data = b""
            while True:
                line = self.rfile.readline(64)
                try:
                    size = int(line.split(b";")[0].strip(), 16)
                except ValueError:
                    raise ApiError(400, "bad chunked body")
                if size < 0:
                    raise ApiError(400, "bad chunked body")
                if size == 0:
                    self.rfile.readline(1024)
                    break
                if len(data) + size > MAX_BODY:
                    raise ApiError(413, "body too large")
                data += self.rfile.read(size)
                self.rfile.readline(8)
        else:
            try:
                n = int(self.headers.get("Content-Length", "0") or "0")
            except ValueError:
                raise ApiError(400, "bad Content-Length")
            if n < 0 or n > MAX_BODY:
                raise ApiError(413, "body too large")
            data = self.rfile.read(n) if n else b""
        if not data.strip():
            return {}
        try:
            body = json.loads(data.decode("utf-8"))
        except (ValueError, UnicodeDecodeError, RecursionError):
            raise ApiError(400, "body must be JSON")
        if not isinstance(body, dict):
            raise ApiError(400, "body must be a JSON object")
        return body

    # -- docs
    def docs(self, path):
        name = path[len("/vps/docs"):].lstrip("/") or ""
        if self.command not in ("GET", "HEAD"):
            return self.send_body(405, "text/plain", b"method not allowed\n", {"Allow": "GET, HEAD"})
        if name == "":
            return self.send_body(301, "text/plain", b"", {"Location": "/vps/docs/index.html"})
        csp = ("default-src 'none'; script-src 'self' https://cdn.jsdelivr.net; "
               "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; img-src 'self' data:; "
               "connect-src 'self'; frame-ancestors 'none'")
        if name == "index.html":
            _, brand = FACTS.get()
            return self.send_body(200, "text/html; charset=utf-8", index_html(brand),
                                  {"Content-Security-Policy": csp, "Cache-Control": "no-cache"})
        if name == "init.js":
            return self.send_body(200, "application/javascript; charset=utf-8", INIT_JS,
                                  {"Cache-Control": "no-cache"})
        if name == "doc.json":
            _, brand = FACTS.get()
            return self.send_body(200, "application/json; charset=utf-8", doc_json(brand),
                                  {"Cache-Control": "no-cache"})
        if name in ASSET_TYPES:
            try:
                with open(os.path.join(ASSETS, name), "rb") as f:
                    data = f.read()
            except OSError:
                return self.send_body(404, "text/plain", b"not found\n")
            return self.send_body(200, ASSET_TYPES[name], data, {"Cache-Control": "public, max-age=86400"})
        return self.send_body(404, "text/plain", b"not found\n")

    # -- API
    def dispatch(self):
        ip = self.client_ip()
        try:
            parts = urlsplit(self.path)
            path, query = unquote(parts.path), v2_query(parts.query)
        except ValueError:
            path, query = "", {}
        if path == "/vps/docs" or path.startswith("/vps/docs/"):
            return self.docs(path)
        if path == "/vps/swagger.json":
            # Where Potato's 2.9 reference keeps its document.
            return self.docs("/vps/docs/doc.json")
        v2 = path == "/vps/new" or path.startswith("/vps/new/")
        if not ip:
            # Not through HAProxy: nothing else may connect to this socket.
            return self.send_v2(403, "Forbidden") if v2 else self.send_api(403, 403, "Forbidden")
        # The token alone decides, from any address (see the top of this file).
        if not token_ok(self.headers.get("Authorization")):
            if wrong_token(ip):
                msg = "Too many wrong keys, try again later"
                return self.send_v2(429, msg) if v2 else self.send_api(429, 429, msg)
            log(f"{ip} {self.command} refused: bad token")
            return self.send_v2(401, "Unauthorized") if v2 else self.send_api(401, 401, UNAUTHORIZED)
        if v2:
            return self.dispatch_v2(path, query, ip)
        if len(path) > 1 and path.endswith("/"):
            path = path[:-1]
        match, allowed = None, []
        for r in ROUTES:
            m = r["rx"].match(path)
            if m:
                allowed.append(r["method"])
                if r["method"] == self.command:
                    match = (r, dict(zip(r["names"], m.groups())))
        if not match:
            if allowed:
                methods = ", ".join(sorted(set(allowed)))
                self.send_api(405, 405, f"Method not allowed, use {methods}")
            else:
                self.send_api(404, 404, "Endpoint not found")
            return
        r, pp = match
        try:
            body = self.read_body() if self.command in ("POST", "PATCH", "PUT") else {}
            argv = r["fn"](pp, body)
            http, code, message, data = run_exec(argv)
            if not isinstance(data, dict):
                data = {}
        except ApiError as e:
            http, code, message, data = e.http, e.code, e.msg, {}
        log(f"{ip} {self.command} {r['path']} -> {http}")
        self.send_api(http, code, message, data)

    def do_GET(self):
        self.dispatch()

    do_HEAD = do_POST = do_PATCH = do_PUT = do_DELETE = do_GET

    def do_OPTIONS(self):
        self.send_body(204, "text/plain", b"", {"Allow": "GET, POST, PATCH, DELETE"})


class Server(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    address_family = socket.AF_UNIX
    request_queue_size = 64

    def server_bind(self):
        # The socket is bound already (systemd) or here (tests); HTTPServer's
        # own server_bind looks up a host name, which a Unix socket has not.
        if LISTEN:
            try:
                os.unlink(LISTEN)
            except FileNotFoundError:
                pass
            self.socket.bind(LISTEN)
            os.chmod(LISTEN, 0o660)
        self.server_name, self.server_port = "vpnauto-api", 0


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--doc":
        sys.stdout.write(doc_json(DEFAULT_BRAND).decode() + "\n")
        return
    if LISTEN:
        srv = Server(LISTEN, Handler)
    else:
        if os.environ.get("LISTEN_PID") != str(os.getpid()) or os.environ.get("LISTEN_FDS") != "1":
            log("vpnauto-api: start it with its systemd socket (vpnauto-api.socket)")
            sys.exit(1)
        srv = Server("", Handler, bind_and_activate=False)
        srv.socket.close()
        srv.socket = socket.socket(fileno=3)
    log(f"vpnauto-api {VERSION}: {len(ROUTES)} endpoints")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
PYEOF
}

usage() {
  sed -n '8,9p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

case "${1:-}" in
  install)      do_install ;;
  uninstall)    do_uninstall "${2:-}" ;;
  refresh)      do_refresh ;;
  status)       do_status ;;
  token-show)   api_installed || { err "The API is not installed."; exit 1; }; token_show ;;
  token-new)    api_installed || { err "The API is not installed."; exit 1; }
                token_new && ok "New token: $(token_show)" ;;
  print-server) print_server ;;
  *)            usage ;;
esac
