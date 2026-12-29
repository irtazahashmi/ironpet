#!/bin/bash
# Tests check_local_network.sh (which check_mac.sh runs): the Info.plist of the package passes once its tokens are filled in, and a
# plist without NSLocalNetworkUsageDescription, without NSBonjourServices or without _ironpet._tcp fails.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

sed 's/@SCHEMA@//; s/@SPARKLE_KEY@//; s/@[A-Z_]*@/x/g' "$here/Info.plist" > "$work/good.plist"
plutil -lint "$work/good.plist" >/dev/null || fail "the template is not a valid plist"
"$here/check_local_network.sh" "$work/good.plist" || fail "the package's Info.plist does not pass"
ok "the package's Info.plist passes"

expect_fail() { # <name> <plist> <text in the message>
  if out=$("$here/check_local_network.sh" "$2" 2>&1); then fail "$1 passed"; fi
  [[ "$out" == *"$3"* ]] || fail "$1 failed with: $out"
  ok "$1 fails"
}
cp "$work/good.plist" "$work/no_text.plist"
plutil -remove NSLocalNetworkUsageDescription "$work/no_text.plist"
expect_fail "a plist without the usage description" "$work/no_text.plist" NSLocalNetworkUsageDescription
cp "$work/good.plist" "$work/no_services.plist"
plutil -remove NSBonjourServices "$work/no_services.plist"
expect_fail "a plist without NSBonjourServices" "$work/no_services.plist" NSBonjourServices
cp "$work/good.plist" "$work/other.plist"
plutil -replace NSBonjourServices -json '["_http._tcp"]' "$work/other.plist"
expect_fail "a plist that lists another service" "$work/other.plist" _ironpet._tcp
