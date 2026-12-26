#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Change Domain VPS (FEATURES 17): the server's domain and its
#              Let's Encrypt certificate
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# The screen shows the domain in use and asks for the new one at once (Enter
# alone goes back without a change). A new domain is checked, nginx and the
# OpenVPN profiles are pointed at it, and a certificate is requested for it.
# Typing the domain already in use requests its certificate again. Renewals
# need nothing from here: certbot's timer renews the certificate and
# cert-deploy installs it (see cert-deploy --hooks).
# ========================================================
[[ -f /usr/sbin/vpnauto/lib/common.sh ]] && . /usr/sbin/vpnauto/lib/common.sh
require_root

# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }

# Let's Encrypt validates HTTP-01 on port 80. HAProxy sends port 80's
# /.well-known/acme-challenge/ to nginx, which serves it from the webroot, so
# nothing has to stop. Only when that check fails does certbot run
# standalone, while HAProxy is stopped for a few seconds (asked first). The
# current certificate is never deleted first, HAProxy always comes back, and
# the new certificate is installed only after it has been issued and checked
# (cert-deploy). Returns non-zero when no certificate was installed.
host_cert() {
    local domain; domain=$(cat "${AS_DOMAIN_FILE}" 2>/dev/null)
    if ! valid_domain "$domain"; then
        err "No valid domain is set."
        return 1
    fi

    command -v certbot >/dev/null 2>&1 || apt-get install -y certbot >/dev/null 2>&1
    /usr/sbin/cert-deploy --hooks >/dev/null 2>&1
    local webroot=/var/www/html/vpnauto rc=1
    local -a common=(--preferred-challenges http -d "$domain" --agree-tos
                     --email "admin@${domain}" --non-interactive --keep-until-expiring)

    if systemctl is-active --quiet haproxy && systemctl is-active --quiet nginx &&
       grep -qs 'is_acme req.payload(0,0)' /etc/haproxy/haproxy.cfg; then
        info "Requesting a certificate for ${domain} (customers stay connected)..."
        mkdir -p "${webroot}/.well-known/acme-challenge"
        certbot certonly --webroot -w "$webroot" "${common[@]}" \
            >>/var/log/vpnauto-certbot.log 2>&1 && rc=0
    fi

    # Fallback: certbot answers the challenge itself, which needs port 80.
    if (( rc != 0 )); then
        warn "The webroot check did not pass. Trying standalone instead:"
        warn "ports 80/443 stop for a few seconds; connected customers reconnect."
        if ! pt_yes " Continue? (y/N): "; then
            info "Cancelled; the current certificate stays in use."
            return 1
        fi
        local was_active=0
        systemctl is-active --quiet haproxy && was_active=1
        if (( was_active )); then
            # Bring HAProxy back in 3 minutes even if this session dies.
            systemd-run --quiet --unit=vpnauto-haproxy-guard --on-active=180 \
                /bin/systemctl start haproxy >/dev/null 2>&1
            systemctl stop haproxy
        fi
        rc=0
        certbot certonly --standalone "${common[@]}" \
            >>/var/log/vpnauto-certbot.log 2>&1 || rc=$?
        if (( was_active )); then
            systemctl start haproxy
            systemctl stop vpnauto-haproxy-guard.timer >/dev/null 2>&1
            systemctl is-active --quiet haproxy ||
                err "HAProxy did not come back: systemctl status haproxy --no-pager -l"
        fi
    fi

    if (( rc == 0 )); then
        # Unchecked, a failed deploy (HAProxy check) left the new domain in
        # every link while HAProxy still served the old certificate. Exit 2:
        # installed, only the reload failed; the domain must stay, or the
        # next reload would serve this certificate for the old domain.
        local drc=0
        /usr/sbin/cert-deploy || drc=$?
        if (( drc == 1 )); then
            err "The certificate was issued, but HAProxy could not load it. The current one is still in use."
            return 1
        elif (( drc != 0 )); then
            warn "Reload HAProxy (systemctl reload haproxy) to serve the new certificate."
        fi
        # Issued --standalone: renewals use the webroot once it is proven to
        # work, so they do not stop HAProxy (no-op for a webroot certificate).
        /usr/sbin/cert-deploy --to-webroot
        return 0
    fi
    err "certbot could not issue a certificate. The current one is still in use."
    tail -n 6 /var/log/vpnauto-certbot.log 2>/dev/null | sed 's/^/    /'
    info "Check that ${domain} points to this server and that port 80 is reachable."
    return 1
}

# Point nginx's server_name and the OpenVPN downloads at the new name:
# host_apply OLD NEW. HAProxy routes by payload, not by name, and Xray's
# links read the domain file, so neither needs a change. If nginx rejects
# the result its config is put back, nothing is reloaded, and the domain
# file is not written.
host_apply() {
    local old="$1" new="$2" ng=/etc/nginx/vpnauto.conf f
    if [[ -f "$ng" ]]; then
        cp -f "$ng" "${ng}.bak-host"
        sed -i -E "s|^([[:space:]]*server_name)[[:space:]].*;|\1 ${new} www.${new};|" "$ng"
        if ! nginx -t >/dev/null 2>&1; then
            mv -f "${ng}.bak-host" "$ng"; warn "nginx rejected the change."; return 1
        fi
        rm -f "${ng}.bak-host"
        systemctl reload nginx 2>/dev/null
    fi
    echo "$new" > "${AS_DOMAIN_FILE}"

    # The .ovpn profiles customers download name the server in "remote".
    # Only the old domain, matched whole, is replaced (both are checked by
    # valid_domain, or the old one is the IPv4 address of a server installed
    # without a domain: no sed metacharacters but dots).
    if valid_domain "$old" || [[ "$old" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        for f in /var/www/html/vpnauto/openvpn/tcp.ovpn /var/www/html/vpnauto/openvpn/udp.ovpn; do
            [[ -f "$f" ]] || continue
            sed -i -E "s|^remote[[:space:]]+${old//./\\.}([[:space:]]+[0-9]+)[[:space:]]*$|remote ${new}\1|" "$f"
            grep -qE "^remote[[:space:]]+${new//./\\.}[[:space:]]" "$f" \
                || warn "$(basename "$f"): its remote line is not ${old}; update it by hand."
        done
    else
        warn "Old domain unknown: check the remote line in /var/www/html/vpnauto/openvpn/*.ovpn."
    fi
    # The other profiles (80, 443, OHP) and config.zip follow tcp.ovpn.
    [[ -x /usr/sbin/ovpn-profiles ]] && /usr/sbin/ovpn-profiles >/dev/null 2>&1
    return 0
}

# Where DOMAIN points, compared with this server's address: a warning only,
# as a domain behind Cloudflare's proxy (or one whose record is still
# propagating) shows other addresses and works all the same.
host_dns_check() {
    local d="$1" addrs ip
    addrs=$(getent ahostsv4 "$d" 2>/dev/null | awk '{print $1}' | sort -u)
    if [[ -z "$addrs" ]]; then
        warn "${d} does not resolve (no A record yet): the certificate request fails until it points here."
        return 1
    fi
    ip=$(get_public_ip)
    if [[ -z "$ip" ]] || grep -qxF "$ip" <<<"$addrs"; then return 0; fi
    if awk -v cdn4="${AS_CDN4:-}" -v cdn6="${AS_CDN6:-}" "${AS_CDN_AWK:-}"'
         { if (is_cdn($1)) c = 1 } END { exit !c }' <<<"$addrs" 2>/dev/null; then
        info "${d} is behind Cloudflare's proxy ($(paste -sd' ' <<<"$addrs"))."
    else
        warn "${d} points to $(paste -sd' ' <<<"$addrs"), not to this server (${ip})."
    fi
    return 1
}

# ---- The screen (FEATURES 17) ----
host_screen() {
    local cur host
    cur=$(head -c 300 "${AS_DOMAIN_FILE}" 2>/dev/null | tr -d '\r\n')
    pt_screen
    echo ""
    echo " Previous Domain :"
    printf '   %b%s%b\n' "$PT_HDR" "${cur:-not set}" "$NC"
    echo ""
    echo ""
    pt_ask " New Domain : " host
    host="${host//[[:space:]]/}"; host="${host,,}"
    # Enter alone: back, nothing changed.
    [[ -n "$host" ]] || pt_back menu-features
    echo ""
    # Checked before it reaches sed and nginx: a URL or a stray character
    # broke certificate issuance and could inject config.
    if ! valid_domain "$host"; then
        err "Not a domain name: ${host} (example: vpn.example.com)."
        pt_enter; pt_back menu-features
    fi
    if ! host_dns_check "$host" && ! pt_yes " Continue anyway? (y/N): "; then
        info "Cancelled; nothing changed."
        pt_enter; pt_back menu-features
    fi
    if [[ "$host" == "$cur" ]]; then
        info "${host} is already the domain; requesting its certificate again."
        host_cert
    elif host_apply "$cur" "$host"; then
        ok "Domain set to ${host}."
        # Without a certificate for it, links and OpenVPN profiles would
        # name a domain HAProxy has no certificate for (clients refuse the
        # TLS links) and renewals of the old one would stop being
        # installed: the old domain goes back.
        if host_cert; then
            # The new name was an extra domain (FEATURES 10): it is the
            # server's own now, so it leaves that list (its certificate,
            # the one just installed, stays).
            if [[ -x /usr/sbin/extra-domain ]] && /usr/sbin/extra-domain list | grep -qxF -- "$host"; then
                /usr/sbin/extra-domain remove "$host" >/dev/null 2>&1
            fi
            # The old name's certificate: certbot kept renewing it twice a
            # day for good (the name points elsewhere now), and a standalone
            # one stopped HAProxy, every customer with it, at each try. It
            # stays when the old name is kept as an extra domain: customers
            # whose apps still name it keep working while it points here.
            if valid_domain "$cur" && [[ -d "/etc/letsencrypt/live/${cur}" ]]; then
                if [[ -x /usr/sbin/extra-domain ]] && /usr/sbin/extra-domain list | grep -qxF -- "$cur"; then
                    :
                elif [[ -x /usr/sbin/extra-domain ]] \
                     && pt_yes " Keep ${cur} as an extra domain (its customers keep working)? (y/N): " \
                     && /usr/sbin/extra-domain add "$cur"; then
                    :
                else
                    certbot delete --cert-name "$cur" --non-interactive >/dev/null 2>&1 \
                        && info "Certificate of the old domain ${cur} removed."
                fi
            fi
        else
            if { valid_domain "$cur" || [[ "$cur" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; } \
               && host_apply "$host" "$cur"; then
                warn "No certificate for ${host}: the domain is ${cur} again."
            else
                warn "No certificate for ${host}; set the domain again once it points here."
            fi
        fi
    else
        err "Domain not changed; nginx keeps ${cur:-its current name}."
        pt_enter; pt_back menu-features
    fi
    pt_enter
    pt_back menu-features
}

pt_locale
pt_menu_start
host_screen
