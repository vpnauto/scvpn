# vpnauto

**Supported OS**: Debian 11, 12 and 13 (13 is the tested one) and Ubuntu
22.04, 24.04 and 26.04 LTS, point releases included. The installer stops on
anything else, Ubuntu 20.04 included (its HAProxy 2.0 cannot serve the Xray,
API and OpenVPN routes); `VPNAUTO_ALLOW_OS=1 ./install.sh` skips that check
(untested). RHEL, CentOS and AlmaLinux are not supported. amd64 is the main
target: UDP Custom and the pure-C WS engine are amd64 only. Release
differences (OpenVPN 2.5 to 2.7, nginx 1.18 and newer, HAProxy 2.2 to 3.x,
Ubuntu's `ssh.socket`) are handled by the installer.

## Features

- **OpenSSH** on 22, 2222, 3303, 222, 2269, 777, 444, 555; a port another service holds is skipped.
- **Dropbear 2019.78**, built from source, on 90, 109, 143 and 69; other versions in FEATURES -> 5.
- **SSH-WebSocket** engine on 8888 (pure-C `ssh-ws` on amd64, GO-TUNNEL PRO elsewhere), reached through every HAProxy port.
- **SSH SSL and SSH direct**: a stream that starts with `SSH-` on any HAProxy port, plain or inside TLS, goes to Dropbear.
- **HAProxy** owns every public TCP port and routes by the first bytes (see [Ports & routing](#ports--routing)).
- **TLS**: Let's Encrypt by webroot (nothing stopped); a self-signed certificate while no domain is set or ACME fails.
- **Xray** VMess, VLESS and Trojan over WebSocket, HTTPUpgrade and gRPC, one Xray process per protocol (see [Xray](#xray)).
- **SlowDNS** on udp/53: SSH and Xray over DNS through HAProxy's `dns_mux`, or OpenVPN (see [SlowDNS](#slowdns-ssh-and-xray-over-dns)).
- **UDP Custom** (HTTP Custom's UDP mode) on every UDP port, with the SSH account (see [UDP Custom](#udp-custom)).
- **OpenVPN** TCP 1194 (also on the HAProxy ports), UDP 25000, OHP 9088, profile downloads under `/vpnauto/openvpn/`.
- **OHP** on 9080 (SSH) and 9088 (OpenVPN) behind any HTTP payload.
- **Squid** proxy on 3128, relaying to this server's own ports only.
- **BadVPN UDPGW** on 127.0.0.1:7100-7600, for UDP (games, VoIP) inside SSH tunnels.
- **Accounts**: Create, Trial, Renew, Delete, Lock/Unlock, Check Config, Recovery, Edit Limit IP; one SSH account works on every SSH transport, OpenVPN and UDP Custom.
- **Limits**: Limit IP for SSH and Xray, a quota for Xray, expiry checked every minute (see [Limits](#limits)).
- **Website API** (`/vps/`) with Potato's routes for SSH, VMess, VLESS and Trojan (see [Website API](#website-api-vps)).
- **Telegram bot**: server report and encrypted backups; restore from a Telegram link or a forwarded file.
- **Self-update** from GitHub: `menu-update`, or a daily Auto Update (FEATURES -> 20).
- **SQLite database** `/usr/sbin/vpnauto/vpnauto.db` (WAL) with an audit log.
- **System tools**: RAM-aware swap, log caps and a daily cleaner, conntrack tuning, auto reboot, speedtest, an optional SYN-flood patch.
- **Also**: ZiVPN (menu 10, see [below](#zivpn-menu-10)).
- **Not offered**: NoobzVPN, Hysteria2, L2TP/IPsec, WireGuard, Shadowsocks, IP ban/Anti-Abuse, a Cloudflare DNS manager, WARP, REALITY, XHTTP, mKCP, raw TCP.

## Installation

### Install (one command)

Log in to the VPS as **root** and run these three commands:

**1.**
```bash
apt update
```

**2.**
```bash
apt install curl jq wget screen build-essential -y
```

**3.**
```bash
curl -fsSL "https://raw.githubusercontent.com/vpnauto/scvpn/main/install.sh" -o install && chmod +x install && ./install
```

━━━━━━━━━━━━━━━━━━━━━━

If the connection is lost during the installation, log in to the VPS again and run ☞

```bash
screen -r vpnauto
```

or

```bash
screen -d -r vpnauto
```

The command downloads the whole project into `/root/scvpn` (the same
folder as the git clone below; `menu-update` and Auto Update, FEATURES ->
20, update from it later) and runs the installer there, inside the screen
session `vpnauto`. When it finishes, press Enter to close that screen. The
git clone method below runs in the screen session `install` instead:
`screen -r install`.

### Fast Install (Git Clone)

```bash
apt update -y
apt install git screen -y
git clone https://github.com/vpnauto/scvpn
cd scvpn
chmod +x install.sh
screen -S install ./install.sh
```

### Manual Install

Upload the `scvpn` folder to your VPS, enter the directory, and run:

```bash
chmod +x install.sh
./install.sh
```

### Kalau Disconnect
```bash
screen -r install
```

### During installation

The installer asks for no password:

- The **root password is left unchanged**: changing it over SSH can lock you
  out.
- **Backups have no password** (see Backup below).

It asks for the domain (see below), then for SlowDNS's nameserver (NS),
a subdomain such as `dns.example.com` whose NS record points to the domain
(Enter leaves it for FEATURES -> 19; `VPNAUTO_NS=dns.example.com` sets it
without asking). Given, SlowDNS for SSH, VMess, VLESS and Trojan runs when
the install ends. On a server where it ran before, it asks
whether to update the menu scripts (1 Skip, 2 Update Menu, the default) and
whether to rewrite the nginx and HAProxy configs (1 Skip, the default, or 2
Overwrite).

Two minutes after the SSH restart a rescue guard checks that sshd listens
on 22, restarting it (with the first known-good `sshd_config` if needed)
when not. An optional part that fails (BadVPN UDPGW, UDP Custom, Xray, OHP)
is reported and the install goes on; `udpgw-setup`, `udp-custom-setup`,
`xray-setup` or `ohp-setup` with `install` retries it later.
SlowDNS starts once it has a nameserver (at install, or FEATURES -> 19 -> 2). Logs:
`/var/log/vpnauto-apt.log`, `vpnauto-certbot.log`, `badvpn-build.log`.

### Domain (optional)

The installer asks for the domain used for TLS and the account links. It is
not required: press Enter to skip it, and the server goes by its IPv4
address (accounts, links and OpenVPN profiles show the IP) with a
self-signed certificate. `VPNAUTO_DOMAIN=vpn.example.com ./install.sh` sets it
without asking; on a second run Enter keeps the current one. Set it later in
FEATURES -> 17 (see [Change domain](#change-domain)). Without a domain:

- a backup gets no download link, but still goes to Telegram;
- the TLS links pin the self-signed certificate (`pcs=`, see [TLS checks in the links](#tls-checks-in-the-links));
- use `http://` for the website API and the OpenVPN downloads
  (`http://<IP>/vps/`, `http://<IP>/vpnauto/openvpn/`);
- SlowDNS still needs a DNS zone you control.

After a domain is set, give customers new links and new `.ovpn` files.

### Command Usage

After installation, open the management panel anytime with `menu`. Root's
interactive SSH logins open it by themselves (`/root/.profile`).

## Ports & routing

### Port map

| Service | Ports |
|---------|-------|
| OpenSSH | 22, 2222, 3303, 222, 2269, 777, 444, 555 (sshd takes 8 Port lines at most) |
| Dropbear | 90, 109, 143, 69 (HAProxy, the WS engine and SlowDNS forward SSH to 109) |
| HAProxy, every service | 80, 443, 447, 8080, 8443, 8880, 2202 |
| HAProxy, for SSH | 2082, 2083 |
| HAProxy, for Xray | 2052, 2053 (while Xray is installed) |
| SSH-WebSocket direct | 8888 |
| OpenVPN | TCP 1194 and the every-service HAProxy ports; UDP 25000 |
| OHP | 9080 (to OpenSSH 444), 9088 (to OpenVPN TCP) |
| Squid | 3128 |
| SlowDNS | udp 53 (udp 5300 is redirected to it) |
| UDP Custom | udp 36712; every other UDP port is redirected to it, except the [exclude list](#udp-custom) |
| BadVPN UDPGW | 127.0.0.1:7100-7600 (reached inside the SSH tunnel) |
| Local only | nginx 81 (HAProxy only); HAProxy 10022 (`dns_mux`), 10080 (Xray WebSocket), 10082 (HTTP/2); Xray WS 10001-10003, HTTPUpgrade 10011-10013, gRPC 10031-10033 |
| Closed | 8081 (the WS engine's REST API, see [Firewall](#firewall-net-guard)) |

Every HAProxy port takes TLS and plain alike: 443 also works without TLS and
80 with it. Account details show the usual sets: SSH TLS 443, 8443, None TLS
80, 8080, Any 2082, 2083, 8880; Xray TLS 443, 8443, none TLS 80, 8080 (VMess
and VLESS), any 2052, 2053, 8880.

### How HAProxy routes

HAProxy routes each connection by its first bytes, as soon as the client
has sent anything. A stream that starts with a TLS record is decrypted
first, then routed like a plain one. On the every-service ports, in order:

| First bytes | Goes to |
|-------------|---------|
| an OpenVPN TCP client's first packet | OpenVPN TCP 1194 |
| `SSH-` | Dropbear 109 (SSH direct, SSH SSL) |
| `GET /.well-known/acme-challenge/` (plain only), `GET /vpnauto/` | nginx (ACME, landing page, downloads) |
| `/vps/` | [website API](#website-api-vps) |
| the HTTP/2 preface | Xray gRPC, `/vps/` or `/vpnauto/`; anything else 404 |
| `GET /upvmess`, `/upvless`, `/uptrojan` | Xray HTTPUpgrade |
| a VMess, VLESS or Trojan path ([WebSocket paths](#websocket-paths)) | Xray WebSocket |
| everything else: `/`, `/ssh...`, `CONNECT`, odd payloads | WS engine on 8888 |

The HTTP/2, HTTPUpgrade and VMess/VLESS/Trojan rows exist only while Xray is
installed. 2082/2083 take the website API and `SSH-` (to Dropbear) and send
everything else to the WS engine; 2052/2053 take the website API, gRPC and
HTTPUpgrade and send everything else to Xray WebSocket. SlowDNS's `dns_mux`
routes like port 80 (see [SlowDNS](#slowdns-ssh-and-xray-over-dns)).
`haproxy-cfg` writes `/etc/haproxy/haproxy.cfg` (edit the script, not the
file), checks it with `haproxy -c`, reloads HAProxy (connected customers
stay) and puts the previous file back when the reload fails.

### TLS certificates

One certificate serves every TLS port, whatever the SNI:
`/usr/sbin/vpnauto/cert/cert.crt` and `cert.key`, joined in `cert.pem` for
HAProxy. It is self-signed while no domain is set or Let's Encrypt failed.
Let's Encrypt validates HTTP-01 on port 80, where HAProxy sends
`/.well-known/acme-challenge/` to nginx (webroot `/var/www/html/vpnauto`), so
issuing and renewing stop nothing:

```bash
certbot certonly --webroot -w /var/www/html/vpnauto --preferred-challenges http \
  -d <domain> --agree-tos --email admin@<domain> --non-interactive
cert-deploy
```

`cert-deploy` checks the pair, writes `cert.pem` and reloads HAProxy
(nobody is disconnected); certbot runs it after every renewal. Only when
webroot fails is `--standalone` used: HAProxy stops for a few seconds
(FEATURES -> 17 asks first; a timer starts it again after 3 minutes if the
session dies). A certificate with more than 30 days left is kept. DNS-01
(e.g. `certbot certonly --dns-cloudflare ...`, then `cert-deploy`) works too.

### Change domain

FEATURES -> 17 Change Domain VPS shows the Previous Domain and asks for the
New Domain (Enter alone goes back). It checks where the name points and asks
whether to continue when that is not this server, points nginx and the
OpenVPN profiles at it and requests a Let's Encrypt certificate. If no
certificate is issued, the previous domain or IP is put back. Entering the
domain already in use requests its certificate again.

## Accounts & menus

The menus follow Potato's layout and colours. Every screen opens with the
brand: the first line of `/usr/sbin/vpnauto/brand`, "vpnauto" when the
file is missing or empty. `x` leaves any menu; Back returns to the menu
that opened the screen.

```
/usr/sbin/menu, /usr/sbin/<command>        menus and commands
/usr/sbin/vpnauto/vpnauto.db             accounts (SQLite)
/usr/sbin/vpnauto/domain                  the domain (or the IPv4 address)
/usr/sbin/vpnauto/cert/                   cert.crt, cert.key, cert.pem (HAProxy)
/usr/sbin/vpnauto/slowdns/, udp/          SlowDNS, UDP Custom
/etc/default/xray/<proto>/                 Xray per protocol
/var/www/html/vpnauto/                       landing page, OpenVPN profiles, backup links
```

### Main menu

| Key | Menu |
|-----|------|
| 1 | SSH |
| 2 / 3 / 4 | VMESS / VLESS / TROJAN |
| 5 | SETUP BOT (see [Telegram bot](#telegram-bot-setup-bot)) |
| 6 | FEATURES |
| 7 | SET REDUCE/TIME: how long a Limit IP lock lasts (`15m` or `1h`, 1 minute to 24 hours; 15 minutes by default) |
| 8 | SET BRAND NAME |
| 9 | CHECK SERVICES |
| 10 | ZIVPN |
| 11 | SET BANWHITE: addresses that never count towards Limit IP (see [Limit IP](#limit-ip)) |

The header shows XRAY, SSH-WS (the WS engine and Dropbear) and LOADBLC
(HAProxy on 443) as ON or OFF.

**SSH (1)**: 1 Create, 2 Trial, 3 Delete, 4 Renew/Extend, 5 Modify Password,
6 Check Users Login, 7 List Users, 8 Lock, 9 Unlock, 10 Check Config,
11 Recovery, 12 Edit Limit IP, 13 Edit Limit IP All. A password is 3-64
characters (letters, digits, `.` `_` `-`); two accounts may share one.

**VMESS / VLESS / TROJAN (2-4)**: 1 Create, 2 Create [Custom UUID] (Trojan:
the password), 3 Trial, 4 Delete, 5 Renew/Extend, 6 Modify UUID, 7 Check
Users Login, 8 List Users, 9 Lock, 10 Unlock, 11 Check Config, 12 Recovery,
13 Edit Limit IP, 14 Edit Limit IP All, 15 Edit Limit Bandwidth, 16 Edit
Limit All Bandwidth.

Create asks Username, Password (Xray: Quota Limit (GB)), Limit (IP), then
Expired (days, 1-3650); Trial asks a time such as `60m`, `2h` or `1d`.
Expired and deleted accounts are under Recovery, which puts one back for N
more days (counted from its old expiry when time was left), or, typing
`deleteallusers`, removes them all for good. A username of digits only is
refused (Linux does not allow it).

**SET BRAND NAME (8)**: trial accounts (menu or API) are named `trial` and
5 letters/digits, with an 8-character password. With User puts the brand
(at most 10 letters/digits) in place of `trial`; With Brand Name makes the
password the brand (at most 12) and 4 digits. A Trojan trial always gets a
random password: Trojan logs in by the password alone, so brand + 4 digits
could be guessed.

**CHECK SERVICES (9, also FEATURES 6)**: ON or OFF for SSH, DROPBEAR,
OPENVPN, SQUID, NGINX, BADVPN, VMESS, VLESS, TROJAN, SlowDNS, DNS OpenVPN
(SlowDNS in OpenVPN mode), WEB, HTTP and HTTPS.

### FEATURES (6)

| Key | Item |
|-----|------|
| 1 | Check Bandwidth (vnStat: per day, per month, every 5 minutes) |
| 2 | Set Date Auto Reboot: `day hour` (`1 3` every day at 03:00, `2 0` every 2nd day at 00:00); Set to Default is every day at 03:00 |
| 3 | Reboot VPS |
| 4 | Speed VPS (speedtest) |
| 5 | Change Dropbear Version |
| 6 | Check All Service (CHECK SERVICES) |
| 7 | Setup BOT (as main menu 5) |
| 8 / 9 | Backup / Restore Configuration VPS (see [Backup and restore](#backup-and-restore)) |
| 10 | Extra Domains (old servers): other domains this server answers to, each with its own certificate (see [Extra domains](#extra-domains)); Potato shows "Coming Soon" here |
| 11 | WARP Cloudflare: prints Potato's "not available" notice |
| 12 / 13 | Outbounds Routing / Rules Routing (see [Xray](#xray)) |
| 14 | Check Config Routing (see [Routing client](#routing-client-features-14)) |
| 15 | Start/Stop Service |
| 16 | Security SYN ETC (see [Security patch](#security-patch-features-16)) |
| 17 | Change Domain VPS (see [Change domain](#change-domain)) |
| 18 | Change Banner & Response: 1 edits the SSH banner `/etc/issue.net` (max 2000 bytes; Dropbear restarts to apply it); 2 shows the response, always `Switching Protocols` |
| 19 | SlowDNS (see [SlowDNS](#slowdns-ssh-and-xray-over-dns)) |
| 20 | Set Auto Update (see [Updating](#updating)) |
| 21 | Information System (OS, kernel, CPU, memory, disks, addresses, time zone) |
| 22 | Auth API: the website API's status, Base URL, docs link and token; 1 Change Token |
| 23 | Back to Menu |

- **Change Dropbear Version (5)**: 1-5 build Dropbear 2016.74, 2017.75,
  2018.76, 2019.78 or 2020.81 from source (checksums pinned, host keys kept,
  the previous binary put back if the new one does not start); 6 installs
  the distribution's `dropbear-bin`; 7 restarts it. Each restarts Dropbear
  (asked first), so every Dropbear, WS, TLS and SlowDNS customer reconnects.
  The built versions allow 64 logins in progress per address (customers
  behind HAProxy all come from 127.0.0.1); the packaged one allows 5.
- **Start/Stop Service (15)**: 1 OPENVPN, 2 DROPBEAR, 3 SQUID, 4 VMESS,
  5 VLESS, 6 TROJAN, 7 UDP-Custom, 8 WEB (nginx), 9 API, each ON or OFF;
  choosing one stops and disables it, or enables and starts it (asked
  first); 10 ZIVPN the same, where installed. 15 Restart All Service restarts every panel service that is on or
  enabled, OpenSSH, ssh-ws, HAProxy and Dropbear last, skipping one whose
  config test fails; every customer is disconnected.

### Commands without a menu entry

| Task | Command |
|------|---------|
| Website API key | `api-setup token-show`, `token-new`, `status` (also FEATURES 22) |
| Update now | `menu-update --check`, `--update`, `--info` |
| Brand text | edit `/usr/sbin/vpnauto/brand` |
| Squid login | `squid-rules login`, `squid-rules open` (see [Squid](#squid-3128)) |
| Xray install or repair | `xray-setup install`, `xray-setup status`, `xray-sync` |
| SlowDNS server | `slowdns-setup status`, `slowdns-setup rollback`, `journalctl -u slowdns` |
| UDP Custom | `udp-custom-setup install`, `refresh`, `status`, `reauth`, `uninstall` |
| SSH Limit IP view | `limit-ip-ssh --dry-run` |
| UDPGW, OHP, OpenVPN profiles | `udpgw-setup status`, `ohp-setup status`, `ovpn-profiles` |
| Telegram timers | `bot-notify show`, `bot-notify set ...`, `bot-notify send` |
| Security patch | `menu-hardening --on`, `--off`, `--status` |
| Firewall, conntrack | `net-guard status`, `net-guard check`, `sys-tune status` |
| Cache & log cleaner | `clean` (its own menu) |
| Remove the panel | `uninstall` (see [Uninstall](#uninstall)) |

## Limits

### Limit IP

**SSH**: `limit-ip-ssh` (every 2 minutes) traces each Dropbear and OpenSSH
session through HAProxy, the WS engine and OHP 9080 to the customer's
address. Over the limit, the extra addresses' oldest sessions are ended (a
phone that changed network keeps its new one); over it again within 10
minutes, the account is locked for the SET REDUCE/TIME time and `xp-ssh`
unlocks it after. OpenVPN and UDP Custom logins are not counted; a SlowDNS
session (address unknown) counts only when the account has no other. It
also records every session's login (`/run/vpnauto/`), so Delete, Lock and
expiry end a tunnel that outlived the logs, and Check Users Login lists
every SSH session, not only the WebSocket ones.

**Xray**: `limit-ip-xray` (every minute) counts each account's addresses
in the last 2 minutes of `/var/log/xray/access.log` (from HAProxy's
`X-Forwarded-For`, Cloudflare's `CF-Connecting-IP`, or the PROXY protocol
for HTTPUpgrade); over the limit, it is locked for the SET REDUCE/TIME time,
then unlocked by `xp-xray`. 127.0.0.1, SlowDNS included, is not counted.

For both, Cloudflare's addresses count as one (a CDN customer arrives from
many). Limits live in the database; `/usr/sbin/vpnauto/limit_ip/` is a
copy rewritten every minute, so change them in the menu or the API.

**Banwhite (SET BANWHITE, main menu 11)**: addresses that never count
towards Limit IP, for a place where everyone leaves by one address - an
office or a warnet. Without it, a customer with Limit 1 who logs in from
there looks like a shared account and is locked out of their own
connection. One entry per line in `/usr/sbin/vpnauto/whitelist-ip`, an
address or a CIDR range (`198.51.100.0/29`), IPv4 or IPv6, `#` for a note.
The screen adds, removes, clears and lists them, and refuses an entry that
is not a valid address or range. The address is still shown in Check Users
Login; it is only left out of the count.

### Quota (Xray)

Xray counts each account's traffic; `quota-xray` (every minute) adds it to
the account and locks one that used up its quota (`kuota`, in GB; 0 =
unlimited). Raising the quota (menu 15/16 or the API), renewing (the count
starts from 0) or resetting the usage (only the API's `changelimbw` with
`reset_bw: "yes"`) unlocks it. Traffic is not counted while Xray is down,
and a restart loses the last minute's count. SSH has no quota.

### Expiry and account states

`autoexpire.timer` runs `expire-all` every minute: SSH expiry (`xp-ssh`),
Xray expiry and lock ends (`xp-xray`), Xray Limit IP and quota. An account
is active, locked (by you, by Limit IP or by its quota: LOCKED in the
lists), expired or deleted; a renewal lifts a Limit IP lock, not a lock
you set. Recovery adds its days to the time an account still had.

### OpenVPN disconnects

OpenVPN asks PAM only at login, so the OpenVPN clients of an SSH account
that is locked (by you or by Limit IP), deleted or expired are ended at
once, OHP 9088 included, through each server's management socket
(`/run/openvpn-server/*.sock`, root only).

## SSH transports

### WS engine

The WS engine (`ssh-ws.service`, port 8888, log `/var/log/ssh-ws.log`)
answers a WebSocket upgrade and any odd payload (any method, path and HTTP
version, e.g. `GET /cdn-cgi/trace HTTP/69`) with 101 and connects it to
Dropbear 109. On amd64 it is the pure-C `ssh-ws` from `vpnauto/sshws`
(fixed commit, sha256 pinned); if it does not start the Go engine is put
back, and `VPNAUTO_WILD=0 ./install.sh` keeps the Go engine. Other
architectures run GO-TUNNEL PRO v1.3.1 (`risqinf/websocket-proxy`, pinned).
No menu screen: the main menu shows SSH-WS, Restart All restarts it. It
runs as root and is third-party software: install it only if you trust it.

Dropbear runs with `-g -k` (no root password, no remote forwarding) and
reads its banner only when it starts.

### OHP

`ohp-setup` (service `vpnauto-ohp`): a client sends any HTTP request (the
app's payload, or the CONNECT of OpenVPN's `http-proxy`), gets `HTTP/1.1 200
Connection established`, and the connection becomes SSH (9080, to OpenSSH
444) or OpenVPN TCP (9088). One small Python process serves both ports as
an unprivileged dynamic user.

### Squid (3128)

`squid-rules` writes `/etc/squid/conf.d/vpnauto.conf`: Squid relays only to
this server's own addresses and the ports customers use (`CONNECT ip:22`,
`:109`, `:143` payloads work); internal ports (81, 7300, 8081) and the rest
of the internet are refused. For login mode put the users in
`/etc/squid/passwd` (`htpasswd`, then `chown root:proxy`, `chmod 640`) and
run `squid-rules login`; `squid-rules open` removes it. Changes pass
`squid -k parse`, then `squid -k reconfigure`, so clients stay connected.

### BadVPN UDPGW

UDP (games, VoIP, DNS) inside an SSH tunnel, on `127.0.0.1:7100` to `7600`
(7300 is the usual one). BadVPN 1.999.130 is built from source (log
`/var/log/badvpn-build.log`); `udpgw-setup install` runs one `badvpn@PORT`
per port as an unprivileged dynamic user that logs warnings and errors only.
A port something else serves is left to it (the pure-C WS engine serves
7300 itself); `udpgw-setup status` shows who serves each port.

### OpenVPN

- **Servers**: TCP 1194 (10.9.0.0/24) and UDP 25000 (10.9.1.0/24), the same
  keys, GCM ciphers. TCP also comes in on 80, 443, 447, 8080, 8443, 8880
  and 2202 (plain or inside TLS), through OHP 9088 and through SlowDNS in
  OpenVPN mode.
- **Login**: the SSH account, through the PAM service `/etc/pam.d/openvpn`,
  which admits customer accounts only (uid 1000-59999, nologin shell).
- **Profiles** at `https://<domain>/vpnauto/openvpn/`: `tcp.ovpn`, `udp.ovpn`,
  `tcp-80.ovpn`, `ssl-443.ovpn`, `ohp.ovpn` (`http-proxy <domain> 9088`;
  `remote "your_bug" 1194` is the host the app names, any works) and
  `config.zip` with all of them; `ovpn-profiles` rewrites them.
- **Customers' internet** (`ovpn-net`): NAT to the server's address; the
  nftables table `inet vpnauto_ovpn` keeps customers off this server itself,
  private, link-local and CGNAT networks and each other.
- **Port 25 (SMTP) is open**, as on Potato: customers can send mail, and
  spam from them can get the server's IP blocklisted or the VPS suspended by
  its provider.
- A locked, deleted or expired account is disconnected at once (see
  [OpenVPN disconnects](#openvpn-disconnects)).

## Xray

Xray-core v26.11.9 (sha256 pinned in `scripts/lib/xray.sh`), installed by
the installer or later by `xray-setup install`, which also repairs it. It
runs as the unprivileged `xray` user on 127.0.0.1 only. Accounts are
separate per protocol, with their own expiry, Limit IP and quota; VMess and
VLESS log in with a UUID, Trojan with a password.

**One Xray per protocol**: `xray@vmess`, `xray@vless` and `xray@trojan`,
each with its own folder, so a restart, crash or bad rule in one leaves the
other two alone:

```
/etc/default/xray/<protocol>/<protocol>.json   log, API, stats, inbounds, accounts
/etc/default/xray/<protocol>/outbounds.json    where traffic leaves
/etc/default/xray/<protocol>/rules.json        routing rules
```

`<protocol>.json` is the panel's, rebuilt from the database by `xray-sync`.
`outbounds.json` and `rules.json` are yours: FEATURES 12/13 open one in
nano, check it with Xray and offer to restart that protocol (after a hand
edit run `xray-sync`). The panel keeps its own `block` outbound and
`vpnauto-private` rule there; a file Xray refuses is set aside as
`*.rejected` and the defaults are used.

**No restarts for account changes**: each change reaches the running Xray
through its API (`/run/xray-<protocol>/api.sock`), so account changes
disconnect nobody; a removed account cannot open new connections. Xray
restarts only when the rest of its config changes, and gets the previous
config back if a new one does not start. `xp-xray` syncs every minute.

### WebSocket paths

On the every-service ports, by the path of the request line:

| Path | Goes to |
|------|---------|
| `/vm...` (`/vmess`, `/vmess-cdn`) | VMess |
| `/vl...` | VLESS |
| `/tr...` (`/trojan`, `/trojan-ws`) | Trojan |
| `/` (any query, e.g. `/?ed=2048`), `/ssh...`, `/<any>/ssh...`, `/<any>/tra...` | SSH (WS engine) |
| `/<any>/vl...`, `/<any>/tro...` (`/yourbug/vless`) | VLESS, Trojan |
| any other path (`/whatever`, `/yourbug`, `/ovpn`) | VMess |
| no path (`CONNECT`, raw `SSH-2.0`, odd payloads) | SSH |

The order is Potato's (`/vmess - /whatever`). On 2052/2053 every path is
Xray; on 2082/2083 every path is SSH. Host and SNI are free (bug host), and
HAProxy rewrites the path to the inbound's own, so `/vmess`, `/x/vmess` and
`/vmess?ed=2048` all work. A dummy request sent first
(`GET / HTTP/1.1[crlf]Host: bug.com[crlf][crlf]`) is answered `200`, then
the real request is served on the same connection. Every request line
counts: a `/vm...`, `/vl...` or `/tr...` path on any of them goes to Xray;
otherwise an SSH path on any line wins, the dummy's `/` included, so after
a dummy `GET /` only those three reach Xray and any other path is SSH. A
Host header, `CONNECT` target or query never sends SSH to Xray.

### Transports

Every account works on all three; the account details and the API give one
link per transport (no raw TCP).

| Transport | Path / service | Notes |
|-----------|----------------|-------|
| WebSocket | see the table above | |
| HTTPUpgrade | `/upvmess`, `/upvless`, `/uptrojan` | exact path, query allowed; no `?ed=` (Xray's HTTPUpgrade early data loses data) |
| gRPC | service name `vmess`, `vless`, `trojan` | TLS ports with ALPN h2, or the plain ports as h2c |

### TLS checks in the links

The TLS links use SNI = the domain. A customer who puts a bug host as SNI
fails the certificate check unless the app is told otherwise, so every TLS
link also carries `allowInsecure=1` (apps on an Xray core older than
v26.2.6) and either `vcn=<domain>` (a Let's Encrypt certificate: newer apps
check it against the domain whatever the SNI, and it survives renewals) or
`pcs=<sha256>` (a self-signed certificate: newer apps pin it). After a new
certificate replaces a self-signed one, hand out the links again.

Trojan has TLS links only. Recent Xray cores in apps (v26.11.9 tested)
refuse VLESS without TLS to a public address, so the VLESS none-TLS links
work only in older apps. VMess works without TLS in every app.

### Routing client (FEATURES 14)

Each protocol's Xray has one extra client, `routing-panel@<protocol>`, that
another server enters in its own Outbounds Routing to send its traffic out
through this one. Check Config Routing shows its PROTOCOL, HOST, UUID
(Trojan: the password) and PATH. The UUID is kept in
`/usr/sbin/vpnauto/xray/.routing<protocol>` and carried by backups. It
never expires and has no quota or Limit IP: give it only to servers you run.

## SlowDNS (SSH and Xray over DNS)

SlowDNS carries the tunnel inside DNS queries on udp/53, for networks that
only let DNS through. The server, `/usr/sbin/dnstt-server`, is ePro Dev
Team's for HTTP Custom on amd64 ([bin/epro](bin/epro/README.md)) and
upstream dnstt v1.20260501.0 on arm64 ([bin/dnstt](bin/dnstt/README.md)).
It forwards the tunnel to HAProxy's `dns_mux` (`127.0.0.1:10022`), which
routes as port 80 does, as on Potato: SSH (`SSH-` first, or nothing sent
for 2 s) to Dropbear, Xray requests to Xray by path, TLS or not, anything
else to the WS engine. In OpenVPN mode it forwards to OpenVPN TCP 1194.

### Setup

`menu` -> `6` (FEATURES) -> `19` (SlowDNS) shows the Nameserver and:

| Key | Option |
|-----|--------|
| 1 | Change SSH to OpenVPN / Change OpenVPN to SSH (a running SlowDNS restarts, so its customers reconnect) |
| 2 | Start SlowDNS / Stop SlowDNS (Stop also keeps it off after a reboot) |
| 3 | Change Nameserver (a running SlowDNS restarts with it and gets the old one back if it does not stay up; the keys stay) |
| 4 | Back to Menu |

1. The nameserver given at install starts SlowDNS by itself. Otherwise the
   first `2` (Start SlowDNS) asks for the nameserver (NS) zone, a
   subdomain you control such as `sd.example.com`, puts in whatever is
   missing (the server binary, the key pair), writes `slowdns.service`,
   frees udp/53 (a running systemd-resolved is disabled and
   `/etc/resolv.conf` gets 8.8.8.8 and 1.1.1.1) and starts it. A later
   start repairs the same way and keeps the zone.
2. At your DNS provider (the screen prints these records after a start):

   | Type | Name | Value |
   |------|------|-------|
   | A | `ns-slow.example.com` | your VPS IP |
   | NS | `sd.example.com` | `ns-slow.example.com` |

   With Cloudflare DNS the A record must be **DNS only** (grey cloud). NS
   changes may take a few hours to propagate.

### Client config

The SSH, VMess, VLESS and Trojan account details (Create, Trial, Check
Config, the Telegram message, the API) show the `NameServer` and the `PUB
Key` while SlowDNS is set up. In HTTP Custom (SlowDNS mode): the VPS IP, the
NameServer, the PUB Key, then the SSH username and password, or for Xray
the account's link (a none-TLS link is the lightest over DNS). On amd64
(ePro's server) only HTTP Custom connects, as on Potato; on arm64 (upstream
dnstt) the dnstt client works too:

```bash
dnstt-client -udp <SERVER_IP>:53 -pubkey <PUBLIC_KEY> sd.example.com 127.0.0.1:2222
ssh <username>@127.0.0.1 -p 2222
```

In OpenVPN mode (option `1`) the tunnel ends at OpenVPN TCP 1194: customers
run OpenVPN through it, SSH and Xray over SlowDNS stop (Xray accounts no
longer show the NameServer and PUB Key), and CHECK SERVICES shows `DNS
OpenVPN` ON.

### Notes

- It listens on udp/53; [net-guard](#firewall-net-guard) redirects udp/5300
  to it, and opens both in this server's own firewall when it would block
  them (ufw, firewalld, iptables, nftables). A firewall outside the server
  (a cloud's security group) has to be opened by hand.
- Keys (`/usr/sbin/vpnauto/slowdns/server.key`, `server.pub`) are made once
  at the first start and kept; backups carry them with the nameserver. The
  menu cannot make new ones.
- `slowdns-setup status` shows which server runs; `slowdns-setup rollback`
  puts the previous binary and unit back. An update restarts SlowDNS only
  when its setup changed, and rolls back if it does not stay up; that
  upgrade is then not tried again until a newer release
  (`slowdns-setup upgrade --retry` tries it anyway).
- It runs as a throwaway systemd `DynamicUser` that cannot read the panel's
  files; the private key reaches it as a credential.

## UDP Custom

The "UDP Custom" of the HTTP Custom app, served by `udp-custom` (by ePro
Dev. Team), the same server Potato runs. amd64 only.

- **Login**: the customer's SSH account, written `host:1-65535@user:pass` in
  HTTP Custom (the account details show that line). udp-custom checks the
  server's own accounts when a client connects, so a locked, expired or
  deleted SSH account cannot connect any more. udp-custom cannot end one
  user's session, so a client already connected keeps it until the app
  reconnects, or until the next **daily re-login** (`udp-custom-reauth.timer`,
  03:30 server time): when an account was locked, deleted or expired (Limit
  IP locks included) since udp-custom last started, it is restarted. Every
  UDP customer drops for about two seconds and HTTP Custom reconnects; the
  ended account does not get back in. On days without such an account
  nothing restarts. `udp-custom-setup status` shows how many are waiting.
- **Ports**: it listens on udp/36712 and its own iptables NAT rules send
  every other UDP port of eth0 there; [net-guard](#firewall-net-guard) does
  the same on every interface, minus anything bound on a public address
  when its rules load. Both leave out the exclude list: Potato's (7100,
  7200, 7300, 7400, 7500, 7600, 25000, 8488, 5355, 53, 5300, 443, 80, 69,
  444, 22, 2222, 143, 1194, 55, 808, 10000) plus 67, 68, 123, 546, 547
  (DHCP, NTP) and the SlowDNS and OpenVPN UDP ports, kept in `udp.conf`.
- **Files**: `/usr/sbin/vpnauto/udp/` (`udp-server`, `config.json`,
  `udp.conf`); unit `udp-custom.service`.
- **Binary**: closed source, from `http-custom/udp-custom` at commit
  `fcf8392`, sha256 pinned in `lib/common.sh`. It runs as root (it reads
  `/etc/shadow`), sandboxed by systemd, with only the NET_ADMIN,
  NET_BIND_SERVICE and NET_RAW capabilities: install it only if you trust it.
- **Commands**: no UDP menu. `udp-custom-setup install`, `reauth` (the
  timer's job; run it to end the waiting accounts now), `refresh` (rewrites
  the exclude list and the unit, restarts only when one changed), `status`,
  `uninstall`. FEATURES -> 15 row 7 (`UDP-Custom`) turns it off and on.

## ZiVPN (menu 10)

Added on 2026-12-08, as on Potato (one of its API 2.9 protocols; NoobzVPN,
Hysteria2, L2TP/IPsec and WireGuard came with it and were taken out again
on 2026-12-09: `old-proto-cleanup`, run by the update, removes them from a
server that has them, accounts included; it also removes SlowDNS's second
nameserver "NameServer vpnauto", unit `slowdns2`, added and taken out on
2026-12-10). Its account menu
(`menu-proto zivpn`: create, trial, renew, delete, lock, password, Limit
IP, quota, recovery; option 18 installs the server, shows its status,
switches Include ZIVPN to SSH, uninstalls it) and its setup command
`zivpn-setup`. Accounts live in the panel database like Xray's; `xp-proto`
(every minute, from expire-all) expires accounts, lifts timed locks and
syncs ZiVPN.

| Protocol | Setup | Port | Login | Notes |
|---|---|---|---|---|
| ZiVPN | `zivpn-setup` | UDP 5667, range 6000-19999 | password (unique) | pinned binary (sha256), runs as `zivpn`; the range is redirected before UDP Custom sees it; no traffic counts (quota not enforced) |

ZiVPN lists the passwords in its config (`AUTH=passwords` in zivpn.conf, as
ZiVPN's own installer does): a change of its accounts restarts ZiVPN (only
its users reconnect), and it gives no online list (no Limit IP). **Include
ZIVPN to SSH** (menu 10 -> 18 Server -> 2, or `zivpn-setup include-ssh
on|off`, OFF by default; Potato's `/etc/.allowzivpn`): the username of each
active SSH account is a ZiVPN password too, as on Potato (the website sells
ZiVPN as an SSH account), synced within a minute (ZiVPN restarts when that
list changes); SSH quota and Limit IP do not apply in ZiVPN. Its tunnels
cannot reach this server's own services or private networks. Its UDP ports
are left out of UDP Custom. Backups carry its settings.

## Website API (`/vps/`)

An HTTP API for selling accounts from your own website, with the same
paths, fields and answers as the Potato Tunneling API 2.0 (`/vps/sshvpn`,
`/vps/vmessall`, `/vps/checkconfigvless/{username}`,
`/vps/renewtrojan/{username}/{expired}`, ...) for SSH, VMess, VLESS and
Trojan, and Potato's newer **API 2.9** under `/vps/new/` (below); other
routes answer 404. It is always installed. FEATURES 22
(Auth API) shows its address, docs link and key and makes a new key (shell:
`api-setup token-show`, `token-new`, `status`). Swagger UI with every
endpoint: `https://<domain>/vps/docs/index.html`.

- **Base URL**: `https://<domain>/vps/` or `http://<domain>/vps/`, on every
  HAProxy port (80, 443, 447, 8080, 8443, 8880, 2202, 2082, 2083, and 2052,
  2053 while Xray is installed). With a self-signed certificate use
  `http://`, or the website has to skip certificate checks.
- **Token**: header `Authorization: <token>` (`Bearer <token>` works too),
  from any address. A wrong or missing token gets 401; an address that sends
  more than 20 wrong tokens in 10 minutes gets 429 for the rest of that
  window (the right token still works). A new token works at once; the old
  one stops.
- **Call it from your server, not from the browser**: anyone who has the
  token can create accounts.
- **Answers**: `{"meta": {"code", "status", "ip_address", "message"},
  "data": {...}}`. Xray answers carry `hostname`, `ISP`, `CITY`, `username`,
  `expired`, `uuid`, `time`, `servername` and `pubkey` (SlowDNS's NS and
  public key, "" while SlowDNS does not carry Xray), `port`
  (`tls`/`none`/`any`), `path` (`stn`/`multi`/`grpc`/`up`) and `link`
  (`tls`/`none`/`grpc`/`uptls`/`upntls`; Trojan's `none` and `upntls` are
  ""). An unknown username is HTTP 400 with `meta.code` 401, as on Potato.
- **Units**: `expired` = days (1-3650), `kuota` = GB, `limitip` = devices at
  once (0 = unlimited for both), `timelimit` = `30m` / `2h` / `1d` (trials,
  up to 7 days). Dates are in the server's time zone.

```bash
curl -X POST https://<domain>/vps/vlessall \
  -H "Authorization: <token>" -H "Content-Type: application/json" \
  -d '{"username":"budi01","expired":30,"limitip":2,"kuota":100}'
```

### API 2.9 (`/vps/new/`)

The same paths, fields and answers as Potato Tunneling's API 2.9, next to
the 2.0 routes above (a website can use either). Same token. Answers:
`{"meta": {"code", "message", "success"}, "data": ...}`; a failure has
`meta` only, a delete or bot setting answers 204 with no body. Messages in
Indonesian with `Accept-Language: id`. The document is also at
`/vps/swagger.json`.

| Route | What it does |
|-------|--------------|
| `GET /vps/new/{proto}` | accounts, newest first, `page`/`per_page` (25, at most 100); filters `online`, `limit_ip`, `max_bw`, `banned_until` (1 yes, 2 no), `type` NORMAL/TRIAL, `status_lock`, `status` ACTIVE/RECOVERY, `created_by`, `created_start`/`_end`, `expired_…`, `updated_…` (YYYY-MM-DD) |
| `POST /vps/new/{proto}` | create: `username` (4-17), `days` (1-365), `pass_uuid` (made when empty), `limit_ip`, `quota` (GB), `device` PONSEL/STB, `created_by` (reseller, 17 letters/numbers/spaces) |
| `POST /vps/new/{proto}/trial` | trial: `time` in seconds (120 to 7 days; default 3600), the rest optional |
| `GET /vps/new/{proto}/{username}` | one account (RECOVERY ones too) |
| `DELETE /vps/new/{proto}/{username}` | an ACTIVE account goes to RECOVERY; a RECOVERY one is removed for good |
| `PATCH /vps/new/{proto}/{username}` | `days` ±, `banned` ± seconds, `limit_ip`/`quota` ± (or set with `is_replace`; -10000 = unlimited; a reduction stops at 1 IP / 1 GB), `pass_uuid`, `created_by`, `unlock`, `recover`, `reset_bandwidth_usage`; `user1,user2` or `0` (all) |
| `GET`/`PATCH /vps/new/features/bot_config` | the Telegram bot: `chat_id`, `bot_notif`, `bot_backup`, `send_bot_notif`, `send_bot_backup` (query parameters) |

- **Protocols**: `ssh`, `openvpn`, `vmess`, `vless`, `trojan`. `openvpn` is
  the SSH accounts (OpenVPN logs in with them), with OpenVPN's ports and
  `url_config` (the profiles zip). Also `zivpn` (menu 10, where
  installed; 503 otherwise): the password is `uuid` in the create/trial
  answer (Potato's shape) and `password` in the account answers; with
  Include ZIVPN to SSH on, a ZiVPN password may not be an SSH username, nor
  a new SSH username a ZiVPN password; `ports` none/tls. Potato's
  `noobzvpns`, `hysteria`, `l2tp` and `wireguard` answer 503.
- **Fields mapped**: `status` ACTIVE (active or locked) / RECOVERY (expired
  or deleted); `status_lock` LOCKED while suspended; `banned_until` the end
  of a timed lock (PATCH `banned` or Limit IP; lifted by itself then);
  `type` TRIAL for trials (also menu ones); `online` the live sessions
  (SSH/Dropbear, OpenVPN, Xray's last two minutes). SSH traffic is not
  counted, so SSH `quota`/`max_bw` stay 0. `url_detail` is "".
- **PATCH rules**, as Potato: `banned` not with `pass_uuid` or `unlock`;
  `recover` not with `unlock`, `banned` or `reset_bandwidth_usage`;
  `pass_uuid` not for many accounts; `pass_uuid` and `created_by` apply only
  to an unlocked account (or with `unlock: true`); a `days` reduction past
  the end deletes the account (to RECOVERY); `recover` takes `days`,
  `quota`, `limit_ip` as the new values (`days` 0 keeps an expiry still in
  the future). Each account's answer has `status` and `reason`. One named
  account left unchanged answers an error code instead of 200: 409 when its
  state refuses the change (in RECOVERY without `recover`, `recover` of one
  not in RECOVERY or without `days` after its expiry), 503 when another
  change held the account lock (send it again). A name given twice in a
  list is changed once.
- **Device presets and trial length**: `/usr/sbin/vpnauto/api-device.conf`
  (`PONSEL_LIMIT_IP=2`, `PONSEL_QUOTA=0`, `STB_LIMIT_IP=1`, `STB_QUOTA=0`,
  `TRIAL_TIME=3600` unless set there).
- **bot_config**: one bot sends the report and the backups; a different
  `bot_backup` token is kept in `/usr/sbin/vpnauto/bot-backup.key` and
  then sends the backups (it is in backups and restores). A token Telegram
  refuses is not saved.

```bash
curl -X POST https://<domain>/vps/new/vless \
  -H "Authorization: <token>" -H "Content-Type: application/json" \
  -d '{"username":"budi01","days":30,"limit_ip":2,"quota":100,"created_by":"toko a"}'
curl -X PATCH https://<domain>/vps/new/vless/budi01 \
  -H "Authorization: <token>" -H "Content-Type: application/json" -d '{"days":30}'
```

How it is built: HAProxy passes `/vps/` to `vpnauto-api.service` over a Unix
socket only HAProxy can open. It runs as the user `vpnauto-api`, without
network access, and can read only the token's SHA-256. Each account change
goes to `api-exec`, started as root for that one request, which checks
every value again and uses the menu's functions (audit actor `api`);
`/vps/new/` requests are handled by `api-v2.sh` (a library api-exec loads).
Accounts have two columns for it, `created_by` and `kind` (NORMAL/TRIAL),
added to an older database by itself.

## Telegram bot and backups

### Telegram bot (SETUP BOT)

`menu` -> `5` (also FEATURES `7`) shows the BOT API (token) and CHATID in
use:

| Key | Option |
|-----|--------|
| 1 | Make BOT API & CHATID (only while none is set; otherwise use 4) |
| 2 | Notification from BOT: ON/OFF, and Set Time Notif |
| 3 | Backup VPS from BOT: ON/OFF, and Set Time Backup |
| 4 | Change BOT API & CHATID (a test message is sent) |
| 5 | Back to Menu |

Times are `Nm` or `Nh`, 5 minutes to 168 hours (`/usr/sbin/vpnauto/bot.conf`).
**Notification** sends a server report to the admin chat (hostname, IP,
domain, uptime, load, RAM, today's traffic, active accounts per protocol);
it is off by default, every 10m once turned on. **Backup** is on, every
hour, after an install; each backup goes to Telegram once the bot is set,
and OFF stops only the automatic ones (shell: `bot-notify`).

### Extra domains

FEATURES 10 (`extra-domain`) lists the other domains this server answers
to: those of servers whose customers moved here, so their apps keep
working once the domain's DNS points here. Each gets its own Let's Encrypt
certificate through the webroot (nothing stops), installed in
`/usr/sbin/vpnauto/cert/extra/` and served by HAProxy by SNI; any other
name still gets this server's certificate, and one domain's failed renewal
touches only its own. Routing goes by payload, so nothing else changes.
`extra-domain add D...`, `extra-domain remove D` and `extra-domain list`
do the same from the shell; certbot's renewals are installed by
`cert-deploy`. Backups carry the list, and a restore offers it again.

### Backup and restore

A backup (FEATURES 8, or the timer) holds the account database, the domain,
the Telegram settings, the website API token, the SSH banner
(`/etc/issue.net`), the SlowDNS key pair and nameserver, the OpenVPN CA and
keys, and each Xray protocol's `outbounds.json`, `rules.json` and routing
UUID. It does not hold
`/etc/passwd` or `/etc/shadow`: restore recreates the SSH accounts from the
database.

The file, `backup-<date>-<code>.zip`, is a plain zip **without a password**:
restore never asks for one. Anyone who gets the file or its link can read
it, customer passwords and the server keys included, so keep the backup
chat private and the links to yourself. It goes to Telegram; with a domain
it also gets a
download link, `https://<domain>/vpnauto/backup/<random id>/<file>` (the
newest 48 links work while this server is up). No other copy is kept on
the server.

A backup that fails (the database cannot be read, Telegram does not take the
file, ...) is reported to the bot chat at once, the first time in a row
only; the next backup that goes through says in its caption how many failed
and since when (`/usr/sbin/vpnauto/backup.failed` until then).

To open one by hand: `unzip backup-<date>-<code>.zip`. An older encrypted
one (`.enc`, made until 2026-12-08):

```bash
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 \
  -in backup-<date>-<code>.enc -out backup.zip -pass file:/usr/sbin/vpnauto/backup.pass
```

**Restore** (FEATURES 9) takes backups from Telegram only: paste the Link
of a backup message, or forward the backup file to your bot and press Enter
(it fetches the newest file the bot got in the last 24 hours, from the
backup chat or an admin of it), which works when the old server is gone. A
backup without a password is restored without any question about one.
Older encrypted backups are still read: `backup-*.enc` (AES) and older
`backup-*.zip` with a ZipCrypto password (the password reaches Python's
`zipfile` on stdin, never a command line).

- **Potato backups** (the zip a Potato Tunneling server's Backup menu makes,
  as a link or a forwarded file) are restored too, with no password asked.
  The SSH, VMess, VLESS and Trojan accounts in its `potato.db` (username,
  password/UUID, expiry, Limit IP, quota and usage, RECOVERY = expired,
  locks, trials) are taken over; rows that are not plain data, or an Xray
  account whose name or UUID another one has, are left out and listed. The
  same questions follow (keep the accounts here, SlowDNS key and nameserver,
  banner); the routing identity UUIDs are taken. The Potato server's
  passwd/shadow, Xray config, cron jobs and Telegram bot are not used.
  Customers keep their logins once the old domain (and SlowDNS NS) point
  here. Old Potato backups without `potato.db` are refused.
- **Several backups merged** (moving many servers onto one): paste one Link
  per line (up to 50; an empty line ends the list), ours and Potato's mixed.
  Each is opened and checked on its own, then their accounts go into one
  database: for the same protocol and name (ignoring case), or the same
  UUID/password, the account in use is kept over an expired one, then the
  later expiry, then the backup given first; every account in use that is
  left out is listed with the backup that kept the other one. The rest
  comes from the first backup that has it; SlowDNS (one key and nameserver
  per server) is picked by number when the backups differ. The usual
  questions follow (keep the accounts here, banner, Continue).
- At the end, the backups' domains are offered as **extra domains**.
- For an older encrypted backup, this server's old backup password and the
  ones `uninstall` kept are tried first; one from another server asks for
  that server's password (it is in that backup's Telegram caption).
- Before anything changes, restore shows the backup's date and accounts.
  Accounts in use now that the backup lacks are kept unless you say no. The
  replaced database is kept in `/root/vpnauto-backups/pre-restore-<date>.db`
  (the newest 10).
- This server keeps its own domain; a different one in the backup is only
  reported (switch with FEATURES 17 once its DNS points here).
- The SlowDNS key pair and nameserver are taken only if you agree, and so
  are OpenVPN keys that differ from this server's (both CA fingerprints are
  shown): taken, the old server's profiles work again and the ones this
  server gave out stop. Customer users the restored database does not know
  as active are offered for removal.
- The backup's SSH banner replaces this server's if you agree (up to 2000
  bytes, Dropbear's limit). Dropbear is restarted to show it at once when
  nobody is connected to it; otherwise only if you say so, and the old
  banner is put back if Dropbear does not start with the new one.

## Security

### OpenSSH: tunnels only (ssh-guard)

`ssh-guard` writes `/etc/ssh/sshd_config.d/90-vpnauto-guard.conf` at the end
of the install, 30 seconds after every boot (`ssh-guard.timer`) and after
every update, and reloads sshd (sessions stay) only when the file changed
and `sshd -t` accepts it.

- **Customers get tunnels only** (every account but root): forwarding to an
  address (`-L`/`-D`, what VPN apps use) works; listening ports on the
  server, Unix socket, agent, X11 and tun forwarding are refused. The VPN
  accounts have the `nologin` shell.
- **No root password from this server itself**: while `PermitRootLogin
  yes`, OpenSSH refuses root passwords from loopback, this server's own
  addresses and the OpenVPN subnets, where customers' tunnels (and Squid)
  arrive from; a root key still works there, and a password from anywhere
  else. Dropbear refuses root passwords everywhere.
- systemd's local sshd socket (`sshd-unix-local.socket`) is masked.
- `PermitRootLogin` is yours to set, by hand (`sshd -t` first).
- **`/run/sshd`** is lost at every boot, and an sshd started outside systemd
  then fails with *Missing privilege separation directory*: a tmpfiles entry
  and `ssh-guard` re-create it (keep `ssh-guard.timer` enabled). Where
  systemd cannot start sshd, `ssh-guard` starts `/usr/sbin/sshd` itself when
  nothing listens on 22; do not follow it with `systemctl restart ssh`.

### Security patch (FEATURES 16)

Security SYN ETC shows Patch Security ON or OFF: 1 Security ON, 2 Security
OFF (`menu-hardening --on`, `--off`, `--status`). It is off by default and
never applied by the installer. ON installs:

- `/etc/sysctl.d/90-vpnauto-security.conf`: SYN cookies, a SYN backlog of at
  least 8192, fewer SYN-ACK retries, redirects and source routes ignored, a
  loose reverse-path filter (OpenVPN); OFF puts the earlier values back.
- the nftables table `inet vpnauto_security` (input only, loopback exempt),
  checked before it loads: drops invalid packets and TCP flag combinations
  no real stack sends (NULL, XMAS, SYN+FIN, SYN+RST), and limits new
  connections to 300 a second per source address (burst 600). Cloudflare's
  addresses and established or forwarded traffic are not limited.
  `vpnauto-security.service` loads it at boot.

### Firewall (net-guard)

The installer leaves the provider's firewall alone, except that SlowDNS's
ports are opened in it: when ufw or firewalld is active, iptables' INPUT
chain drops or rejects, or an nftables input chain has policy drop,
net-guard adds accept rules for udp/53 and udp/5300 there (tagged
`vpnauto-dns`; on every start, so iptables rules come back after a reboot;
`net-guard uninstall` removes only these). Nothing is closed.
`net-guard.service` loads one nftables table of its own, `inet vpnauto_guard`,
which:

- refuses tcp/8081, loopback included: the WS engine's REST API trusts
  127.0.0.1, which every customer reaches through an SSH tunnel (`API_ALLOW`
  in `/usr/sbin/vpnauto/net-guard.conf` admits listed outside addresses);
- drops tcp/7100-7600 (UDPGW) and tcp/81 (nginx) from outside;
- redirects udp/5300 to SlowDNS on udp/53 and keeps each DNS query in
  connection tracking for 5 s, so a busy SlowDNS cannot fill the table;
- while `udp-custom` is enabled, redirects every other UDP port to UDP
  Custom (see [UDP Custom](#udp-custom)), new flows only;
- lets only HAProxy and Xray reach the internal ports that trust the
  client address they are given (nginx 81, HAProxy 10080/10082, Xray's
  inbounds), so a customer's port forward cannot fake one;
- keeps Xray's traffic off this server's own, private, CGNAT and link-local
  addresses (a cloud's metadata service), DNS excepted; your own outbounds
  included;
- keeps SSH customers' port forwards off private, CGNAT and link-local
  addresses too (this server's own stay open: UDPGW). OpenSSH sessions by
  the customer's uid; Dropbear, UDP Custom, UDPGW and the WS engine, which
  run as root, by systemd drop-ins (`IPAddressDeny`, `90-vpnauto-egress.conf`) that allow this
  server's addresses and resolvers, applied without a restart.

`nftables.service` flushes every table when it starts, reloads or stops;
drop-ins load the panel's tables again after each. Commands: `net-guard
status`, `check` (validate only), `flush` (remove until the next apply).

## Logs, cleaner and tuning

- **Logs** (`fixlog.timer`, every hour): a log over 10 MB keeps its last
  5000 lines, in place (syslog, auth, HAProxy, ssh-ws, nginx, Squid, Xray,
  OpenVPN); rotated logs older than 7 days are deleted.
- **Journal**: capped at 200 MB and 7 days by journald
  (`/etc/systemd/journald.conf.d/90-vpnauto.conf`). The timer jobs
  (`autoexpire` every minute, `limit-ip-ssh` every 2 minutes), the backup
  and the SETUP BOT report log only notices, warnings and errors there.
- **Cleaner** (`clean.timer`, daily): apt cache and unused packages, `/tmp`
  and `/var/tmp` files older than 2 days, logs over 20 MB trimmed to 3000
  lines, rotated logs older than 14 days deleted, the journal vacuumed.
  Run `clean` for its own menu (a full clean also drops the page cache;
  6 turns the timer on or off).
- **Settings** in `/usr/sbin/vpnauto/clean.conf`: `LOG_MAX_MB`,
  `LOG_KEEP_LINES`, `ROTATED_KEEP_DAYS`, `JOURNAL_MAX`, `JOURNAL_DAYS`
  (fixlog); `LOG_TRIM_MB`, `TMP_AGE_DAYS`, `JOURNAL_MAX_SIZE`,
  `JOURNAL_MAX_TIME` (clean).
- **Connection tracking** (`sys-tune`, `sys-tune status`): up to 131072
  entries (a 1 GB VPS starts with 8192, and a full table drops new
  connections); an idle established TCP entry is forgotten after 7440 s
  instead of 5 days, the shortest RFC 5382 allows NAT. BBR and fq are set
  by the installer.
- **Swap**: the installer makes `/swapfile` when there is none, 2 GB up to
  2.5 GB of RAM and 4 GB above, smaller when the disk is short.

## Updating, reinstalling and uninstalling

### Updating

`menu-update --check` compares the installed commit with GitHub `main` and
offers to update; `--update` deploys now; `--info` shows what an update
replaces. **Auto Update** (FEATURES -> 20, off until you turn it on; also
`menu-update --auto-on` / `--auto-off`) checks every day between 04:00 and
05:00 server time and updates when GitHub has a newer commit (log:
`/usr/sbin/vpnauto/.update.log`). One update runs at a time.

An update deploys from the local git checkout (`/root/scvpn` or
`/opt/scvpn`, `git pull --ff-only`; one with uncommitted changes is
refused), otherwise from the GitHub tarball of the checked commit, and
records it in `/usr/sbin/vpnauto/.commit`. It replaces the scripts, then
`menu-update --post-update` re-applies every part (timers, Xray, firewall,
certbot hooks, website API, OpenVPN, OHP, Squid, logs, UDP Custom, bot,
ssh-guard, UDPGW, HAProxy, SlowDNS); a failed step is retried every 30
minutes, up to 5 times. Accounts, the database and the certificates are not
touched; HAProxy and sshd are reloaded, and Xray, SlowDNS, UDP Custom or
OHP restart only when their own config changed.

### Reinstalling

To run the installer again and reconfigure the machine, run the one-command
install again (it updates `/root/scvpn` with `git pull`) or
`./install.sh` in the checkout; choose 2 Overwrite to rewrite the nginx and
HAProxy configs. Accounts, the database, the SlowDNS and OpenVPN keys and
an old backup password are kept. It restarts services, so every connected
customer is disconnected.

### Uninstall

Run `uninstall` from a session on port 22 (or the provider's console): it
stops Dropbear, HAProxy and the WS engine and removes the extra SSH ports,
so it refuses any other port. Type `yes` to proceed. It removes the panel's
services, configs, accounts (and their Unix users), `/usr/sbin/vpnauto`
with the database, and its nftables tables; it takes its Banner and Port
lines out of `sshd_config` (port 22 stays) and puts back the login profile,
and systemd-resolved if that was in use. It keeps an old backup password as
`/root/vpnauto-backups/backup.pass.<date>` (restore tries it, so older
encrypted Telegram backups open after a reinstall) and asks before removing
`/swapfile`. Packages installed with apt stay.

## Testing and troubleshooting

`/` on the HAProxy ports goes to the WS engine, which answers 101 to
anything; the landing page is under `/vpnauto/`.

```bash
curl -sI http://SERVER_IP/vpnauto/      # 200 OK (nginx landing page)
curl -sI http://SERVER_IP/            # 101 (WS engine)
ss -tulpn | grep -E ':(80|443|8888)\b'
```

If a VPN client cannot connect, open CHECK SERVICES (`menu` -> `9`) or
FEATURES -> 15 (Start/Stop Service) first: they show which service is down.
Then `systemctl status <unit>` and `journalctl -u <unit>`; for SSH Limit IP
`limit-ip-ssh --dry-run`, for SlowDNS `slowdns-setup status`.

## License

Apache License 2.0
