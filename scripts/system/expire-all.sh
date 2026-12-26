#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Per-minute account pass, invoked by the autoexpire.timer
#              systemd unit: SSH expiry, then Xray expiry, Limit IP and
#              quota.
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
xp-ssh
# Each exits at once on a server without Xray.
[[ -x /usr/sbin/xp-xray ]] && xp-xray
[[ -x /usr/sbin/limit-ip-xray ]] && limit-ip-xray
[[ -x /usr/sbin/quota-xray ]] && quota-xray
[[ -x /usr/sbin/xp-proto ]] && xp-proto
# limit_ip/<protocol>/<user>, from the database (see db_limit_ip_files).
( . /usr/sbin/vpnauto/lib/db.sh && db_limit_ip_files ) >/dev/null 2>&1
# A version installed by an older menu-update did not get the steps a new
# version needs besides its files (menu-update --post-update): run them
# once, as their own unit, not inside this minute job.
# After a run whose steps failed (.post-update.tries), the next waits 30
# minutes.
tries=/usr/sbin/vpnauto/.post-update.tries
if [[ -s /usr/sbin/vpnauto/.commit && -x /usr/sbin/menu-update ]] \
   && ! cmp -s /usr/sbin/vpnauto/.commit /usr/sbin/vpnauto/.post-update \
   && { [[ ! -f "$tries" ]] || (( $(date +%s) - $(stat -c %Y "$tries" 2>/dev/null || echo 0) >= 1800 )); } \
   && ! systemctl is-active --quiet vpnauto-post-update.service; then
  systemd-run --quiet --no-block --collect --unit=vpnauto-post-update \
    /usr/sbin/menu-update --post-update --if-needed
fi
exit 0
