#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: The old System menu is now FEATURES (main menu 6):
#              menu-system opens it, so screens that go "back to the System
#              menu" land there
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
# FEATURES already open below this screen: back to it.
[[ -n "${PT_FEATURES:-}" ]] && exit 0
exec /usr/sbin/menu-features "$@"
