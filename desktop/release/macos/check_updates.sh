#!/bin/bash
# Checks what makes the desktop app update from its own feed: Info.plist's SUFeedURL, SUPublicEDKey and IronPetSchemaVersion, and
# Sparkle.framework inside the bundle. Usage: desktop/release/macos/check_updates.sh <desktop app> [<Swift app>]
# SUFeedURL is the desktop feed and never the Swift app's. SUPublicEDKey is the Swift app's key: with IRONPET_SPARKLE_PUBLIC_KEY set it
# must equal it, and with a Swift app given (or IRONPET_SWIFT_APP) it must equal that app's key, while its feed and bundle id must differ.
# check_mac.sh calls it, so every bundle check runs it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

APP="${1:?usage: check_updates.sh <desktop app> [<Swift app>]}"
SWIFT_APP="${2:-${IRONPET_SWIFT_APP:-}}"
PLIST="$APP/Contents/Info.plist"
fail() { echo "FAIL: $*" >&2; exit 1; }
# Some macOS versions print the "no value at that key path" error on stdout, so a missing key counts as empty only through the exit status.
key() { local v; v=$(plutil -extract "$1" raw -o - "$PLIST" 2>/dev/null) && printf '%s' "$v" || true; }

[ -f "$PLIST" ] || fail "no Info.plist in $APP"
# Its own feed. The Swift app's stays as it is, so each app takes only its own updates.
[ "$(key SUFeedURL)" = "$UPDATE_FEED_URL" ] || fail "SUFeedURL is '$(key SUFeedURL)', want $UPDATE_FEED_URL"
public_key=$(key SUPublicEDKey)
if [ -n "${IRONPET_SPARKLE_PUBLIC_KEY:-}" ]; then
  [ "$public_key" = "$IRONPET_SPARKLE_PUBLIC_KEY" ] || fail "SUPublicEDKey is '$public_key', want the release key $IRONPET_SPARKLE_PUBLIC_KEY"
elif [ -n "$public_key" ]; then
  [[ "$public_key" =~ ^[0-9A-Za-z+/]{43}=$ ]] || fail "SUPublicEDKey '$public_key' is not a base64 Ed25519 key"
fi
schema=$(key IronPetSchemaVersion)
[[ "$schema" =~ ^[1-9][0-9]*$ ]] || fail "IronPetSchemaVersion is '$schema', want the bundled server's schema (a positive number)"
if [ -n "$SWIFT_APP" ]; then
  swift_plist="$SWIFT_APP/Contents/Info.plist"
  swift_key() { local v; v=$(plutil -extract "$1" raw -o - "$swift_plist" 2>/dev/null) && printf '%s' "$v" || true; }
  [ -f "$swift_plist" ] || fail "no Info.plist in the Swift app $SWIFT_APP"
  [ "$(swift_key SUFeedURL)" != "$(key SUFeedURL)" ] || fail "the desktop app and the Swift app read the same feed"
  [ "$(swift_key CFBundleIdentifier)" != "$(key CFBundleIdentifier)" ] || fail "the desktop app and the Swift app have the same bundle id"
  [ "$(swift_key SUPublicEDKey)" = "$public_key" ] || fail "the desktop app's SUPublicEDKey differs from the Swift app's"
fi
framework="$APP/Contents/Frameworks/Sparkle.framework"
[ -d "$framework" ] || fail "no Sparkle.framework in Contents/Frameworks"
[ ! -e "$framework/Versions/B/XPCServices" ] && [ ! -e "$framework/XPCServices" ] || fail "Sparkle.framework still holds its XPC services"
[ -e "$framework/Versions/B/Autoupdate" ] && [ -d "$framework/Versions/B/Updater.app" ] || fail "Sparkle.framework lacks Autoupdate or Updater.app"
echo "ok   updates: $(key SUFeedURL)"
