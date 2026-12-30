#!/bin/bash
# Makes the desktop app's bundle from the release binaries: <out-dir>/<name>.app, signed ad hoc, and the app binary's dSYM next to it.
# Usage: desktop/release/macos/package_mac.sh <binary> <server> <front> <version> <build-number> <out-dir>
#   <binary> is the desktop app, <server> is IronPetHost and <front> is ironpet-front. build_mac.sh builds all three and calls this.
# The server and the front go to Contents/MacOS next to the app, where the app looks for them. Sparkle.framework goes to
# Contents/Frameworks without its XPC services, as the Swift app's bundle.sh does, from IRONPET_SPARKLE_FRAMEWORK or the SwiftPM artifacts
# (swift build resolves them). Each program is stripped and signed with its own identifier, then the app is signed, the same inside-out
# order as sign_mac.sh. ACP_DIR (required) is the folder with the built chat adapters claude.mjs, codex.mjs and pi.mjs
# (scripts/build_adapters.sh); they go to Contents/Resources/acp, where the server looks (ACPRuntime.adapterFile), and a missing or
# empty one stops the script before any other work. PETS_DIR (required) is the folder with the six bundled pet sheets, ghost.png to cat.png
# (scripts/draw_pets.sh); they go to Contents/Resources/pets, where HostPetAssets looks, and a missing, empty or non-PNG one stops the
# script the same way. IRONPET_SCHEMA (set by build_mac.sh) and IRONPET_SPARKLE_PUBLIC_KEY (the Swift app's public key) go into
# Info.plist when set; without the key the app turns updates off and says so. The display name is in names.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

ACP_DIR="${ACP_DIR:?set ACP_DIR to the folder with claude.mjs, codex.mjs and pi.mjs (scripts/build_adapters.sh)}"
"$here/../check_acp_dir.sh" "$ACP_DIR"
PETS_DIR="${PETS_DIR:?set PETS_DIR to the folder with the six pet sheets (scripts/draw_pets.sh)}"
"$here/../check_pets_dir.sh" "$PETS_DIR"

BINARY="${1:?usage: package_mac.sh <binary> <server> <front> <version> <build-number> <out-dir>}"
SERVER="${2:?server (IronPetHost)}"
FRONT="${3:?front (ironpet-front)}"
VERSION="${4:?version}"
BUILD="${5:?build number}"
OUT="${6:?out-dir}"
ICON="${IRONPET_ICON:-$root/Resources/AppIcon.icns}"
SPARKLE_KEY="${IRONPET_SPARKLE_PUBLIC_KEY:-}"
SCHEMA="${IRONPET_SCHEMA:-}"
case "$SPARKLE_KEY" in *[!0-9A-Za-z+/=]*) echo "error: IRONPET_SPARKLE_PUBLIC_KEY may only contain letters, digits and + / =" >&2; exit 1 ;; esac
case "$SCHEMA" in *[!0-9]*) echo "error: IRONPET_SCHEMA is not a number: $SCHEMA" >&2; exit 1 ;; esac
SPARKLE_FRAMEWORK="${IRONPET_SPARKLE_FRAMEWORK:-$(find "$root/.build/artifacts" -path '*macos-arm64_x86_64/Sparkle.framework' -type d 2>/dev/null | sed -n 1p)}"
[ -f "$BINARY" ] || { echo "error: no binary at $BINARY" >&2; exit 1; }
[ -f "$SERVER" ] || { echo "error: no server at $SERVER" >&2; exit 1; }
[ -f "$FRONT" ] || { echo "error: no front at $FRONT" >&2; exit 1; }
[ -f "$ICON" ] || { echo "error: no icon at $ICON" >&2; exit 1; }
[ -d "$SPARKLE_FRAMEWORK" ] || { echo "error: Sparkle.framework is not in .build/artifacts; run swift build first" >&2; exit 1; }

APP="$OUT/$APP_NAME.app"
rm -rf "$APP" "$OUT/$APP_FILE_PREFIX.dSYM"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/$APP_EXECUTABLE"
chmod 755 "$APP/Contents/MacOS/$APP_EXECUTABLE"
# The debug info stays next to the bundle to symbolicate a crash report. It is not published. A binary without any is not an error.
dsymutil "$APP/Contents/MacOS/$APP_EXECUTABLE" -o "$OUT/$APP_FILE_PREFIX.dSYM" 2>/dev/null || true
strip -x "$APP/Contents/MacOS/$APP_EXECUTABLE"
for pair in "$SERVER:$SERVER_EXECUTABLE" "$FRONT:$FRONT_EXECUTABLE"; do
  cp "${pair%%:*}" "$APP/Contents/MacOS/${pair##*:}"
  chmod 755 "$APP/Contents/MacOS/${pair##*:}"
  strip -x "$APP/Contents/MacOS/${pair##*:}"
done
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
# The desktop app's icons are Lucide's, and its ISC licence has to ship with them.
install -m 0644 "$here/../../app/assets/LICENSE-lucide.txt" "$APP/Contents/Resources/LICENSE-lucide.txt"
# Data files, not code: Resources, never Contents/MacOS, where codesign would take them for code.
mkdir -p "$APP/Contents/Resources/acp"
for adapter in claude codex pi; do
  install -m 0644 "$ACP_DIR/$adapter.mjs" "$APP/Contents/Resources/acp/$adapter.mjs"
done
mkdir -p "$APP/Contents/Resources/pets"
for pet in ghost mochi hamster panda bunny cat; do
  install -m 0644 "$PETS_DIR/$pet.png" "$APP/Contents/Resources/pets/$pet.png"
done
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
# The app is not sandboxed, so Sparkle's XPC services (which only a sandboxed app needs) stay out of the bundle.
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$APP/Contents/Frameworks/Sparkle.framework/XPCServices"
printf 'APPL????' > "$APP/Contents/PkgInfo"

plist=$(cat "$here/Info.plist")
plist="${plist//@NAME@/$APP_NAME}"
plist="${plist//@VERSION@/$VERSION}"
plist="${plist//@FEED_URL@/$UPDATE_FEED_URL}"
if [ -n "$SCHEMA" ]; then plist="${plist//@SCHEMA@/<key>IronPetSchemaVersion</key><string>$SCHEMA</string>}"; else plist="${plist//@SCHEMA@/}"; fi
if [ -n "$SPARKLE_KEY" ]; then
  plist="${plist//@SPARKLE_KEY@/<key>SUPublicEDKey</key><string>$SPARKLE_KEY</string>}"
else
  plist="${plist//@SPARKLE_KEY@/}"
  echo "warning: IRONPET_SPARKLE_PUBLIC_KEY is not set; this build has no update signing key and will not update itself" >&2
fi
plist="${plist//@BUILD@/$BUILD}"
printf '%s\n' "$plist" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Inside out and never --deep to sign: Sparkle's updater and framework, then the nested programs, each with its identifier, then the app.
sparkle_b="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for nested in "$sparkle_b/Autoupdate" "$sparkle_b/Updater.app" "$APP/Contents/Frameworks/Sparkle.framework"; do
  codesign --force --sign - "$nested"
done
codesign --force --sign - --identifier "$SERVER_IDENTIFIER" "$APP/Contents/MacOS/$SERVER_EXECUTABLE"
codesign --force --sign - --identifier "$FRONT_IDENTIFIER" "$APP/Contents/MacOS/$FRONT_EXECUTABLE"
codesign --force --sign - "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"
echo "Built $APP (ad hoc signature)"
