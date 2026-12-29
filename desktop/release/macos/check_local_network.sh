#!/bin/bash
# Checks that an Info.plist asks for Local Network access and names the service the first-start screen browses for:
# NSLocalNetworkUsageDescription and NSBonjourServices with _ironpet._tcp. Usage: check_local_network.sh <Info.plist>
set -euo pipefail
plist="${1:?usage: check_local_network.sh <Info.plist>}"
fail() { echo "FAIL: $*" >&2; exit 1; }
[ -f "$plist" ] || fail "no Info.plist at $plist"
text=$(plutil -extract NSLocalNetworkUsageDescription raw -o - "$plist" 2>/dev/null) || text=""
[ -n "$text" ] || fail "no NSLocalNetworkUsageDescription"
services=$(plutil -extract NSBonjourServices json -o - "$plist" 2>/dev/null) || services=""
[[ "$services" == *'"_ironpet._tcp"'* ]] || fail "NSBonjourServices does not list _ironpet._tcp"
