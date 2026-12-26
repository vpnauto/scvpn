#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Set Auto Update (FEATURES 20) and the self-update from
#              GitHub (management scripts only)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/common.sh
require_root

# Repository the update is pulled from (this fork).
UREPO_OWNER="vpnauto"
UREPO_NAME="scvpn"
UREPO_BRANCH="main"
UTARBALL="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/refs/heads/${UREPO_BRANCH}.tar.gz"
# Local git checkouts deploy before the GitHub tarball.
UREPO_CHECKOUTS=(/root/"${UREPO_NAME}" /opt/"${UREPO_NAME}" /root/script-v1 /opt/script-v1)
# ^ the last two are the name this repository had before the rename
# (script-v1 -> scvpn, 2026-12-11): a server installed back then
# keeps updating from its existing checkout.

last_commit_file() { cat /usr/sbin/vpnauto/.commit 2>/dev/null || echo "unknown"; }

repo_latest_commit() {
  local sha
  # 1) git ls-remote: no API rate limit, always current.
  sha=$(timeout 20 git ls-remote "https://github.com/${UREPO_OWNER}/${UREPO_NAME}.git" "refs/heads/${UREPO_BRANCH}" 2>/dev/null | awk '{print $1}' | head -1)
  if [[ -n "$sha" ]]; then echo "$sha"; return 0; fi
  # 2) GitHub API fallback (may be rate limited).
  curl -fsSL --max-time 15 \
    "https://api.github.com/repos/${UREPO_OWNER}/${UREPO_NAME}/commits/${UREPO_BRANCH}" 2>/dev/null \
    | grep -m1 '"sha"' | sed -E 's/.*"sha": *"([0-9a-f]+)".*/\1/'
}

# Deploy management scripts/libraries from a source directory.
# Mirrors the logic in install.sh so both stay in sync.
# $2 is the commit being deployed; it is what /usr/sbin/vpnauto/.commit records.
# Returns non-zero if any file failed to install; .commit is then left alone,
# since it would name a revision that is not (fully) deployed.
# One file, replaced by a rename: the minute jobs and the API source these
# files at any moment, and "install" alone rewrites the target in place, so
# they could read half a library.
put_file() {  # MODE SRC DEST
  local tmp="${3}.new.$$"
  if install -m "$1" "$2" "$tmp" && mv -f "$tmp" "$3"; then return 0; fi
  rm -f "$tmp"; err "Could not install $3"; return 1
}

# A command name that a Debian package already uses in /usr/sbin is never
# overwritten (none does today; this keeps it that way).
pkg_owned() { dpkg -S "$1" >/dev/null 2>&1; }

deploy_from_dir() {
  local srcdir="$1" sha="${2:-}" failed=0 file name dest
  [[ -d "$srcdir/scripts/lib" ]] || { err "Invalid source package (no scripts/lib)."; return 1; }


  mkdir -p /usr/sbin/vpnauto/lib
  # Two phases: every file is written next to its target first (.new.PID),
  # and only when all of them were written are they renamed into place.
  # Before, a failure half-way (disk full) left new libraries with old
  # commands, and nothing marked the update to be retried.
  local -a modes=() srcs=() dests=()
  for file in "$srcdir/scripts/lib/"*.sh; do
    modes+=(0644); srcs+=("$file"); dests+=("/usr/sbin/vpnauto/lib/$(basename "$file")")
  done

  # Not a pipe: a "while" at the end of a pipe runs in a subshell, and its
  # failures never reached the caller.
  while IFS= read -r file; do
    name=$(basename "$file" .sh)
    [[ "$name" == menu ]] && continue
    dest="/usr/sbin/$name"
    if [[ -e "$dest" ]] && pkg_owned "$dest"; then
      warn "Not installing ${dest}: a system package owns that file."; continue
    fi
    modes+=(0755); srcs+=("$file"); dests+=("$dest")
  done < <(find "$srcdir/scripts" -type f -name '*.sh' ! -path '*/lib/*')

  if [[ -f "$srcdir/scripts/menu/menu.sh" ]]; then
    modes+=(0755); srcs+=("$srcdir/scripts/menu/menu.sh"); dests+=(/usr/sbin/menu)
  fi
  if [[ -f "$srcdir/uninstall.sh" ]]; then
    modes+=(0755); srcs+=("$srcdir/uninstall.sh"); dests+=(/usr/sbin/uninstall)
  fi

  local i
  for i in "${!dests[@]}"; do
    if ! install -m "${modes[$i]}" "${srcs[$i]}" "${dests[$i]}.new.$$"; then
      err "Could not write ${dests[$i]}"; failed=1; break
    fi
  done
  if (( failed )); then
    for i in "${!dests[@]}"; do rm -f "${dests[$i]}.new.$$"; done
    err "Nothing was installed (see above); /usr/sbin/vpnauto/.commit was not updated."
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] update to ${sha:-unknown} FAILED (nothing installed)" >> /usr/sbin/vpnauto/.update.log 2>/dev/null
    return 1
  fi
  # Libraries first (the commands source them), then the commands.
  for i in "${!dests[@]}"; do
    mv -f "${dests[$i]}.new.$$" "${dests[$i]}" || { err "Could not install ${dests[$i]}"; failed=1; }
  done
  if (( failed )); then
    err "Some files could not be installed (see above); /usr/sbin/vpnauto/.commit was not updated."
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] update to ${sha:-unknown} FAILED part-way" >> /usr/sbin/vpnauto/.update.log 2>/dev/null
    return 1
  fi

  # Record the revision that was actually deployed, not whatever GitHub's
  # tip is now: the two differ for a local checkout that is ahead, or when
  # the branch moves during the download.
  if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "$sha" > /usr/sbin/vpnauto/.commit
  else
    warn "Could not tell which commit was deployed; /usr/sbin/vpnauto/.commit left unchanged."
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] updated to ${sha:-unknown} from ${UREPO_OWNER}/${UREPO_NAME}" >> /usr/sbin/vpnauto/.update.log 2>/dev/null
  return 0
}

# One line for the terminal (or the journal, under expire-all) and the
# same line in the update log.
post_log() {
  info "$1"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] post-update: $1" >> /usr/sbin/vpnauto/.update.log 2>/dev/null
}

# What a new version needs besides its files; every step is safe to run
# again and keeps customers connected (Xray restarts only when its config
# changed). Run as "menu-update --post-update" by do_update, and by
# expire-all once for a version installed by an older menu-update (which
# did not know these steps). Records the commit it ran for.
# A step that failed: warned about, and .post-update is not written, so
# expire-all runs post-update again (every 30 minutes, 5 tries). Before,
# .post-update was written whatever failed, and nothing retried the step.
PU_FAIL=0
PU_TRIES=/usr/sbin/vpnauto/.post-update.tries
pu_fail() { warn "$1"; PU_FAIL=1; }
# A component the operator removed ("<setup> uninstall" writes
# /usr/sbin/vpnauto/<name>.removed, "<setup> install" deletes it) is not
# installed again here: before, the next update (daily with Auto Update)
# put UDP Custom or OHP back, ports and redirects included.
pu_removed() { [[ -e "/usr/sbin/vpnauto/$1.removed" ]]; }

# --if-needed (expire-all's runs): nothing to do when .post-update already
# names .commit, e.g. do_update's own run finished while this one waited.
post_update() {
  # One at a time: the minute job may start one while menu-update runs its own.
  exec 8>/run/vpnauto-post-update.lock
  flock -w 900 8 || { warn "Another post-update is still running."; return 1; }
  if [[ "${1:-}" == --if-needed ]] \
     && cmp -s /usr/sbin/vpnauto/.commit /usr/sbin/vpnauto/.post-update; then
    return 0
  fi
  # Waited behind a run that failed for this same commit just now (do_update's
  # own, or another): the retry comes after the 30 minutes, not at once.
  if [[ "${1:-}" == --if-needed && -f "$PU_TRIES" ]] \
     && [[ "$(cut -d' ' -f1 "$PU_TRIES" 2>/dev/null)" == "$(cat /usr/sbin/vpnauto/.commit 2>/dev/null)" ]] \
     && (( $(date +%s) - $(stat -c %Y "$PU_TRIES" 2>/dev/null || echo 0) < 1800 )); then
    return 0
  fi
  PU_FAIL=0
  # Units the new files may have changed; the minute jobs' timers restarted
  # so their OnActiveSec fires again.
  systemctl daemon-reload >/dev/null 2>&1
  for t in autoexpire.timer limit-ip-ssh.timer backup.timer fixlog.timer clean.timer health-guard.timer; do
    systemctl is-active --quiet "$t" 2>/dev/null && systemctl restart "$t" >/dev/null 2>&1
  done
  # Xray first: later steps (api-setup refresh) rebuild HAProxy's config.
  # xray-sync restarts a protocol's Xray (xray@vmess, xray@vless,
  # xray@trojan) only when its config changed; account changes go through
  # the API.
  if [[ -f /etc/systemd/system/xray@.service && -x /usr/sbin/xray-sync ]]; then
    /usr/sbin/xray-sync >/dev/null 2>&1 || pu_fail "Xray config not rebuilt; run: xray-sync"
  fi
  # Security pieces that older installs lack. Both are idempotent and do not
  # disconnect anyone. Dropbear is no longer restarted here: that dropped
  # every connected WS/SSL/SlowDNS customer for a script update.
  # net-guard alone keeps the API (8081) off the internet and away from
  # customers' tunnels: its rules not loading is a failed step.
  if [[ -x /usr/sbin/net-guard ]]; then
    /usr/sbin/net-guard install >/dev/null 2>&1 || pu_fail "net-guard rules not loaded; run: net-guard install"
  fi
  # Anti-abuse: kept in place, and turned ON for a server that does not
  # have it yet.
  #
  # This block used to do the opposite - it removed the service, the chain
  # and the settings (bbfeb21, 2026-12-08). The owner asked for it back on
  # 2026-12-11, so an update installs it instead of deleting it. A server
  # that already has it keeps its settings (anti-abuse.conf is not
  # rewritten by "install").
  if [[ -x /usr/sbin/anti-abuse ]]; then
    /usr/sbin/anti-abuse install >/dev/null 2>&1 || pu_fail "anti-abuse rules not loaded; run: anti-abuse install"
  fi
  [[ -x /usr/sbin/cert-deploy && -d /etc/letsencrypt ]] && /usr/sbin/cert-deploy --hooks >/dev/null 2>&1
  # The website API, always on as on Potato: installed once (its
  # token is kept), then only its server code rewritten; not again once
  # the operator removed it (pu_removed api).
  if [[ -x /usr/sbin/api-setup ]]; then
    if [[ -f /etc/systemd/system/vpnauto-api.socket ]]; then
      /usr/sbin/api-setup refresh >/dev/null 2>&1
    elif pu_removed api; then
      :
    else
      if /usr/sbin/api-setup install >/dev/null 2>&1; then post_log "Website API installed (key: api-setup token-show)"
      else pu_fail "Website API not installed; run: api-setup install"; fi
    fi
  fi
  # OpenVPN customers' NAT and isolation (no restart while anyone is on it).
  [[ -x /usr/sbin/ovpn-net ]] && /usr/sbin/ovpn-net install >/dev/null 2>&1
  # OHP on 9080/9088 (added 2026-12-07): installed once, then rewritten
  # only when its server or unit changed; not again once the operator
  # removed it (ohp-setup uninstall).
  if [[ -x /usr/sbin/ohp-setup ]]; then
    if [[ -f /etc/systemd/system/vpnauto-ohp.service ]]; then
      /usr/sbin/ohp-setup refresh >/dev/null 2>&1 || pu_fail "OHP not running after its restart; see: ohp-setup status"
    elif pu_removed ohp; then
      :
    else
      /usr/sbin/ohp-setup install >/dev/null 2>&1 && post_log "OHP: SSH on 9080, OpenVPN on 9088"
    fi
  fi
  # The OpenVPN profiles for 80, 443 and OHP, and config.zip.
  [[ -x /usr/sbin/ovpn-profiles ]] && /usr/sbin/ovpn-profiles >/dev/null 2>&1
  # Conntrack sized for a VPN server (raises only; nobody is disconnected).
  [[ -x /usr/sbin/sys-tune ]] && /usr/sbin/sys-tune >/dev/null 2>&1
  # A certificate issued --standalone renews without stopping HAProxy once
  # the webroot is proven to work (a no-op otherwise).
  [[ -x /usr/sbin/cert-deploy ]] && /usr/sbin/cert-deploy --to-webroot >/dev/null 2>&1
  # Squid's cache manager closed to customers' tunnels (only when Debian's
  # line is still there; "squid -k reconfigure" keeps clients connected, and
  # a stopped Squid stays stopped).
  if [[ -x /usr/sbin/squid-rules && -f /etc/squid/squid.conf ]] \
     && grep -qE '^[[:space:]]*http_access[[:space:]]+allow[[:space:]]+localhost([[:space:]]+manager)?[[:space:]]*$' /etc/squid/squid.conf; then
    /usr/sbin/squid-rules --no-start >/dev/null 2>&1 || pu_fail "Squid rules not rewritten; run: squid-rules"
  fi
  # Log size caps (hourly), journal caps, quiet per-minute jobs.
  if [[ -x /usr/sbin/fixlog ]]; then
    /usr/sbin/fixlog --install >/dev/null 2>&1 || pu_fail "Log caps not installed; run: fixlog --install"
  fi
  # A full conntrack table drops every new connection while the host still
  # answers a ping (2026-12-11), and a crashed service stays down:
  # health-guard watches both. A server that updated from before it existed
  # gets it here.
  if [[ -x /usr/sbin/health-guard ]]; then
    /usr/sbin/health-guard install >/dev/null 2>&1 || pu_fail "health-guard not installed; run: health-guard install"
  fi
  # NoobzVPN, Hysteria2, L2TP and WireGuard (2026-12-08) were taken out
  # again on 2026-12-09, at the owner's request: a server that got them
  # loses their services, accounts, commands and HAProxy route. The SlowDNS
  # second nameserver "NameServer vpnauto" (2026-12-10) likewise: slowdns2,
  # its config lines and its udp/53 redirect (ePro is not restarted).
  if [[ -x /usr/sbin/old-proto-cleanup ]] && /usr/sbin/old-proto-cleanup --check; then
    /usr/sbin/old-proto-cleanup >/dev/null 2>&1 \
      && post_log "Removed features cleaned up (NoobzVPN, Hysteria2, L2TP, WireGuard, NameServer vpnauto)" \
      || pu_fail "Removed features not fully cleaned up; run: old-proto-cleanup"
  fi
  # ZiVPN, where installed: its files from the new version (it restarts
  # only when its binary, config, certificate or unit changed). Never
  # installed here: menu 10 does that.
  if [[ -x /usr/sbin/zivpn-setup ]]; then
    /usr/sbin/zivpn-setup refresh >/dev/null 2>&1 || pu_fail "zivpn not refreshed; run: zivpn-setup install"
  fi
  # UDP Custom (udp-custom): installed once, then restarted only when its
  # unit or exclude list changed; not again once the operator removed it
  # (udp-custom-setup uninstall).
  if [[ -x /usr/sbin/udp-custom-setup ]]; then
    if [[ -f /etc/systemd/system/udp-custom.service ]]; then
      /usr/sbin/udp-custom-setup refresh >/dev/null 2>&1 \
        || pu_fail "UDP Custom not running after its restart; see: udp-custom-setup status"
    elif pu_removed udp-custom; then
      :
    elif [[ "$(uname -m)" == x86_64 ]]; then
      if /usr/sbin/udp-custom-setup install >/dev/null 2>&1; then
        post_log "UDP Custom: udp-custom running"
      else
        pu_fail "UDP Custom (udp-custom) not installed; run: udp-custom-setup install"
      fi
    fi
  fi
  # Setup BOT's report and backup timers (bot.conf; first run: backups to
  # Telegram every hour, as before, report off).
  [[ -x /usr/sbin/bot-notify ]] && /usr/sbin/bot-notify install >/dev/null 2>&1
  # OpenSSH: customers get tunnels only (the IP ban used to keep this file).
  [[ -x /usr/sbin/ssh-guard ]] && /usr/sbin/ssh-guard >/dev/null 2>&1
  # UDPGW on 7100 and 7200 as well as 7300. Not where BadVPN was never
  # built: that would install compilers here (run "udpgw-setup install" by hand).
  [[ -x /usr/sbin/udpgw-setup && -x /etc/badvpn/badvpn-udpgw ]] && /usr/sbin/udpgw-setup install >/dev/null 2>&1
  # HAProxy's routes (ports, paths) from the new version, Xray or not. It
  # checks the new config and reloads HAProxy, which keeps every connection.
  if [[ -x /usr/sbin/haproxy-cfg && -f /etc/haproxy/haproxy.cfg ]]; then
    /usr/sbin/haproxy-cfg >/dev/null 2>&1 || pu_fail "HAProxy config not rebuilt; run: haproxy-cfg"
  fi
  # SlowDNS (where it is set up), after HAProxy's dns_mux is written just
  # above: ePro Dev Team's server on amd64 (HTTP Custom 8.x stays at "DNSTT
  # connecting" with upstream dnstt), run sandboxed, and SSH mode (Dropbear)
  # moved to dns_mux so VMess, VLESS and Trojan ride on SlowDNS too.
  # Restarted once, only when something changed (SlowDNS customers
  # reconnect); put back as it was when it does not stay up.
  if [[ -x /usr/sbin/slowdns-setup && -f /etc/systemd/system/slowdns.service ]]; then
    if /usr/sbin/slowdns-setup upgrade >>/usr/sbin/vpnauto/.update.log 2>&1; then
      post_log "SlowDNS: $(/usr/sbin/slowdns-setup status | sed -n 1p)"
    else
      pu_fail "SlowDNS not upgraded (previous setup kept); see: slowdns-setup upgrade"
    fi
  fi
  local cur n=0
  cur=$(cat /usr/sbin/vpnauto/.commit 2>/dev/null)
  if (( PU_FAIL )); then
    [[ "$(cut -d' ' -f1 "$PU_TRIES" 2>/dev/null)" == "$cur" ]] && n=$(cut -d' ' -f2 "$PU_TRIES" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    n=$(( n + 1 ))
    if (( n < 5 )); then
      printf '%s %s\n' "$cur" "$n" >"$PU_TRIES"
      warn "Some steps failed (try ${n} of 5): they run again within 30 minutes."
      post_log "post-update ${cur:0:12}: some steps failed (try ${n} of 5)"
      return 1
    fi
    warn "Some steps still fail after 5 tries: run them by hand (see above)."
    post_log "post-update ${cur:0:12}: some steps still fail after 5 tries"
  fi
  rm -f "$PU_TRIES"
  cp -f /usr/sbin/vpnauto/.commit /usr/sbin/vpnauto/.post-update 2>/dev/null
  return 0
}

do_update() {
  local srcdir="" tmpdir="" sha=""
  clear
  ui_header "UPDATE FROM GITHUB"
  info "Fetching ${UREPO_OWNER}/${UREPO_NAME} (${UREPO_BRANCH})..."

  # Prefer a local git checkout if this script lives inside one.
  local self_dir; self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
  local cand=""
  for cand in "$self_dir/../.." "${UREPO_CHECKOUTS[@]}"; do
    if [[ -d "$cand/.git" && -d "$cand/scripts" ]]; then
      srcdir="$(cd "$cand" && pwd)"
      break
    fi
  done

  if [[ -n "$srcdir" ]]; then
    info "Using local git checkout: $srcdir"
    # Uncommitted edits would be deployed under a commit id that does not
    # contain them. They are the operator's own work, so stop rather than
    # deploy them or silently replace them with GitHub's copy. Untracked
    # files count under scripts/ only: deploy_from_dir installs every .sh
    # found there, committed or not.
    local dirty
    dirty=$( { git -C "$srcdir" status --porcelain --untracked-files=no
               git -C "$srcdir" status --porcelain --untracked-files=all -- scripts uninstall.sh; } 2>/dev/null | sort -u)
    if [[ -n "$dirty" ]]; then
      err "The checkout has uncommitted changes:"
      sed 's/^/    /' <<<"$dirty"
      info "Commit or discard them in $srcdir, then update again."
      ui_back; return 1
    fi
    local pull_out
    if pull_out=$(git -C "$srcdir" pull --ff-only 2>&1); then
      sha=$(git -C "$srcdir" rev-parse HEAD 2>/dev/null)
    else
      # Deploying GitHub's tip instead would silently undo every commit that
      # exists only here (and a diverged checkout has some). Stop instead.
      err "git pull failed in $srcdir; nothing was deployed:"
      tail -n 4 <<<"$pull_out" | sed 's/^/    /'
      if [[ -n "$(git -C "$srcdir" rev-list -1 '@{u}..HEAD' 2>/dev/null)" ]]; then
        info "The checkout has commits GitHub does not have (diverged)."
        info "Push them, or rebase onto origin/${UREPO_BRANCH}, then update again."
      else
        info "Check the server's internet connection, then update again."
      fi
      ui_back; return 1
    fi
  fi

  if [[ -z "$srcdir" ]]; then
    tmpdir=$(mktemp -d)
    # Download the exact commit that is recorded afterwards.
    sha=$(repo_latest_commit)
    local url="$UTARBALL"
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && url="https://github.com/${UREPO_OWNER}/${UREPO_NAME}/archive/${sha}.tar.gz"
    info "Downloading package from GitHub..."
    if ! (wget -qO "$tmpdir/repo.tar.gz" "$url" || curl -fsSL "$url" -o "$tmpdir/repo.tar.gz"); then
      err "Download failed. Check internet connection."
      rm -rf "$tmpdir"
      ui_back; return 1
    fi
    if ! tar -xzf "$tmpdir/repo.tar.gz" -C "$tmpdir" >/dev/null 2>&1; then
      err "The downloaded package could not be unpacked; nothing was deployed."
      rm -rf "$tmpdir"; ui_back; return 1
    fi
    srcdir=$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d | head -1)
  fi

  if ! deploy_from_dir "$srcdir" "$sha"; then
    [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"
    ui_back; return 1
  fi
  [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"

  ok "Management scripts updated (${sha:0:12})."
  info "Applying the new version (timers, firewall, Xray, HAProxy, ...)..."
  # The new copy of this script: this running one is the old version, read
  # into memory before the update, and would run the old steps.
  # Its exit code counts: "Done." (and auto-update's "done" in the log)
  # used to follow a post-update whose steps failed (net-guard's rules
  # among them). The files are in place either way; expire-all retries.
  local prc=0
  if [[ -x /usr/sbin/menu-update ]]; then
    /usr/sbin/menu-update --post-update; prc=$?
  else
    post_update; prc=$?
  fi
  if (( prc )); then
    err "Scripts updated (${sha:0:12}), but applying them failed in part (see above)."
    info "Those steps run again within 30 minutes; or: menu-update --post-update"
    ui_back; return 1
  fi
  ok "Done."
  echo ""
  warn "Returning to the update menu to use the new version."
  # ui_back's read fails without a terminal (menu-update --update from a
  # script): the update itself succeeded.
  ui_back; return 0
}

check_update() {
  clear
  ui_header "CHECK FOR UPDATE"
  local local_sha remote_sha
  local_sha=$(last_commit_file)
  info "Checking GitHub..."
  remote_sha=$(repo_latest_commit)

  if [[ -z "$remote_sha" ]]; then
    err "Could not reach GitHub (offline or rate limited)."
    ui_back; return 1
  fi

  ui_kv "Installed" "${local_sha:0:12}"
  ui_kv "Latest"    "${remote_sha:0:12}"
  ui_rule

  if [[ "$local_sha" == "$remote_sha" ]]; then
    ok "You are on the latest version."
  else
    warn "A newer version is available."
    read -rp " Update now? (y/N): " c
    if [[ "$c" =~ ^[Yy]$ ]]; then
      do_update
      return $?
    fi
    info "Update skipped."
  fi
  ui_back; return 0
}

show_info() {
  clear
  ui_header "UPDATE INFO"
  ui_kv "Repository" "${UREPO_OWNER}/${UREPO_NAME}"
  ui_kv "Branch"     "${UREPO_BRANCH}"
  ui_kv "Installed"  "$(last_commit_file)"
  ui_rule
  echo -e " ${WHITE}Updates replace the management scripts in /usr/sbin${NC}"
  echo -e " ${WHITE}and their libraries in /usr/sbin/vpnauto/lib.${NC}"
  echo -e " ${YELLOW}They do NOT touch your accounts, database or certificates.${NC}"
  echo -e " ${YELLOW}Xray restarts once when a new version changes its config${NC}"
  echo -e " ${YELLOW}(its users reconnect); nobody else is disconnected.${NC}"
  ui_rule
  if [[ -f /usr/sbin/vpnauto/.update.log ]]; then
    echo -e " ${WHITE}Last updates:${NC}"
    tail -n 5 /usr/sbin/vpnauto/.update.log
  fi
  ui_foot
  ui_back
}

# ---- Auto Update (FEATURES 20) ----
# ON: vpnauto-autoupdate.timer runs "menu-update --auto" once a day between
# 04:00 and 05:00 server time (a run missed while the server was off is made
# up after boot). --auto asks GitHub for the newest commit, as check_update
# does, and only when it is newer than the one installed runs do_update, the
# same update as the menu's, without a terminal. OFF removes the timer and
# its service. Off until the operator turns it on.
AU_NAME="vpnauto-autoupdate"
AU_TIMER="/etc/systemd/system/vpnauto-autoupdate.timer"
AU_SERVICE="/etc/systemd/system/vpnauto-autoupdate.service"
AU_STAMP="/var/lib/systemd/timers/stamp-vpnauto-autoupdate.timer"
AU_LOCK="/run/vpnauto-autoupdate.lock"
AU_LOG="/usr/sbin/vpnauto/.update.log"

# One line in the update log, and the same on stdout (the journal).
au_log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] auto-update: $1" >> "$AU_LOG" 2>/dev/null
  echo "auto-update: $1"
}

au_is_on() {
  [[ -f "$AU_TIMER" ]] && systemctl is-enabled --quiet "${AU_NAME}.timer" 2>/dev/null
}

au_on() {
  cat >"$AU_SERVICE" <<EOF || return 1
[Unit]
Description=vpnauto: update the panel when GitHub has a newer version
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=/usr/sbin/menu-update --auto
TimeoutStartSec=1h
Nice=10
EOF
  cat >"$AU_TIMER" <<EOF || return 1
[Unit]
Description=vpnauto: daily update check (menu -> FEATURES -> 20 Set Auto Update)

[Timer]
OnCalendar=*-*-* 04:00:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload && systemctl enable --now --quiet "${AU_NAME}.timer" 2>/dev/null
}

# An update already running (started by the timer) is left to finish.
au_off() {
  systemctl disable --now --quiet "${AU_NAME}.timer" 2>/dev/null
  # The timer's record of its last run too: turned on again later, it would
  # otherwise make up the runs missed meanwhile at once.
  rm -f "${AU_TIMER:?}" "${AU_SERVICE:?}" "${AU_STAMP:?}"
  systemctl daemon-reload 2>/dev/null
  ! au_is_on
}

# One update at a time: the timer's and one started by hand.
au_lock() {
  exec 9>"$AU_LOCK"
  flock -n 9
}

# True when COMMIT is already part of the installed commit INSTALLED: a
# local checkout (do_update deploys from one when it exists) may be ahead of
# GitHub, and its commits are not to be "updated" back every day.
au_have() {
  local sha="$1" inst="$2" cand
  [[ "$inst" =~ ^[0-9a-f]{40}$ ]] || return 1
  for cand in "${UREPO_CHECKOUTS[@]}"; do
    [[ -d "$cand/.git" ]] || continue
    git -C "$cand" merge-base --is-ancestor "$sha" "$inst" >/dev/null 2>&1 && return 0
  done
  return 1
}

# --auto (the timer): update only when GitHub has a newer commit.
auto_update() {
  local local_sha remote_sha rc v
  au_lock || { echo "auto-update: another update is running; nothing done."; return 0; }
  local_sha=$(last_commit_file)
  remote_sha=$(repo_latest_commit)
  if [[ ! "$remote_sha" =~ ^[0-9a-f]{40}$ ]]; then
    au_log "could not reach GitHub (offline or rate limited); nothing done"
    return 1
  fi
  if [[ "$local_sha" == "$remote_sha" ]] || au_have "$remote_sha" "$local_sha"; then
    echo "auto-update: up to date (${local_sha:0:12})."
    return 0
  fi
  au_log "newer version ${remote_sha:0:12} (installed ${local_sha:0:12}); updating"
  # do_update as the menu ran it, without a terminal: no screen to clear, no
  # key to wait for, no colour codes in the journal.
  clear() { :; }
  ui_back() { :; }
  for v in NC RED GREEN YELLOW BLUE CYAN WHITE PT_DIV PT_TTL PT_HDR; do printf -v "$v" '%s' ''; done
  do_update </dev/null; rc=$?
  if (( rc == 0 )); then
    au_log "done; installed $(last_commit_file | cut -c1-12)"
  elif [[ "$(last_commit_file)" != "$local_sha" ]]; then
    # The files went in, post-update did not finish (do_update says which).
    au_log "installed $(last_commit_file | cut -c1-12), but some post-update steps FAILED (retried within 30 minutes; journalctl -u ${AU_NAME}.service)"
  else
    au_log "FAILED (journalctl -u ${AU_NAME}.service)"
  fi
  return "$rc"
}

# The screen (FEATURES 20).
au_screen() {
  local state act
  pt_menu_start
  while true; do
    if au_is_on; then
      state='\033[32mON \033[0m'; act="Set OFF"
    else
      state='\033[31mOFF\033[0m'; act="Set ON"
    fi
    pt_screen
    echo ""
    echo -e "       Auto Update : ${PT_HDR}☞${NC} ${state}"
    echo ""
    echo ""
    printf '   %s.)  %s\n' 1 "$act" 2 "Back to Menu" x "Exit"
    echo ""
    pt_line
    pt_ask " Select from options [1-2 or x] : " REPLY_OPT
    REPLY_OPT="${REPLY_OPT//[[:space:]]/}"
    case "$REPLY_OPT" in
      1) echo ""
         if au_is_on; then
           if au_off; then ok "Auto Update OFF."; sleep 2
           else err "The timer ${AU_NAME}.timer could not be removed."; pt_enter; fi
         else
           if au_on && au_is_on; then
             ok "Auto Update ON: checked every day between 04:00 and 05:00 (server time)."; sleep 2
           else
             err "The timer ${AU_NAME}.timer could not be set."; pt_enter
           fi
         fi ;;
      2) pt_back menu-features ;;
      x|X) pt_exit ;;
      *) pt_wrong ;;
    esac
  done
}

case "${1:-}" in
  --post-update)
    post_update "${2:-}"
    exit $? ;;
  --auto)
    auto_update; exit $? ;;
  --auto-on)
    au_on && au_is_on && ok "Auto Update ON."; exit $? ;;
  --auto-off)
    au_off && ok "Auto Update OFF."; exit $? ;;
  --check|--update)
    au_lock || { err "An update is running already."; exit 1; }
    if [[ "$1" == --check ]]; then check_update; else do_update; fi
    exit $? ;;
  --info)
    show_info; exit 0 ;;
  "")
    ;;
  *)
    echo "Usage: menu-update [--auto | --auto-on | --auto-off | --check | --update | --info | --post-update]"
    exit 2 ;;
esac
# Bound the depth: see menu_depth_guard in lib/common.sh.
menu_depth_guard || { clear; echo " Menu running without a terminal. Exiting."; exit 0; }
pt_locale
au_screen
