#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: CHECK SERVICES (main menu 9, FEATURES 6): the services
#              Potato lists, ON or OFF
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
if [[ -f /usr/sbin/vpnauto/lib/xray.sh ]]; then
  . /usr/sbin/vpnauto/lib/xray.sh
else
  . /usr/sbin/vpnauto/lib/common.sh
fi
pt_locale

listening() { ss -tlnH "sport = :$1" 2>/dev/null | grep -q .; }

# row NAME OK(0|1): " SSH            : [ON]" in Potato's colours.
row() {
  if (( $2 )); then printf ' %-14s : \033[32m[ON]\033[0m\n' "$1"
  else printf ' %-14s : \033[31m[OFF]\033[0m\n' "$1"; fi
}
is() { "$@" && echo 1 || echo 0; }

# OpenSSH is "ssh" on Debian and Ubuntu, "sshd" elsewhere.
ssh_on() { svc_active ssh || svc_active sshd; }
ovpn_on() { svc_active openvpn-server@server-tcp-1194 && svc_active openvpn-server@server-udp-25000; }
# UDPGW: BadVPN on 7100-7600 (7300 may be served by ssh-ws instead).
udpgw_on() { local p; for p in 7100 7200 7300 7400 7500 7600; do listening "$p" || return 1; done; }
# HAProxy: its listeners are what customers reach.
web_on() { svc_active haproxy; }
http_on() { svc_active haproxy && listening 80; }
https_on() { svc_active haproxy && listening 443; }
xray_on() { declare -F xr_unit >/dev/null && svc_active "$(xr_unit "$1")"; }
# SlowDNS carrying OpenVPN: FEATURES -> 19 -> "Change SSH to OpenVPN" points
# it at the OpenVPN TCP server.
dns_ovpn_on() {
  svc_active slowdns && grep -qxF "FORWARD=127.0.0.1:1194" "${AS_ETC}/slowdns/slowdns.conf" 2>/dev/null
}

pt_screen
echo ""
row "SSH"         "$(is ssh_on)"
row "DROPBEAR"    "$(is svc_active dropbear)"
row "OPENVPN"     "$(is ovpn_on)"
row "SQUID"       "$(is svc_active squid)"
row "NGINX"       "$(is svc_active nginx)"
row "BADVPN"      "$(is udpgw_on)"
row "VMESS"       "$(is xray_on vmess)"
row "VLESS"       "$(is xray_on vless)"
row "TROJAN"      "$(is xray_on trojan)"
row "SlowDNS"     "$(is svc_active slowdns)"
row "ZIVPN"       "$(is svc_active zivpn)"
row "DNS OpenVPN" "$(is dns_ovpn_on)"
row "WEB"         "$(is web_on)"
row "HTTP"        "$(is http_on)"
row "HTTPS"       "$(is https_on)"
echo ""
pt_line
echo ""
pt_enter
exit 0
