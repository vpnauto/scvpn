#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Extra domains (FEATURES 10): other servers' domains this
#              server answers to as well, each with its own certificate
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# When the customers of other servers move here (several backups merged by
# restore), their apps still name their old server's domain. Pointed here
# (DNS), such a domain works at once for everything routed by payload
# (HAProxy, Xray, SSH WS), but TLS clients check the certificate against
# it. Each extra domain gets its own Let's Encrypt certificate, issued
# through the webroot (nothing stops), kept in ${AS_ETC}/cert/extra/ and
# served by HAProxy by SNI; any other SNI still gets this server's own
# certificate. One certificate per domain, so a domain that stops pointing
# here only fails its own renewal, never this server's certificate.
#
#   extra-domain               the screen
#   extra-domain list          the domains, one per line
#   extra-domain add D [D...]  issue each one's certificate, then add it
#   extra-domain remove D      remove it and its certificate
#   extra-domain deploy D      install D's renewed certificate (certbot's
#                              deploy hook, through cert-deploy)
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh
require_root

XD_LIST="${AS_ETC}/extra-domains"
XD_DIR="${AS_ETC}/cert/extra"
XD_WEBROOT=/var/www/html/vpnauto
XD_LOG=/var/log/vpnauto-certbot.log

xd_list() {
  local d
  [[ -f "$XD_LIST" ]] || return 0
  while IFS= read -r d; do valid_domain "$d" && echo "$d"; done <"$XD_LIST"
}
xd_has() { xd_list | grep -qxF -- "$1"; }
xd_main() { tr -d '[:space:]' <"$AS_DOMAIN_FILE" 2>/dev/null; }

# A lineage certbot renews standalone (an old main domain's, reused here)
# could never renew: HAProxy holds port 80 and the pre hook stops it only
# for this server's own domain. Switched to the webroot, which has just
# worked for it.
xd_webroot_renewal() {
  local conf="/etc/letsencrypt/renewal/$1.conf"
  grep -qx 'authenticator = standalone' "$conf" 2>/dev/null || return 0
  sed -i "s|^authenticator = standalone\$|authenticator = webroot\nwebroot_path = ${XD_WEBROOT},|" "$conf"
}

# xd_install D: D's certificate from certbot's live folder into XD_DIR,
# checked first (unexpired, key matching). The file is written beside the
# folder and moved in: HAProxy loads every file in it.
xd_install() {
  local d="$1" live="/etc/letsencrypt/live/$1" tmp
  [[ -s "${live}/fullchain.pem" && -s "${live}/privkey.pem" ]] || { err "No certificate for ${d}."; return 1; }
  openssl x509 -noout -checkend 0 -in "${live}/fullchain.pem" >/dev/null 2>&1 \
    || { err "The certificate for ${d} is unreadable or expired."; return 1; }
  [[ "$(openssl x509 -noout -pubkey -in "${live}/fullchain.pem" 2>/dev/null | openssl sha256)" == \
     "$(openssl pkey -pubout -in "${live}/privkey.pem" 2>/dev/null | openssl sha256)" ]] \
    || { err "Certificate and key for ${d} do not match."; return 1; }
  ( umask 077; mkdir -p "$XD_DIR" ) || return 1
  tmp=$(mktemp "${AS_ETC}/cert/.extra.XXXXXX") || return 1
  [[ -f "${XD_DIR}/${d}.pem" ]] && cp -fp "${XD_DIR}/${d}.pem" "${AS_ETC}/cert/.${d}.pem.prev"
  cat "${live}/fullchain.pem" "${live}/privkey.pem" >"$tmp" && chmod 600 "$tmp" \
    && mv -f "$tmp" "${XD_DIR}/${d}.pem" || { rm -f "$tmp"; return 1; }
}
# Put back the file xd_install replaced (HAProxy refused the new one).
xd_rollback() {
  local p="${AS_ETC}/cert/.$1.pem.prev"
  if [[ -f "$p" ]]; then mv -f "$p" "${XD_DIR}/$1.pem"; else rm -f "${XD_DIR}/$1.pem"; fi
}

# HAProxy's config names the folder only while it holds a certificate
# (haproxy-cfg); a certificate added to it or taken out needs a reload
# either way. haproxy-cfg checks the config and puts the previous one back
# when HAProxy refuses it.
xd_haproxy() {
  local out
  [[ -x /usr/sbin/haproxy-cfg ]] || return 0
  out=$(/usr/sbin/haproxy-cfg 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
  if grep -q 'unchanged' <<<"$out" && systemctl is-active --quiet haproxy; then
    haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1 || { err "HAProxy refuses its config: haproxy -c -f /etc/haproxy/haproxy.cfg"; return 1; }
    systemctl reload haproxy || return 1
  fi
  return 0
}

# Where D points: shown only. Behind Cloudflare's proxy it shows
# Cloudflare's addresses and the certificate is issued all the same.
xd_dns() {
  local d="$1" addrs ip
  addrs=$(getent ahostsv4 "$d" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd' ')
  ip=$(get_public_ip)
  if [[ -z "$addrs" ]]; then warn "${d} does not resolve yet."; return 1; fi
  [[ " ${addrs} " == *" ${ip} "* ]] && return 0
  info "${d} points to ${addrs} (this server: ${ip:-?}); fine if that is Cloudflare's proxy."
  return 0
}

# xd_add D...: each domain's certificate is requested through the webroot
# (HAProxy sends /.well-known/acme-challenge/ to nginx, whatever the
# name); only a domain whose certificate was issued is added.
xd_add() {
  local d main added=0 failed=()
  main=$(xd_main)
  command -v certbot >/dev/null 2>&1 || apt-get install -y certbot >/dev/null 2>&1
  [[ -x /usr/sbin/cert-deploy ]] && /usr/sbin/cert-deploy --hooks >/dev/null 2>&1
  if ! { systemctl is-active --quiet haproxy && systemctl is-active --quiet nginx \
         && grep -qs 'is_acme req.payload(0,0)' /etc/haproxy/haproxy.cfg; }; then
    err "HAProxy and nginx must be running (they answer Let's Encrypt's check); nothing added."
    return 1
  fi
  mkdir -p "${XD_WEBROOT}/.well-known/acme-challenge"
  for d in "$@"; do
    d="${d,,}"; d="${d//[[:space:]]/}"
    [[ -z "$d" ]] && continue
    if ! valid_domain "$d"; then warn "Not a domain name, skipped: ${d:0:60}"; continue; fi
    if [[ "$d" == "$main" ]]; then info "${d} is this server's own domain."; continue; fi
    if xd_has "$d" && [[ -s "${XD_DIR}/${d}.pem" ]]; then info "${d} is already an extra domain."; continue; fi
    xd_dns "$d" || { failed+=("$d"); continue; }
    info "Requesting a certificate for ${d} ..."
    if certbot certonly --webroot -w "$XD_WEBROOT" --cert-name "$d" -d "$d" --preferred-challenges http \
         --agree-tos --email "admin@${main:-$d}" --non-interactive --keep-until-expiring >>"$XD_LOG" 2>&1 \
       && xd_install "$d"; then
      rm -f "${AS_ETC}/cert/.${d}.pem.prev"
      xd_webroot_renewal "$d"
      xd_has "$d" || printf '%s\n' "$d" >>"$XD_LIST"
      chmod 600 "$XD_LIST" 2>/dev/null
      ok "${d} added."
      added=$(( added + 1 ))
    else
      failed+=("$d")
      warn "No certificate for ${d} (see ${XD_LOG}): check that it points to this server."
    fi
  done
  if (( added > 0 )); then
    xd_haproxy && ok "HAProxy serves ${added} new extra domain(s)." \
      || err "HAProxy did not take the new certificate(s): systemctl status haproxy"
  fi
  (( ${#failed[@]} == 0 )) || { warn "Not added: ${failed[*]}"; return 1; }
  return 0
}

# xd_remove D: off the list and out of HAProxy first, then its file and
# its certbot lineage. The lineage of this server's own domain (an extra
# domain that later became the main one) is never deleted: HAProxy's
# certificate renews from it.
xd_remove() {
  local d="${1,,}" tmp
  valid_domain "$d" || { err "Not a domain name."; return 1; }
  xd_has "$d" || [[ -e "${XD_DIR}/${d}.pem" ]] || { err "${d} is not an extra domain."; return 1; }
  if [[ -f "$XD_LIST" ]]; then
    tmp=$(mktemp "${XD_LIST}.XXXXXX") || return 1
    grep -vxF -- "$d" "$XD_LIST" >"$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$XD_LIST"
  fi
  xd_haproxy || err "HAProxy was not reloaded: systemctl reload haproxy"
  rm -f "${XD_DIR}/${d}.pem" "${AS_ETC}/cert/.${d}.pem.prev"
  if [[ "$d" == "$(xd_main)" ]]; then
    info "${d} is this server's own domain: its certificate stays."
  elif [[ -d "/etc/letsencrypt/live/${d}" ]] \
       && ! certbot delete --cert-name "$d" --non-interactive >/dev/null 2>&1; then
    warn "Its certificate could not be deleted now (certbot busy?): certbot delete --cert-name ${d}"
  fi
  ok "${d} removed."
}

# certbot renewed D's lineage (cert-deploy passes it on): installed only
# for a domain still on the list.
xd_deploy() {
  local d="$1"
  xd_has "$d" || { echo "extra-domain: ${d} is not an extra domain; left as is" >&2; return 0; }
  [[ "$d" == "$(xd_main)" ]] && return 0
  xd_install "$d" || return 1
  if ! haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then
    xd_rollback "$d"
    err "HAProxy refuses the renewed certificate of ${d}; the previous one was put back."
    return 1
  fi
  rm -f "${AS_ETC}/cert/.${d}.pem.prev"
  # From certbot's deploy hook: several may renew in one run, so the post
  # hook reloads once (cert-deploy --hooks); by hand: reload now.
  if [[ -n "${RENEWED_LINEAGE:-}" ]]; then
    mkdir -p /run/vpnauto && : >/run/vpnauto/haproxy-reload
  elif systemctl is-active --quiet haproxy; then
    systemctl reload haproxy || return 2
  fi
  ok "Renewed certificate for ${d} installed."
}

xd_screen() {
  local d end n line
  menu_depth_guard || { echo " Menu running without a terminal. Exiting."; exit 0; }
  pt_locale
  while true; do
    pt_mscreen "EXTRA DOMAINS"
    echo " Domains of other servers whose customers now use this one"
    echo " (point each one's DNS here first). This server: $(get_domain)"
    echo ""
    n=0
    while IFS= read -r d; do
      n=$(( n + 1 ))
      end=$(openssl x509 -noout -enddate -in "${XD_DIR}/${d}.pem" 2>/dev/null | cut -d= -f2)
      if [[ -n "$end" ]]; then end="certificate until $(date -d "$end" '+%d %b %Y' 2>/dev/null)"
      else end="no certificate"; fi
      printf '   %2s. %-40s %s\n' "$n" "$d" "$end"
    done < <(xd_list)
    (( n == 0 )) && echo "   (none)"
    echo ""
    pt_line
    pt_bopt 1 "Add Domains"
    pt_bopt 2 "Remove Domain"
    pt_bopt 3 "Back to Menu"
    pt_bopt x "Exit"
    pt_line
    echo ""
    pt_choice 3
    case "$REPLY_OPT" in
      1)
        echo ""
        echo " One domain per line (several may be pasted); an empty line ends."
        local -a add=()
        while IFS= read -r -p " Domain: " line && [[ -n "${line//[[:space:]]/}" ]]; do
          read -ra parts <<<"$line"; add+=("${parts[@]}")
        done
        (( ${#add[@]} > 0 )) && xd_add "${add[@]}"
        pt_enter ;;
      2)
        echo ""
        pt_ask " Domain to remove: " line
        line="${line//[[:space:]]/}"
        [[ -n "$line" ]] && xd_remove "$line"
        pt_enter ;;
      3) pt_back menu-features ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

case "${1:-}" in
  list)   xd_list ;;
  add)    shift; (( $# > 0 )) || { err "Usage: extra-domain add DOMAIN..."; exit 1; }; xd_add "$@" ;;
  remove) [[ -n "${2:-}" ]] || { err "Usage: extra-domain remove DOMAIN"; exit 1; }; xd_remove "$2" ;;
  deploy) [[ -n "${2:-}" ]] || exit 1; xd_deploy "$2" ;;
  "")     pt_menu_start; xd_screen ;;
  *)      err "Usage: extra-domain [list | add DOMAIN... | remove DOMAIN]"; exit 1 ;;
esac
