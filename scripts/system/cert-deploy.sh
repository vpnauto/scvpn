#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Install this domain's Let's Encrypt certificate into
#              /usr/sbin/vpnauto and HAProxy, then reload HAProxy
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# Run by the installer, by the certificate menu, and by certbot after every
# renewal (/etc/letsencrypt/renewal-hooks/deploy/vpnauto.sh). The running
# files are only replaced once the new certificate has been checked, and
# HAProxy is reloaded, not restarted, so connected customers stay connected.
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh
require_root

# --hooks: make certbot's scheduled renewals work on this stack.
#  - deploy: copy every renewed certificate into HAProxy (without this the
#    copies in haproxy.pem were never refreshed and expired at day 90);
#  - pre/post: a certificate issued with --webroot (the default now: HAProxy
#    sends port 80's /.well-known/acme-challenge/ to nginx) renews without
#    stopping anything. One issued --standalone renews the same way, which
#    needs port 80: HAProxy is stopped for those renewals only.
if [[ "${1:-}" == "--hooks" ]]; then
  h=/etc/letsencrypt/renewal-hooks
  mkdir -p "$h/deploy" "$h/pre" "$h/post"
  cat >"$h/deploy/vpnauto.sh" <<'EOF'
#!/bin/sh
# vpnauto: install the renewed certificate into HAProxy.
exec /usr/sbin/cert-deploy
EOF
  cat >"$h/pre/vpnauto.sh" <<'EOF'
#!/bin/sh
# vpnauto: a standalone renewal needs port 80, which HAProxy holds.
# certbot runs this once before renewing, whichever certificates are due.
# With extra domains (their certificates renew through the webroot),
# HAProxy is stopped only when this server's own certificate is
# standalone AND due (30 days, certbot's default): not every time one of
# theirs is. Without them, whenever this server's own is standalone.
d=$(cat /usr/sbin/vpnauto/domain 2>/dev/null)
if grep -qs '^authenticator = standalone' "/etc/letsencrypt/renewal/${d}.conf" \
   && { [ ! -s /usr/sbin/vpnauto/extra-domains ] \
        || ! openssl x509 -noout -checkend 2592000 -in "/etc/letsencrypt/live/${d}/cert.pem" >/dev/null 2>&1; }; then
  # Back in 5 minutes even if certbot dies before the post hook.
  systemd-run --quiet --unit=vpnauto-haproxy-guard --on-active=300 /bin/systemctl start haproxy >/dev/null 2>&1
  systemctl stop haproxy
fi
exit 0
EOF
  cat >"$h/post/vpnauto.sh" <<'EOF'
#!/bin/sh
# vpnauto: bring HAProxy back if the pre hook stopped it, and end the
# pre hook's safety timer (left behind, it blocked the next one's name).
systemctl stop vpnauto-haproxy-guard.timer >/dev/null 2>&1
systemctl is-enabled --quiet haproxy && systemctl start haproxy
# Extra domains renewed in this run (extra-domain deploy): one reload for
# all of them, once the config still checks.
if [ -e /run/vpnauto/haproxy-reload ]; then
  rm -f /run/vpnauto/haproxy-reload
  systemctl is-active --quiet haproxy && haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1 \
    && systemctl reload haproxy
fi
exit 0
EOF
  chmod 755 "$h/deploy/vpnauto.sh" "$h/pre/vpnauto.sh" "$h/post/vpnauto.sh"
  exit 0
fi

# --to-webroot: a certificate issued --standalone (the fallback when the
# webroot check failed) renewed the same way, stopping HAProxy, and every
# customer with it, at each renewal. Switch its renewal to the webroot, but
# only once a dry run against Let's Encrypt's staging server (no rate limit,
# nothing saved) passes with it; otherwise the file is put back.
if [[ "${1:-}" == "--to-webroot" ]]; then
  d=$(cat "$AS_DOMAIN_FILE" 2>/dev/null); conf="/etc/letsencrypt/renewal/${d}.conf"
  webroot=/var/www/html/vpnauto
  [[ -n "$d" ]] && grep -qx 'authenticator = standalone' "$conf" 2>/dev/null || exit 0
  systemctl is-active --quiet haproxy && systemctl is-active --quiet nginx \
    && grep -qs 'is_acme' /etc/haproxy/haproxy.cfg || { warn "HAProxy/nginx not ready for the webroot; renewals stay standalone."; exit 1; }
  bak=$(mktemp) || exit 1
  cp -p "$conf" "$bak"
  sed -i "s|^authenticator = standalone\$|authenticator = webroot\nwebroot_path = ${webroot},|" "$conf"
  mkdir -p "${webroot}/.well-known/acme-challenge"
  if certbot renew --dry-run --cert-name "$d" --no-random-sleep-on-renew >>/var/log/vpnauto-certbot.log 2>&1; then
    rm -f "$bak"; ok "Renewals of ${d} now use the webroot: HAProxy keeps running."
    exit 0
  fi
  cp -p "$bak" "$conf"; rm -f "$bak"
  warn "The webroot dry run failed (/var/log/vpnauto-certbot.log); renewals stay standalone."
  exit 1
fi

domain=$(cat "$AS_DOMAIN_FILE" 2>/dev/null)
[[ -n "$domain" ]] || { err "No domain set in ${AS_DOMAIN_FILE}."; exit 1; }
live="/etc/letsencrypt/live/${domain}"

# certbot names the renewed lineage; another certificate on this host is not
# ours. Said in the log: after a domain change without a new certificate,
# this is why HAProxy's copy is no longer refreshed.
if [[ -n "${RENEWED_LINEAGE:-}" && "$RENEWED_LINEAGE" != "$live" ]]; then
  # An extra domain's certificate (extra-domain): installed by it.
  xd="${RENEWED_LINEAGE##*/}"
  if [[ -x /usr/sbin/extra-domain ]] && valid_domain "$xd" \
     && grep -qxF "$xd" "${AS_ETC}/extra-domains" 2>/dev/null; then
    exec /usr/sbin/extra-domain deploy "$xd"
  fi
  echo "cert-deploy: ${RENEWED_LINEAGE} renewed, but this server's domain is ${domain}; HAProxy's certificate left as is" >&2
  exit 0
fi

crt="${live}/fullchain.pem"
key="${live}/privkey.pem"
if [[ ! -s "$crt" || ! -s "$key" ]]; then
  err "No Let's Encrypt certificate for ${domain}; nothing changed."; exit 1
fi
if ! openssl x509 -noout -checkend 0 -in "$crt" >/dev/null 2>&1; then
  err "The certificate for ${domain} is unreadable or expired; nothing changed."; exit 1
fi
# The key must belong to the certificate, or HAProxy refuses to start.
if [[ "$(openssl x509 -noout -pubkey -in "$crt" 2>/dev/null | openssl sha256)" != \
      "$(openssl pkey -pubout -in "$key" 2>/dev/null | openssl sha256)" ]]; then
  err "Certificate and key for ${domain} do not match; nothing changed."; exit 1
fi

umask 077
mkdir -p "${AS_ETC}/cert" /etc/haproxy
chmod 700 "${AS_ETC}/cert"
pem="${AS_ETC}/cert/cert.pem"
tmp=$(mktemp "${AS_ETC}/cert/.cert.pem.XXXXXX") || exit 1
cat "$crt" "$key" >"$tmp"
[[ -f "$pem" ]] && cp -fp "$pem" "${pem}.prev"
mv -f "$tmp" "$pem"

if [[ -f /etc/haproxy/haproxy.cfg ]] && ! haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then
  err "HAProxy rejected the new certificate; the previous one was put back."
  [[ -f "${pem}.prev" ]] && mv -f "${pem}.prev" "$pem"
  exit 1
fi
rm -f "${pem}.prev"
# cert.crt/cert.key only once HAProxy took the new one: written before the
# check, a refused certificate stayed there for ZiVPN.
install -m 0644 "$crt" "${AS_ETC}/cert/cert.crt"
install -m 0600 "$key" "${AS_ETC}/cert/cert.key"

# ZiVPN serves TLS itself: its copy of the certificate (it restarts only
# when it changed; not installed: nothing).
[[ -x /usr/sbin/zivpn-setup ]] && /usr/sbin/zivpn-setup cert >/dev/null 2>&1

if systemctl is-active --quiet haproxy; then
  # A failed reload fails the run: certbot's deploy hook reports it, and
  # HAProxy would otherwise serve the old certificate until it expires.
  if systemctl reload haproxy; then ok "Certificate for ${domain} installed; HAProxy reloaded."
  # Exit 2, not 1: the files are in place and the next reload or restart
  # serves them (menu-host keeps the new domain then).
  else err "Certificate for ${domain} installed, but HAProxy did not reload: systemctl status haproxy"; exit 2; fi
else
  ok "Certificate for ${domain} installed (HAProxy is not running)."
fi
exit 0
