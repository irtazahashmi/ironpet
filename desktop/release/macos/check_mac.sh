#!/bin/bash
# Checks the desktop app's bundle: its Info.plist keys, the architecture, the minimum system version and the signature.
# Usage: desktop/release/macos/check_mac.sh <app> [<version>] [hardened]
# Updates: SUFeedURL is the desktop feed and never the Swift app's, the bundle id differs from the Swift app's, and Sparkle.framework is in
# the bundle without XPC services. SUPublicEDKey is the Swift app's key: with IRONPET_SPARKLE_PUBLIC_KEY set it must equal it, and with
# IRONPET_SWIFT_APP set (a path to IronPet.app) it must equal that app's SUPublicEDKey, while its feed and bundle id must differ.
# With a version the bundle must carry it. With "hardened" the signature must have the hardened runtime and exactly the two
# entitlements of IronPet-Desktop.entitlements, and the server and the front must each have the runtime, their identifier, the app's
# team and the entitlements of their own files. The app's --version has to match the Info.plist. The server's size and the libraries it loads are checked in every case.
# The six pet sheets in Contents/Resources/pets have to be there and look like PNGs (check_pets_dir.sh), checked before the signature.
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
# Some macOS versions print the "no value at that key path" error on stdout, so a missing key counts as empty only through the exit status.
key() { local v; v=$(plutil -extract "$1" raw -o - "$PLIST" 2>/dev/null) && printf '%s' "$v" || true; }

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
for usage in NSMicrophoneUsageDescription NSAudioCaptureUsageDescription NSScreenCaptureUsageDescription NSCalendarsFullAccessUsageDescription \
  NSRemindersFullAccessUsageDescription NSCalendarsUsageDescription NSRemindersUsageDescription; do
  text=$(key "$usage")
  [ -n "$text" ] || fail "no $usage"
  [[ "$text" == "$APP_NAME"* ]] || fail "$usage does not start with the app's name: $text"
done
# The first-start screen browses the network for `_ironpet._tcp`. Without these two keys macOS never shows the Local Network prompt and
# the browse finds nothing.
"$here/check_local_network.sh" "$PLIST" || exit 1
# The Mac app owns the ironpet:// scheme.
all_keys=$(plutil -p "$PLIST")
for banned in CFBundleURLTypes CFBundleDocumentTypes SUEnableAutomaticChecks SUAllowsAutomaticUpdates; do
  if [[ "$all_keys" == *"\"$banned\""* ]]; then fail "Info.plist has $banned"; fi
done
# The chat adapters. This script runs in the signing job, which holds secrets, so it only looks at the files and never starts one;
# check_acp.sh does that where no secret is present.
for adapter in claude codex pi; do
  [ -s "$APP/Contents/Resources/acp/$adapter.mjs" ] || fail "Contents/Resources/acp/$adapter.mjs is missing or empty"
done
# The six pet sheets, before the signature is verified: a bundle copied without one fails here, and the message names the pet, not the seal.
"$here/../check_pets_dir.sh" "$APP/Contents/Resources/pets" || exit 1
# The update keys and Sparkle.framework (check_updates.sh has its own test).
"$here/check_updates.sh" "$APP" || exit 1
framework="$APP/Contents/Frameworks/Sparkle.framework"
[ -f "$APP/Contents/Resources/AppIcon.icns" ] || fail "no AppIcon.icns"
[ -s "$APP/Contents/Resources/LICENSE-lucide.txt" ] || fail "Contents/Resources/LICENSE-lucide.txt is missing or empty"
[ "$(key CFBundleIconFile)" = "AppIcon" ] || fail "CFBundleIconFile is not AppIcon"

exe="$APP/Contents/MacOS/$APP_EXECUTABLE"
[ -x "$exe" ] || fail "no executable at $exe"
# The app was built for the version and the build in the Info.plist (`ironpet --version` prints `<version>+<build>`).
"$here/../check_version.sh" "$exe" "$version+$(key CFBundleVersion)" || exit 1
archs=$(lipo -archs "$exe")
[ "$archs" = "arm64" ] || fail "the executable is $archs, want arm64"
minos=$(otool -l "$exe" | awk '/LC_BUILD_VERSION/ {b=1} b && /minos/ {print $2; exit}')
[ -n "$minos" ] || minos=$(otool -l "$exe" | awk '/LC_VERSION_MIN_MACOSX/ {b=1} b && /version/ {print $2; exit}')
case "$minos" in
  14.0 | 14.0.0) ;;
  *) fail "the executable's minimum macOS is '$minos', want 14.0" ;;
esac

# The server and the front sit next to the app's program, where the app looks for them.
size_mb() { echo $(( ($(stat -f %z "$1") + 1048575) / 1048576 )); }
for nested in "$SERVER_EXECUTABLE" "$FRONT_EXECUTABLE"; do
  file="$APP/Contents/MacOS/$nested"
  [ -x "$file" ] || fail "no executable at $file"
  [ "$(lipo -archs "$file")" = "arm64" ] || fail "$nested is $(lipo -archs "$file"), want arm64"
  # Only the system and the bundle: a library from Homebrew or the build machine would be missing on the user's Mac.
  libs=$(otool -L "$file" | tail -n +2 | awk '{print $1}')
  while read -r lib; do
    case "$lib" in
      /usr/lib/* | /System/Library/* | @rpath/* | @executable_path/* | @loader_path/*) ;;
      *) fail "$nested loads $lib, which is neither the system nor the bundle" ;;
    esac
  done <<< "$libs"
  # An @rpath library has to be in the bundle.
  while read -r rpath; do
    [ -n "$rpath" ] || continue
    [ -e "$APP/Contents/MacOS/${rpath#@rpath/}" ] || [ -e "$APP/Contents/Frameworks/${rpath#@rpath/}" ] || fail "$nested needs $rpath, which the bundle does not hold"
  done <<< "$(printf '%s\n' "$libs" | grep '^@rpath/' || true)"
done
server_mb=$(size_mb "$APP/Contents/MacOS/$SERVER_EXECUTABLE")
echo "server $SERVER_EXECUTABLE: ${server_mb} MB (limit $SERVER_MAX_MB MB)"
[ "$server_mb" -le "$SERVER_MAX_MB" ] || fail "$SERVER_EXECUTABLE is ${server_mb} MB, over the limit of $SERVER_MAX_MB MB"

codesign --verify --strict --deep --verbose=2 "$APP" 2>&1 || fail "codesign --verify failed"
if [ "$HARDENED" = yes ]; then
  details=$(codesign -dv "$APP" 2>&1)
  [[ "$details" == *flags=*runtime* ]] || fail "the signature has no hardened runtime"
  ents=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
  count=$(printf '%s' "$ents" | grep -o '<key>' | wc -l | tr -d ' ')
  [ "$count" = 2 ] || fail "the entitlements hold $count keys, want 2"
  for e in com.apple.security.device.audio-input com.apple.security.personal-information.calendars; do
    [[ "$ents" == *"$e"* ]] || fail "missing entitlement $e"
  done
  # The nested programs: each has the runtime, its identifier and the app's team, and the entitlements of its own file.
  app_team=$(printf '%s' "$details" | sed -n 's/^TeamIdentifier=//p')
  [ -n "$app_team" ] && [ "$app_team" != "not set" ] || fail "the app has no team identifier"
  # Sparkle's updater has the runtime and the app's team too, or the installed update would not launch.
  for sparkle in "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework"; do
    codesign --verify --strict --verbose=2 "$sparkle" 2>&1 || fail "codesign --verify failed for $sparkle"
    info=$(codesign -dv "$sparkle" 2>&1)
    [[ "$info" == *flags=*runtime* ]] || fail "$sparkle has no hardened runtime"
    [[ "$info" == *"TeamIdentifier=$app_team"* ]] || fail "$sparkle is not signed by the app's team $app_team"
  done
  for pair in "$SERVER_EXECUTABLE:$SERVER_IDENTIFIER:IronPetHost.entitlements" "$FRONT_EXECUTABLE:$FRONT_IDENTIFIER:ironpet-front.entitlements"; do
    name="${pair%%:*}"; rest="${pair#*:}"; identifier="${rest%%:*}"; entfile="$here/${rest#*:}"
    file="$APP/Contents/MacOS/$name"
    codesign --verify --strict --verbose=2 "$file" 2>&1 || fail "codesign --verify failed for $name"
    info=$(codesign -dv "$file" 2>&1)
    [[ "$info" == *flags=*runtime* ]] || fail "$name has no hardened runtime"
    [[ $'\n'"$info"$'\n' == *$'\n'"Identifier=$identifier"$'\n'* ]] || fail "$name is not signed with the identifier $identifier"
    [[ "$info" == *"TeamIdentifier=$app_team"* ]] || fail "$name is not signed by the app's team $app_team"
    got=$(codesign -d --entitlements - --xml "$file" 2>/dev/null)
    got_count=$(printf '%s' "$got" | { grep -o '<key>' || true; } | wc -l | tr -d ' ')
    want_count=$(grep -c '<key>' "$entfile" || true)
    [ "$got_count" = "$want_count" ] || fail "$name has $got_count entitlements, want $want_count"
    while read -r key; do
      [[ "$got" == *"<key>$key</key>"* ]] || fail "$name lacks the entitlement $key"
    done < <(sed -n 's/.*<key>\(.*\)<\/key>.*/\1/p' "$entfile")
  done
fi
echo "ok   $APP ($version, $archs, minimum macOS $minos)"
