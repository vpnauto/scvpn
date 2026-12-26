#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: System Uninstaller for vpnauto
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# clear(1) complains "TERM environment variable not set." without a terminal.
[[ -t 1 ]] && clear 2>/dev/null
echo ""
echo -e "\e[0;41;36m                 vpnauto - UNINSTALLER                       \e[0m"
echo ""

if [[ $EUID -ne 0 ]]; then
    echo -e "\e[31mError: must be run as root.\e[0m"
    exit 1
fi

# The uninstaller stops Dropbear, HAProxy and the WS engine and removes the
# extra sshd ports. Run from a session on one of those, it would cut its own
# connection half-way, or leave the admin unable to log back in.
_session_port="${SSH_CONNECTION##* }"
case "$_session_port" in
    ""|22) ;;
    *)
        echo -e "\e[31mYou are connected on port ${_session_port}, which this uninstaller stops or removes.\e[0m"
        echo "Log in on port 22 (or the provider's console) and run it from there."
        exit 1 ;;
esac

echo -e "\e[31mWARNING: This removes ALL vpnauto configs, accounts, and database!\e[0m"
read -rp "Type 'yes' to proceed: " confirm
if [[ "$confirm" != "yes" ]]; then
    echo "Uninstallation cancelled."
    exit 0
fi

echo "[1/8] Stopping and disabling services..."
# ZiVPN: its setup removes its server, unit, firewall table and system
# user (while its command is here); old-proto-cleanup the same for
# NoobzVPN, Hysteria2, L2TP and WireGuard (taken out 2026-12-09) where a
# server still has them.
[[ -x /usr/sbin/zivpn-setup ]] && /usr/sbin/zivpn-setup uninstall --purge >/dev/null 2>&1
[[ -x /usr/sbin/old-proto-cleanup ]] && /usr/sbin/old-proto-cleanup >/dev/null 2>&1
rm -rf /var/lib/vpnauto-udpauth /etc/sysctl.d/90-vpnauto-udp.conf
SERVICES=(
    haproxy nginx dropbear ssh-ws slowdns badvpn@7100 badvpn@7200 badvpn@7300
    badvpn@7400 badvpn@7500 badvpn@7600 vpnauto-ohp
    udp-custom udp-custom-reauth.timer squid xray@vmess xray@vless xray@trojan vpnauto-ovpn-net
    autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer clean.timer
    ssh-guard.timer vpnauto-autoreboot.timer vpnauto-bot-notif.timer vpnauto-bot-notif.service
    vpnauto-autoupdate.timer vpnauto-autoupdate.service vpnauto-security.service vpnauto-post-update.service
    vpnauto-api.service vpnauto-api.socket vpnauto-api-exec.socket
    openvpn-server@server-tcp-1194
    openvpn-server@server-udp-25000
)
for svc in "${SERVICES[@]}"; do
    systemctl stop "$svc" 2>/dev/null
    systemctl disable "$svc" 2>/dev/null
done

echo "[2/8] Removing systemd unit files..."
rm -f /etc/systemd/system/ssh-ws.service
rm -f /etc/systemd/system/slowdns.service /etc/systemd/system/slowdns.service.prev
rm -f /etc/systemd/system/badvpn@.service
rm -f /etc/systemd/system/udp-custom.service /etc/systemd/system/udp-custom-reauth.{service,timer}
# net-guard's egress limits for Dropbear, UDP Custom, UDPGW and the WS engine.
rm -f /etc/systemd/system/{udp-custom,dropbear,badvpn@,ssh-ws}.service.d/90-vpnauto-egress.conf
rmdir /etc/systemd/system/{udp-custom,dropbear,badvpn@,ssh-ws}.service.d 2>/dev/null
# limit-ip-ssh's session records.
rm -rf /run/vpnauto
# udp-custom's own iptables rules (every UDP port of eth0 to :36712, and
# accept udp/36712).
for t in iptables ip6tables; do
  command -v "$t" >/dev/null 2>&1 || continue
  { "$t" -w -t nat -S PREROUTING 2>/dev/null | grep -- '--to-destination :36712$' | sed 's/^-A /-t nat -D /'
    "$t" -w -S INPUT 2>/dev/null | grep -- '^-A INPUT -p udp -m udp --dport 36712 -j ACCEPT$' | sed 's/^-A /-D /'
  } | while read -r r; do
        # shellcheck disable=SC2086 # one rule, split into its arguments
        "$t" -w $r 2>/dev/null
      done
done
rm -f /etc/systemd/system/xray@.service
rm -f /etc/systemd/system/vpnauto-autoreboot.timer /etc/systemd/system/vpnauto-autoreboot.service
# Setup BOT's report timer and Auto Update (FEATURES 20).
rm -f /etc/systemd/system/vpnauto-bot-notif.timer /etc/systemd/system/vpnauto-bot-notif.service \
      /etc/systemd/system/vpnauto-autoupdate.timer /etc/systemd/system/vpnauto-autoupdate.service \
      /var/lib/systemd/timers/stamp-vpnauto-autoupdate.timer
# Security SYN ETC (FEATURES 16): its table, drop-ins and sysctl values;
# "menu-hardening --off" also puts the earlier sysctl values back.
if [[ -x /usr/sbin/menu-hardening ]]; then
  /usr/sbin/menu-hardening --off >/dev/null 2>&1
fi
nft delete table inet vpnauto_security 2>/dev/null
rm -f /etc/systemd/system/vpnauto-security.service /etc/systemd/system/nftables.service.d/vpnauto-security.conf \
      /etc/sysctl.d/90-vpnauto-security.conf
rm -f /etc/systemd/system/vpnauto-ohp.service
rm -rf /usr/lib/vpnauto-ohp
rm -f /etc/ssh/sshd_config.d/90-vpnauto-guard.conf
[[ "$(readlink /etc/systemd/system/sshd-unix-local.socket 2>/dev/null)" == /dev/null ]] \
    && systemctl unmask sshd-unix-local.socket >/dev/null 2>&1
rm -f /etc/systemd/system/vpnauto-ovpn-net.service \
      /etc/systemd/system/nftables.service.d/vpnauto-ovpn-net.conf
rm -f /etc/sysctl.d/90-vpnauto-conntrack.conf /etc/sysctl.d/90-vpnauto-panic.conf /etc/modules-load.d/vpnauto-conntrack.conf \
      /etc/modprobe.d/vpnauto-conntrack.conf
rm -f /etc/systemd/system/vpnauto-api.socket /etc/systemd/system/vpnauto-api.service \
      /etc/systemd/system/vpnauto-api-exec.socket /etc/systemd/system/vpnauto-api-exec@.service
rm -f /etc/systemd/system/dropbear.service
rm -f /etc/systemd/system/autoexpire.timer   /etc/systemd/system/autoexpire.service
rm -f /etc/systemd/system/limit-ip-ssh.timer /etc/systemd/system/limit-ip-ssh.service
rm -f /etc/systemd/system/backup.timer       /etc/systemd/system/backup.service
rm -f /etc/systemd/system/fixlog.timer       /etc/systemd/system/fixlog.service
rm -f /etc/systemd/system/clean.timer        /etc/systemd/system/clean.service
# fixlog --install: quiet drop-ins and the journal's caps (journald keeps
# running with its defaults after the restart below).
rm -rf /etc/systemd/system/autoexpire.service.d /etc/systemd/system/limit-ip-ssh.service.d \
       /etc/systemd/system/backup.service.d
if [[ -f /etc/systemd/journald.conf.d/90-vpnauto.conf ]]; then
  rm -f /etc/systemd/journald.conf.d/90-vpnauto.conf
  systemctl restart systemd-journald 2>/dev/null
fi
rm -f /etc/systemd/system/ssh-guard.timer    /etc/systemd/system/ssh-guard.service
# tmpfiles entry that re-creates /run/sshd on every boot: only the one
# install.sh wrote (it writes none when the system has one), never an
# admin's own file of that name.
[[ "$(cat /etc/tmpfiles.d/sshd.conf 2>/dev/null)" == "d /run/sshd 0755 root root -" ]] \
    && rm -f /etc/tmpfiles.d/sshd.conf
systemctl daemon-reload

# The panel's own files only: never one a Debian package owns.
NEW=/usr/sbin/vpnauto
rm_ours() {
    local f
    for f in "$@"; do
        [[ -e "$f" || -L "$f" ]] || continue
        dpkg -S "$f" >/dev/null 2>&1 && continue
        rm -rf -- "$f"
    done
}

echo "[3/8] Removing binaries and runtime files..."
rm_ours /usr/sbin/ssh-ws /usr/sbin/ssh-ws.prev /usr/sbin/ssh-ws.go /usr/sbin/ssh-ws.wild \
        /usr/sbin/dnstt-server /usr/sbin/dnstt-server.prev
# Rescue guard installed by install.sh (restores sshd_config if ssh dies).
rm_ours /usr/sbin/ssh-guard
# RuntimeDirectory drop-in for sshd: leaving it behind keeps /run/sshd managed
# by a file this project no longer owns.
rm -f /etc/systemd/system/ssh.service.d/10-run-sshd.conf 2>/dev/null
rmdir /etc/systemd/system/ssh.service.d 2>/dev/null || true
# Banner and the extra Port lines this script appended to sshd_config. Only
# the exact values below are removed; port 22 and everything else the
# provider set stays untouched. Config is validated before the restart, and
# the known-good copy is restored if the edit somehow breaks it.
if [[ -f /etc/ssh/sshd_config ]]; then
    cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.uninstall-bak 2>/dev/null
    sed -i '/^Banner[[:space:]]\+\/etc\/issue\.net[[:space:]]*$/d' /etc/ssh/sshd_config
    for _p in 2222 3303 222 2269 777 444 555 999 1000; do
        sed -i "/^Port[[:space:]]\+${_p}[[:space:]]*$/d" /etc/ssh/sshd_config
    done
    # /etc/issue.net is only removed when it still holds our own text: the
    # first-run banner or the one the Dropbear step writes.
    if [[ -f /etc/issue.net ]] && grep -qE "vpnauto|TERHUBUNG KE SERVER" /etc/issue.net; then
        rm -f /etc/issue.net
        # base-files owns it: put its own text back.
        apt-get install -y --reinstall -o Dpkg::Options::=--force-confmiss base-files >/dev/null 2>&1
    fi
    mkdir -p /run/sshd 2>/dev/null
    if command -v sshd >/dev/null 2>&1 && ! sshd -t >/dev/null 2>&1; then
        echo "  sshd_config no longer validates; restoring it untouched."
        cp -f /etc/ssh/sshd_config.uninstall-bak /etc/ssh/sshd_config
    fi
    rm -f /etc/ssh/sshd_config.uninstall-bak
    systemctl daemon-reload
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
    echo "  sshd_config cleaned (Banner + extra ports), port 22 kept."
    # The installer also turned on root and password logins. Turning them off
    # here could lock out an admin who has no key, so it is left to them.
    if [[ -f /etc/ssh/sshd_config.d/00-vpnauto.conf ]]; then
        echo "  /etc/ssh/sshd_config.d/00-vpnauto.conf keeps password login on;"
        echo "  delete it (then: systemctl reload ssh) to go back to the image's setting."
    fi
    if [[ -f /etc/ssh/sshd_config.vpnauto.bak ]]; then
        echo "  Root/password login is still allowed. Your pre-install settings:"
        grep -E '^[[:space:]]*#?[[:space:]]*(PermitRootLogin|PasswordAuthentication)[[:space:]]' \
            /etc/ssh/sshd_config.vpnauto.bak | sed 's/^/      /'
        echo "  (full copy: /etc/ssh/sshd_config.vpnauto.bak)"
    fi
fi
rm -rf "${NEW:?}/slowdns"
rm -rf /etc/badvpn
# UDP Custom (udp-custom-setup): binary, config.
rm -rf "${NEW:?}/udp"
# Xray (xray-setup): binary, geo files, config, logs and its system user.
rm_ours /usr/bin/xray /usr/bin/geoip.dat /usr/bin/geosite.dat
rm -rf /etc/default/xray /var/log/xray
rm -f /etc/logrotate.d/xray
getent passwd xray >/dev/null && userdel xray 2>/dev/null
nft delete table inet vpnauto_ovpn 2>/dev/null
# Website API (api-setup): server, Swagger UI and token.
rm -rf /usr/lib/vpnauto-api /usr/share/vpnauto-api /etc/vpnauto-api
getent passwd vpnauto-api >/dev/null && userdel vpnauto-api 2>/dev/null
rm -f /var/log/ssh-ws.log
rm -f /etc/rsyslog.d/00-vpnauto-secure.conf
systemctl restart rsyslog 2>/dev/null

# net-guard undoes the "vpnauto-dns" accept rules it added outside its own
# table (ufw, firewalld, iptables, nftables) while its command is still here.
[[ -x /usr/sbin/net-guard ]] && /usr/sbin/net-guard uninstall >/dev/null 2>&1

echo "[4/8] Removing management scripts and libraries..."
rm -rf "${NEW:?}/lib"
for cmd in menu menu-ssh menu-system menu-dropbear menu-host menu-slowdns menu-update \
    menu-banner menu-hardening menu-xray menu-features menu-services menu-routing \
    add-ssh trial-ssh delete-ssh renew-ssh recovery-ssh cek-ssh config-ssh list-ssh limit-ip-ssh xp-ssh \
    clean backup restore fixlog change-domain status set-telegram uninstall \
    cert-deploy expire-all net-guard squid-rules haproxy-cfg \
    xray-setup xray-sync xp-xray limit-ip-xray quota-xray api-setup api-exec \
    udpgw-setup sys-tune ovpn-net ssh-guard ohp-setup ovpn-profiles udp-custom-setup \
    slowdns-setup bot-notify menu-proto xp-proto vpnauto-udpauth \
    menu-limitspeed menu-infoserver menu-noobz \
    zivpn-setup old-proto-cleanup extra-domain; do
    rm_ours "/usr/sbin/$cmd"
done

echo "[5/8] Removing SSH system users created by the script..."
_db="$NEW/vpnauto.db"
if [[ -f "$_db" ]] && command -v sqlite3 >/dev/null 2>&1; then
    mapfile -t _ssh_users < <(sqlite3 "$_db" \
        "SELECT username FROM accounts WHERE protocol='ssh';" 2>/dev/null | sort -u)
    # Only customer users, the check acc_is_customer_user (lib/account.sh)
    # makes: uid 1000-59999 and a nologin shell. A row named after a real
    # login (left by restore when the name was taken, or reused by the admin
    # after the customer was deleted) is never killed or deleted.
    for u in "${_ssh_users[@]}"; do
        [[ -z "$u" ]] && continue
        _ent=$(getent passwd "$u") || continue
        IFS=: read -r _name _ _uid _ _ _ _shell <<<"$_ent"
        [[ "$_name" == "$u" && "$_uid" =~ ^[0-9]{1,9}$ ]] || continue
        (( _uid >= 1000 && _uid < 60000 )) || continue
        [[ "$_shell" == */nologin || "$_shell" == */false ]] || continue
        pkill -KILL -u "$u" 2>/dev/null
        userdel --force "$u" >/dev/null 2>&1 && echo "  - removed user: $u"
    done
fi

echo "[6/8] Removing configs, database, and directories..."
# Read before the panel's folder goes: was systemd-resolved in use before install?
_resolved_was=$(cat "$NEW/resolved-was-enabled" 2>/dev/null)
# And the resolv.conf from before it (installs since 2026-12-08 keep one).
_resolv_orig=$(mktemp -d)
cp -P "$NEW/resolv.conf.orig" "$_resolv_orig/" 2>/dev/null
# Older encrypted backups (until 2026-12-08) open only with this server's backup password: it
# is kept in /root/vpnauto-backups (root only), so after a reinstall
# restore opens them without asking (it tries the passwords kept there).
if [[ -s "$NEW/backup.pass" ]] && install -d -m 700 /root/vpnauto-backups; then
    install -m 600 "$NEW/backup.pass" "/root/vpnauto-backups/backup.pass.$(date +%Y%m%d-%H%M%S)" \
        && echo "  - backup password kept in /root/vpnauto-backups/ (opens the Telegram backups)"
fi
# Extra domains' certificates (FEATURES 10): certbot would go on trying to
# renew them twice a day, for names that no longer point here.
if [[ -s "$NEW/extra-domains" ]] && command -v certbot >/dev/null 2>&1; then
    while IFS= read -r _xd; do
        [[ "$_xd" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ && -d "/etc/letsencrypt/live/${_xd}" ]] || continue
        [[ "$_xd" == "$(cat "$NEW/domain" 2>/dev/null)" ]] && continue
        certbot delete --cert-name "$_xd" --non-interactive >/dev/null 2>&1 \
            && echo "  - certificate of extra domain ${_xd} deleted"
    done <"$NEW/extra-domains"
fi
rm -rf "${NEW:?}"
rm -f  /etc/nginx/vpnauto.conf
if [[ -f /etc/nginx/nginx.conf ]] && grep -q "vpnauto.conf" /etc/nginx/nginx.conf; then
    # Debian has no .rpmsave: put back the copy the installer saved, if it is
    # the packaged one, otherwise let dpkg write the stock file again.
    if [[ -f /etc/nginx/nginx.conf.orig ]] && ! grep -q "vpnauto.conf" /etc/nginx/nginx.conf.orig; then
        mv -f /etc/nginx/nginx.conf.orig /etc/nginx/nginx.conf
    else
        rm -f /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
        apt-get install -y --reinstall -o Dpkg::Options::=--force-confmiss nginx-common >/dev/null 2>&1
    fi
fi
rm -f  /etc/haproxy/haproxy.cfg
rm -f  /etc/haproxy/haproxy.pem
# The haproxy package owns haproxy.cfg: its stock file comes back.
if dpkg -s haproxy >/dev/null 2>&1; then
    apt-get install -y --reinstall -o Dpkg::Options::=--force-confmiss haproxy >/dev/null 2>&1
    systemctl disable --now haproxy >/dev/null 2>&1
fi
# The Dropbear the installer built from source (no package owns it).
rm_ours /usr/sbin/dropbear /usr/bin/dbclient /usr/bin/dropbearkey /usr/bin/dropbearconvert
# Only the host keys the installer generated: /etc/dropbear/initramfs belongs
# to dropbear-initramfs (remote unlock of an encrypted disk at boot).
rm -f /etc/dropbear/dropbear_{rsa,dss,ecdsa,ed25519}_host_key /etc/dropbear/localoptions.h
rmdir /etc/dropbear 2>/dev/null
# Only what the installer put under /etc/openvpn: the package's own files and
# any configs of the admin's stay.
rm -rf /etc/openvpn/easy-rsa
rm -f  /etc/openvpn/server/{ca.crt,dh.pem,server.crt,server.key,ta.key} \
       /etc/openvpn/server/server-tcp-1194.conf /etc/openvpn/server/server-udp-25000.conf \
       /etc/openvpn/server/openvpn-status-tcp.log /etc/openvpn/server/openvpn-status-udp.log
rm -f  /etc/pam.d/openvpn
rm -rf /var/www/html/vpnauto
# Settings the installer changed system-wide.
rm -f /etc/sysctl.d/99-vpnauto.conf /etc/sysctl.d/99-vpnauto-swap.conf
sysctl --system >/dev/null 2>&1
# Ookla's apt source, which install.sh added for speedtest (packagecloud's
# script): left behind, every "apt-get update" kept asking a third-party
# repository. Only packagecloud's own file for it; the speedtest package
# itself stays (apt-get purge speedtest removes it).
_ookla=/etc/apt/sources.list.d/ookla_speedtest-cli.list
if [[ -f "$_ookla" ]] && grep -q 'packagecloud.io/ookla/speedtest-cli' "$_ookla"; then
    rm -f "$_ookla" /etc/apt/keyrings/ookla_speedtest-cli-archive-keyring.gpg
    echo "  - Ookla speedtest apt source removed"
fi
if [[ -f /etc/NetworkManager/conf.d/90-dns-none.conf ]]; then
    rm -f /etc/NetworkManager/conf.d/90-dns-none.conf
    systemctl restart NetworkManager >/dev/null 2>&1
fi
if [[ "$_resolved_was" == enabled ]] && systemctl cat systemd-resolved >/dev/null 2>&1; then
    systemctl enable --now systemd-resolved >/dev/null 2>&1
    if systemctl is-active --quiet systemd-resolved && [[ -e /run/systemd/resolve/stub-resolv.conf ]]; then
        ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
        echo "  systemd-resolved re-enabled (it was in use before the install)."
    fi
fi
# The installer's static resolvers: resolv.conf.head is removed only when
# it still holds exactly what install wrote, and resolv.conf goes back to
# the one from before the install unless resolved took over above (a link
# whose target is gone is not put back: DNS would stop).
if [[ "$(cat /etc/resolv.conf.head 2>/dev/null)" == $'nameserver 8.8.8.8\nnameserver 1.1.1.1' ]]; then
    rm -f /etc/resolv.conf.head
fi
_ro="$_resolv_orig/resolv.conf.orig"
if [[ ! -L /etc/resolv.conf ]] && { [[ -L "$_ro" && -e "$_ro" ]] || [[ -f "$_ro" && ! -L "$_ro" && -s "$_ro" ]]; }; then
    chattr -i /etc/resolv.conf 2>/dev/null
    cp -P --remove-destination "$_ro" /etc/resolv.conf && echo "  /etc/resolv.conf put back as it was before the install."
fi
rm -rf "$_resolv_orig"

echo "[7/8] Restoring the login profile..."
# Put back the stock Debian login profile. Emptying the file would stop SSH
# logins from loading ~/.bashrc, and with it PATH and aliases.
if [[ -f /root/.profile ]] && grep -q "menu" /root/.profile; then
    cat >/root/.profile <<'PROFILE_EOF'
# ~/.profile: executed by Bourne-compatible login shells.

if [ "$BASH" ]; then
  if [ -f ~/.bashrc ]; then
    . ~/.bashrc
  fi
fi

mesg n 2> /dev/null || true
PROFILE_EOF
fi

if [[ -f /swapfile ]]; then
    read -rp "Remove /swapfile too? (y/N): " rmswap
    if [[ "$rmswap" =~ ^[Yy]$ ]]; then
        swapoff /swapfile 2>/dev/null
        sed -i '\#^/swapfile[[:space:]]#d' /etc/fstab 2>/dev/null
        rm -f /swapfile
        echo "  Swap removed."
    fi
fi

echo "[7b/8] Removing hardening files (fail2ban jail, squid auth)..."
# Only the files this project created; fail2ban itself and its other jails are
# left alone in case the host uses them for something else.
rm -f /etc/fail2ban/jail.d/vpnauto-sshd.conf 2>/dev/null
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl restart fail2ban >/dev/null 2>&1
fi
rm -f /etc/squid/passwd 2>/dev/null
if [[ -f /etc/squid/conf.d/vpnauto.conf ]]; then
    # Squid was stopped and disabled in step 1: restarting it here started it
    # again, as a proxy nobody manages any more.
    rm -f /etc/squid/conf.d/vpnauto.conf
fi

echo "[8/8] Removing the panel's firewall rules..."
# Only the panel's own table and service; the rest of the system firewall is
# left alone. Nothing is re-applied.
systemctl disable --now net-guard-boot.timer 2>/dev/null
systemctl disable --now net-guard.service 2>/dev/null
nft delete table inet vpnauto_guard 2>/dev/null
rm -f /etc/systemd/system/net-guard.service /etc/systemd/system/nftables.service.d/vpnauto-net-guard.conf \
      /etc/systemd/system/net-guard-boot.service /etc/systemd/system/net-guard-boot.timer
rmdir /etc/systemd/system/nftables.service.d 2>/dev/null
systemctl daemon-reload 2>/dev/null
# nftables.service is NOT stopped: its ExecStop flushes the whole ruleset,
# fail2ban's and the provider's rules included.
rm -f /etc/letsencrypt/renewal-hooks/{deploy,pre,post}/vpnauto.sh 2>/dev/null
echo "  done (firewall left as your provider set it)."

echo ""
echo -e "\e[0;42;30m              UNINSTALLATION COMPLETE                       \e[0m"
echo ""

[[ -f /usr/sbin/uninstall ]] && rm_ours /usr/sbin/uninstall
# Not a file of a git checkout (./uninstall.sh run from the repo): deleting
# it there left the checkout dirty, and menu-update refuses a dirty one.
self=$(readlink -f -- "$0" 2>/dev/null)
if [[ -n "$self" && -f "$self" ]] && ! git -C "$(dirname "$self")" rev-parse --git-dir >/dev/null 2>&1; then
  rm -f -- "$self" 2>/dev/null
fi
exit 0
