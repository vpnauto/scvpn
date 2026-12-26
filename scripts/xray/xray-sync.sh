#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: Rebuild the Xray configs from the account database
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# An Xray is restarted only when its own config changed.
. /usr/sbin/vpnauto/lib/xray.sh
require_root
db_init
xr_installed || { echo "Xray is not installed (run: xray-setup install)."; exit 0; }
# Asked by hand (or by an update): try again a config Xray once failed
# to start with (lib/xray.sh), e.g. after freeing the port it wanted.
for p in $XR_PROTOS; do rm -f "$(xr_dir "$p")/.failed.sum"; done
xr_sync || exit 1
exit 0
