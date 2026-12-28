#!/bin/bash
# Checks the desktop app's bundle: its Info.plist keys, the architecture, the minimum system version and the signature.
# Usage: desktop/release/macos/check_mac.sh <app> [<version>] [hardened]
# With a version the bundle must carry it. With "hardened" the signature must have the hardened runtime and exactly the two
# entitlements of IronPet-Desktop.entitlements.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

APP="${1:?usage: check_mac.sh <app> [<version>] [hardened]}"
WANT_VERSION=""
HARDENED=no
for arg in "${@:2}"; do
  if [ "$arg" = hardened ]; then HARDENED=yes; else WANT_VERSION="$arg"; fi
done
PLIST="$APP/Contents/Info.plist"
fail() { echo "FAIL: $*" >&2; exit 1; }
key() { plutil -extract "$1" raw -o - "$PLIST" 2>/dev/null || true; }

[ -f "$PLIST" ] || fail "no Info.plist in $APP"
[ "$(key CFBundleIdentifier)" = "$APP_BUNDLE_ID" ] || fail "CFBundleIdentifier is '$(key CFBundleIdentifier)', want $APP_BUNDLE_ID"
[ "$(key CFBundleName)" = "$APP_NAME" ] || fail "CFBundleName is '$(key CFBundleName)', want $APP_NAME"
[ "$(key CFBundleDisplayName)" = "$APP_NAME" ] || fail "CFBundleDisplayName is '$(key CFBundleDisplayName)'"
[ "$(key CFBundleExecutable)" = "$APP_EXECUTABLE" ] || fail "CFBundleExecutable is '$(key CFBundleExecutable)'"
[ "$(key LSMinimumSystemVersion)" = "14.0" ] || fail "LSMinimumSystemVersion is '$(key LSMinimumSystemVersion)', want 14.0"
version=$(key CFBundleShortVersionString)
[ -n "$version" ] || fail "no CFBundleShortVersionString"
if [ -n "$WANT_VERSION" ] && [ "$version" != "$WANT_VERSION" ]; then fail "version is $version, want $WANT_VERSION"; fi
[ -n "$(key CFBundleVersion)" ] || fail "no CFBundleVersion"
for usage in NSMicrophoneUsageDescription NSScreenCaptureUsageDescription NSCalendarsFullAccessUsageDescription \
  NSRemindersFullAccessUsageDescription NSCalendarsUsageDescription NSRemindersUsageDescription; do
  text=$(key "$usage")
  [ -n "$text" ] || fail "no $usage"
  [[ "$text" == "$APP_NAME"* ]] || fail "$usage does not start with the app's name: $text"
done
# The Mac app owns the ironpet:// scheme, and the desktop app has no updater.
all_keys=$(plutil -p "$PLIST")
for banned in CFBundleURLTypes CFBundleDocumentTypes SUFeedURL SUPublicEDKey SUEnableAutomaticChecks; do
  if [[ "$all_keys" == *"\"$banned\""* ]]; then fail "Info.plist has $banned"; fi
done
if [[ "$all_keys" == *'"SU'* ]]; then fail "Info.plist has a Sparkle key"; fi
[ -f "$APP/Contents/Resources/AppIcon.icns" ] || fail "no AppIcon.icns"
[ "$(key CFBundleIconFile)" = "AppIcon" ] || fail "CFBundleIconFile is not AppIcon"

exe="$APP/Contents/MacOS/$APP_EXECUTABLE"
[ -x "$exe" ] || fail "no executable at $exe"
archs=$(lipo -archs "$exe")
[ "$archs" = "arm64" ] || fail "the executable is $archs, want arm64"
minos=$(otool -l "$exe" | awk '/LC_BUILD_VERSION/ {b=1} b && /minos/ {print $2; exit}')
[ -n "$minos" ] || minos=$(otool -l "$exe" | awk '/LC_VERSION_MIN_MACOSX/ {b=1} b && /version/ {print $2; exit}')
case "$minos" in
  14.0 | 14.0.0) ;;
  *) fail "the executable's minimum macOS is '$minos', want 14.0" ;;
esac

codesign --verify --strict --verbose=2 "$APP" 2>&1 || fail "codesign --verify failed"
if [ "$HARDENED" = yes ]; then
  details=$(codesign -dv "$APP" 2>&1)
  [[ "$details" == *flags=*runtime* ]] || fail "the signature has no hardened runtime"
  ents=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
  count=$(printf '%s' "$ents" | grep -o '<key>' | wc -l | tr -d ' ')
  [ "$count" = 2 ] || fail "the entitlements hold $count keys, want 2"
  for e in com.apple.security.device.audio-input com.apple.security.personal-information.calendars; do
    [[ "$ents" == *"$e"* ]] || fail "missing entitlement $e"
  done
fi
echo "ok   $APP ($version, $archs, minimum macOS $minos)"
