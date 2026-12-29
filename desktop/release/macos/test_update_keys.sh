#!/bin/bash
# Tests that the desktop app and the Swift app update from separate feeds and trust the same key: package_mac.sh makes a bundle with
# stand-in programs, the Swift app's Info.plist is rendered from the template inside scripts/bundle.sh, and check_updates.sh compares them.
# The key is a made-up value, never a real one. Sparkle.framework comes from IRONPET_SPARKLE_FRAMEWORK or the SwiftPM artifacts.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
[ -n "${IRONPET_SPARKLE_FRAMEWORK:-}" ] || [ -n "$(find "$root/.build/artifacts" -path '*macos-arm64_x86_64/Sparkle.framework' -type d 2>/dev/null | sed -n 1p)" ] \
  || fail "Sparkle.framework is not in .build/artifacts: run swift package resolve, or set IRONPET_SPARKLE_FRAMEWORK"

KEY=$(head -c 32 /dev/urandom | base64)
OTHER=$(head -c 32 /dev/urandom | base64)

# The Swift app's Info.plist, from the template in bundle.sh with the same substitutions.
swift_app="$work/swift/IronPet.app"
mkdir -p "$swift_app/Contents"
render_swift() { # <public key>
  sed -n "/^cat > \"\$APP\/Contents\/Info.plist\" <<'PLIST'/,/^PLIST\$/p" "$root/scripts/bundle.sh" | sed '1d;$d' \
    | sed "s/@VERSION@/1.2.3/; s/@BUNDLE_ID@/dev.ironpet.app/; s/@DISPLAY_NAME@/ironpet/; s/@BUILD@/45/; s/@COMMIT@/abc/; s/@SCHEMA@/7/; s|@DEV@||; s|@SPARKLE@|<key>SUPublicEDKey</key><string>$1</string>|" \
    > "$swift_app/Contents/Info.plist"
  plutil -lint "$swift_app/Contents/Info.plist" >/dev/null || fail "the Swift app's rendered Info.plist is not valid"
}
render_swift "$KEY"
[ "$(plutil -extract SUFeedURL raw -o - "$swift_app/Contents/Info.plist")" = "https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml" ] \
  || fail "the Swift app's feed is not appcast.xml any more: this test and the release workflow assume it"

# The desktop bundle, from the real packaging script and stand-in programs.
bin="$work/bin"; mkdir "$bin"
for f in ironpet "$SERVER_EXECUTABLE" "$FRONT_EXECUTABLE"; do cp /usr/bin/true "$bin/$f"; done
# package_mac.sh needs the chat adapters; any non-empty file does here.
acp="$work/acp"; mkdir "$acp"
for adapter in claude codex pi; do echo "export default 1" > "$acp/$adapter.mjs"; done
export ACP_DIR="$acp"
# And the six pet sheets: files with a PNG signature.
pets="$work/pets"; mkdir "$pets"
for pet in ghost mochi hamster panda bunny cat; do printf '\x89PNG\r\n\x1a\nfake' > "$pets/$pet.png"; done
export PETS_DIR="$pets"
package() { # <out> <env...>
  out=$1; shift
  env IRONPET_ICON="$root/Resources/AppIcon.icns" "$@" bash "$here/package_mac.sh" "$bin/ironpet" "$bin/$SERVER_EXECUTABLE" "$bin/$FRONT_EXECUTABLE" 1.2.3 77 "$out" > "$work/package.out" 2>&1 \
    || { cat "$work/package.out"; fail "package_mac.sh failed"; }
}
package "$work/d1" IRONPET_SPARKLE_PUBLIC_KEY="$KEY" IRONPET_SCHEMA=7
desktop="$work/d1/$APP_NAME.app"
get() { local v; v=$(plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null) && printf '%s' "$v" || true; }

# S2: the feeds and the bundle ids differ, the keys are the same.
[ "$(get "$desktop" SUFeedURL)" = "https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast-desktop.xml" ] || fail "the desktop feed is wrong"
[ "$(get "$desktop" SUFeedURL)" != "$(get "$swift_app" SUFeedURL)" ] || fail "the feeds are the same"
[ "$(get "$desktop" CFBundleIdentifier)" = ai.ironpet.desktop ] && [ "$(get "$swift_app" CFBundleIdentifier)" = dev.ironpet.app ] || fail "the bundle ids are not ai.ironpet.desktop and dev.ironpet.app"
[ "$(get "$desktop" SUPublicEDKey)" = "$KEY" ] && [ "$(get "$swift_app" SUPublicEDKey)" = "$KEY" ] || fail "the public keys differ"
[ "$(get "$desktop" IronPetSchemaVersion)" = 7 ] || fail "the schema is not in the desktop Info.plist"
"$here/check_updates.sh" "$desktop" "$swift_app" >/dev/null || fail "check_updates.sh rejects a correct pair"
ok "different feeds and bundle ids, the same SUPublicEDKey, and check_updates.sh accepts the pair"

IRONPET_SPARKLE_PUBLIC_KEY="$KEY" "$here/check_updates.sh" "$desktop" >/dev/null || fail "check_updates.sh rejects the release key it was given"
if IRONPET_SPARKLE_PUBLIC_KEY="$OTHER" "$here/check_updates.sh" "$desktop" >/dev/null 2>&1; then fail "a bundle with another key than the release key passed"; fi
render_swift "$OTHER"
if "$here/check_updates.sh" "$desktop" "$swift_app" >/dev/null 2>&1; then fail "a Swift app with another key passed"; fi
render_swift "$KEY"
ok "a key that is not the release key, or not the Swift app's, fails"

# A feed or bundle id that equals the Swift app's fails.
cp -R "$desktop" "$work/same_feed.app"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml" "$work/same_feed.app/Contents/Info.plist"
if "$here/check_updates.sh" "$work/same_feed.app" "$swift_app" >/dev/null 2>&1; then fail "the Swift app's feed in the desktop app passed"; fi
cp -R "$desktop" "$work/same_id.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.ironpet.app" "$work/same_id.app/Contents/Info.plist"
if "$here/check_updates.sh" "$work/same_id.app" "$swift_app" >/dev/null 2>&1; then fail "the Swift app's bundle id in the desktop app passed"; fi
ok "the Swift app's feed or bundle id in the desktop bundle fails"

# Sparkle.framework: present, without XPC services.
cp -R "$desktop" "$work/xpc.app"
mkdir -p "$work/xpc.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
if "$here/check_updates.sh" "$work/xpc.app" >/dev/null 2>&1; then fail "a framework with XPC services passed"; fi
rm -rf "$work/xpc.app/Contents/Frameworks"
if "$here/check_updates.sh" "$work/xpc.app" >/dev/null 2>&1; then fail "a bundle without Sparkle.framework passed"; fi
ok "Sparkle.framework is required, without its XPC services"

# A build without the key still has the feed, and says so. The app then turns updates off.
package "$work/d2" IRONPET_SCHEMA=7
[ -z "$(get "$work/d2/$APP_NAME.app" SUPublicEDKey)" ] || fail "a build without a key has an SUPublicEDKey"
grep -q "IRONPET_SPARKLE_PUBLIC_KEY is not set" "$work/package.out" || fail "a build without a key does not warn"
ok "a build without the key has none and warns"

# A key that could break out of the plist is refused.
if env IRONPET_ICON="$root/Resources/AppIcon.icns" IRONPET_SPARKLE_PUBLIC_KEY='x</string><key>a' bash "$here/package_mac.sh" "$bin/ironpet" "$bin/$SERVER_EXECUTABLE" "$bin/$FRONT_EXECUTABLE" 1.2.3 77 "$work/d3" >/dev/null 2>&1; then
  fail "a key with markup was accepted"
fi
ok "a key with markup is refused"
