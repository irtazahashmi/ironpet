#!/usr/bin/env bash
# The "windows" job of windows.yml. Not set up yet: it reports "not run", which is never green.
# Called as: windows.sh <checkout> <log folder> <commit>.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
lc_not_run windows "$2" "Windows is not set up yet"
