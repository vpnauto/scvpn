#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: OHP (HTTP puncher): SSH on 9080 and OpenVPN on 9088 behind
#              any HTTP payload
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Usage: ohp-setup install | refresh | status | uninstall
#   install    write the server and its unit, start it (installer)
#   refresh    rewrite the server and unit; restart only when they changed
#              (menu-update; nothing happens where OHP is not installed)
#   status     show what listens on the OHP ports
#   uninstall  stop and remove it
#
# What Potato runs on these ports (open-http-puncher): a client
# sends any HTTP request (its payload: "GET / HTTP/1.1[crlf]Host: bug..." or
# a CONNECT), gets "HTTP/1.1 200 Connection established" back, and from
# then on the connection is a plain SSH (9080) or OpenVPN TCP (9088)
# stream. The request itself is never parsed beyond its end, so any host,
# path or method works. The server is written below (Python, one process for
# both ports, an unprivileged dynamic user); it joins the client straight to
# OpenSSH 444 or OpenVPN 1194 on 127.0.0.1, without the HTTP proxy hop.
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
command -v err >/dev/null 2>&1 || { err() { echo "[ERROR] $1"; }; ok() { echo "[OK] $1"; }; info() { echo "[INFO] $1"; }; warn() { echo "[WARN] $1"; }; }
[[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }

OHP_DIR="/usr/lib/vpnauto-ohp"
OHP_SERVER="${OHP_DIR}/ohp.py"
OHP_UNIT="/etc/systemd/system/vpnauto-ohp.service"
# LISTEN=TARGET, as Potato pairs them.
OHP_MAP="9080=127.0.0.1:444 9088=127.0.0.1:1194"
# Written by "uninstall", removed by "install": while it exists, menu-update
# does not install OHP again (removed, 9080 and 9088 came back open to the
# internet with the next update).
OHP_REMOVED="/usr/sbin/vpnauto/ohp.removed"

write_server() {
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<'PYEOF'
#!/usr/bin/python3 -I
"""OHP for vpnauto: any HTTP request, then a raw TCP stream.

Arguments: LISTEN_PORT=HOST:PORT ... A client's request (up to the blank line
that ends its head; further requests sent with it are read and dropped too)
is answered with "HTTP/1.1 200 Connection established" once the target
accepted the connection, then bytes are copied both ways until one side
closes. Anything that does not start like an HTTP request is closed.

Each tunnel's loopback port to the target is written to $RUNTIME_DIRECTORY
(a file named after the port, holding the client's address) while it is
open: limit-ip-ssh reads it, as it reads ssh-ws's log, to count a customer's
devices on OHP by their own addresses.
"""
import asyncio
import os
import re
import socket
import sys

RUN = os.environ.get("RUNTIME_DIRECTORY", "").split(":")[0]

HEAD_MAX = 16384          # bytes of request head accepted
HEAD_TIMEOUT = 30         # seconds to send it
CONNECT_TIMEOUT = 10
MAX_CLIENTS = 4096
BUF = 65536
OK = b"HTTP/1.1 200 Connection established\r\n\r\n"
FAIL = b"HTTP/1.1 503 Service Unavailable\r\n\r\n"
REQ = re.compile(rb"[A-Za-z]{3,12} ")

clients = 0


def tune(writer):
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        except OSError:
            pass


def note(up_w, writer):
    """Write PORT -> client address; the file's path, or None."""
    if not RUN:
        return None
    try:
        lport = int(up_w.get_extra_info("sockname")[1])
        peer = writer.get_extra_info("peername")
        host, cport = peer[0], int(peer[1])
        path = os.path.join(RUN, str(lport))
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write("[%s]:%d\n" % (host, cport) if ":" in host else "%s:%d\n" % (host, cport))
        return path
    except (OSError, TypeError, ValueError, IndexError):
        return None


def looks_http(buf):
    """True: a request line starts here; False: it cannot; None: too short."""
    if REQ.match(buf):
        return True
    if len(buf) < 13 and re.fullmatch(rb"[A-Za-z]*", buf):
        return None
    return False


async def read_heads(reader):
    """The request head(s); returns the bytes after them, or None."""
    buf = b""
    while True:
        # Leading blank lines are skipped, as HTTP servers do.
        buf = buf.lstrip(b"\r\n")
        if buf and looks_http(buf) is False:
            return None
        end = buf.find(b"\r\n\r\n")
        if end >= 0:
            buf = buf[end + 4:]
            # A payload with a second request: drop that one too, once it is
            # whole. Anything else after the head belongs to the tunnel.
            if buf and looks_http(buf) is not False:
                continue
            return buf
        if len(buf) > HEAD_MAX:
            return None
        data = await asyncio.wait_for(reader.read(4096), HEAD_TIMEOUT)
        if not data:
            return None
        buf += data


async def pump(reader, writer):
    try:
        while True:
            data = await reader.read(BUF)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (OSError, asyncio.IncompleteReadError):
        pass
    finally:
        try:
            writer.close()
        except OSError:
            pass


async def handle(reader, writer, host, port):
    global clients
    if clients >= MAX_CLIENTS:
        writer.close()
        return
    clients += 1
    up_w = None
    mark = None
    try:
        tune(writer)
        try:
            rest = await read_heads(reader)
        except (asyncio.TimeoutError, OSError):
            rest = None
        if rest is None:
            return
        try:
            up_r, up_w = await asyncio.wait_for(
                asyncio.open_connection(host, port), CONNECT_TIMEOUT)
        except (asyncio.TimeoutError, OSError):
            try:
                writer.write(FAIL)
                await writer.drain()
            except OSError:
                pass
            return
        tune(up_w)
        mark = note(up_w, writer)
        writer.write(OK)
        if rest:
            up_w.write(rest)
        await asyncio.gather(pump(reader, up_w), pump(up_r, writer))
    finally:
        clients -= 1
        if mark:
            try:
                os.unlink(mark)
            except OSError:
                pass
        for w in (writer, up_w):
            if w is not None:
                try:
                    w.close()
                except OSError:
                    pass


async def main(pairs):
    servers = []
    for listen, (host, port) in pairs:
        def cb(r, w, h=host, p=port):
            return handle(r, w, h, p)
        servers.append(await asyncio.start_server(
            cb, host=None, port=listen, reuse_address=True, backlog=1024))
    await asyncio.gather(*(s.serve_forever() for s in servers))


def parse(args):
    pairs = []
    for a in args:
        m = re.fullmatch(r"(\d{1,5})=([0-9.]+|\[[0-9a-fA-F:]+\]):(\d{1,5})", a)
        if not m:
            sys.exit("bad argument: %s (LISTEN=HOST:PORT)" % a)
        pairs.append((int(m.group(1)), (m.group(2).strip("[]"), int(m.group(3)))))
    if not pairs:
        sys.exit("usage: ohp.py LISTEN=HOST:PORT ...")
    return pairs


if __name__ == "__main__":
    asyncio.run(main(parse(sys.argv[1:])))
PYEOF
  mkdir -p "$OHP_DIR"
  if cmp -s "$tmp" "$OHP_SERVER"; then rm -f "$tmp"; return 1; fi
  install -m 0755 "$tmp" "$OHP_SERVER"; rm -f "$tmp"
  return 0
}

write_unit() {
  local tmp; tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=OHP (HTTP puncher): SSH 9080, OpenVPN 9088 (vpnauto)
After=network.target ssh.service openvpn-server@server-tcp-1194.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 -I ${OHP_SERVER} ${OHP_MAP}
Restart=always
RestartSec=3
DynamicUser=yes
RuntimeDirectory=vpnauto-ohp
RuntimeDirectoryMode=0700
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
LimitNOFILE=65536
MemoryMax=128M

[Install]
WantedBy=multi-user.target
EOF
  if cmp -s "$tmp" "$OHP_UNIT"; then rm -f "$tmp"; return 1; fi
  install -m 0644 "$tmp" "$OHP_UNIT"; rm -f "$tmp"
  systemctl daemon-reload
  return 0
}

ohp_listening() { ss -Htln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }

ohp_install() {
  local p busy=0
  # Asked for again: later updates keep it (and retry a failed install).
  rm -f "$OHP_REMOVED"
  command -v python3 >/dev/null 2>&1 || { err "python3 is missing."; return 1; }
  if ! systemctl is-active --quiet vpnauto-ohp 2>/dev/null; then
    for p in 9080 9088; do
      ohp_listening "$p" && { err "Port ${p} is already in use."; busy=1; }
    done
    (( busy )) && return 1
  fi
  write_server; write_unit
  systemctl enable vpnauto-ohp >/dev/null 2>&1
  systemctl restart vpnauto-ohp
  sleep 1
  if systemctl is-active --quiet vpnauto-ohp && ohp_listening 9080 && ohp_listening 9088; then
    ok "OHP running: SSH on 9080, OpenVPN on 9088."
  else
    err "OHP did not start: journalctl -u vpnauto-ohp -n 20"; return 1
  fi
}

ohp_refresh() {
  local changed=0
  [[ -f "$OHP_UNIT" ]] || return 0
  write_server && changed=1
  write_unit && changed=1
  # Each client's tunnel lives in this process: a restart ends them, so only
  # for a new server or unit. try-restart leaves a stopped OHP stopped; one
  # that was running must be running again (exit 1 otherwise, so menu-update
  # warns instead of reporting success).
  (( changed )) || return 0
  systemctl is-active --quiet vpnauto-ohp || return 0
  systemctl try-restart vpnauto-ohp
  sleep 1
  systemctl is-active --quiet vpnauto-ohp && return 0
  err "OHP did not come back after the restart: journalctl -u vpnauto-ohp -n 20"; return 1
}

ohp_status() {
  local p
  systemctl is-active --quiet vpnauto-ohp && ok "vpnauto-ohp active" || warn "vpnauto-ohp not running"
  for p in 9080 9088; do
    if ohp_listening "$p"; then ok "port ${p} listening"; else warn "port ${p}: nothing listens"; fi
  done
}

ohp_uninstall() {
  systemctl disable --now vpnauto-ohp >/dev/null 2>&1
  rm -f "$OHP_UNIT"; rm -rf "$OHP_DIR"
  systemctl daemon-reload
  # Not put back by the next update (see OHP_REMOVED); "install" brings it back.
  [[ -d "${OHP_REMOVED%/*}" ]] && : >"$OHP_REMOVED"
  ok "OHP removed."
}

case "${1:-}" in
  install)   ohp_install ;;
  refresh)   ohp_refresh ;;
  status)    ohp_status ;;
  uninstall) ohp_uninstall ;;
  *) echo "Usage: ohp-setup install | refresh | status | uninstall"; exit 1 ;;
esac
