#!/bin/bash
# Makes the desktop app's bundle from the release binaries: <out-dir>/<name>.app, signed ad hoc, and the app binary's dSYM next to it.
# Usage: desktop/release/macos/package_mac.sh <binary> <server> <front> <version> <build-number> <out-dir>
#   <binary> is the desktop app, <server> is IronPetHost and <front> is ironpet-front. build_mac.sh builds all three and calls this.
# The server and the front go to Contents/MacOS next to the app, where the app looks for them. Each is stripped and signed with its own
# identifier, then the app is signed, the same inside-out order as sign_mac.sh. The display name is in names.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

BINARY="${1:?usage: package_mac.sh <binary> <server> <front> <version> <build-number> <out-dir>}"
SERVER="${2:?server (IronPetHost)}"
FRONT="${3:?front (ironpet-front)}"
VERSION="${4:?version}"
BUILD="${5:?build number}"
OUT="${6:?out-dir}"
ICON="${IRONPET_ICON:-$root/Resources/AppIcon.icns}"
[ -f "$BINARY" ] || { echo "error: no binary at $BINARY" >&2; exit 1; }
[ -f "$SERVER" ] || { echo "error: no server at $SERVER" >&2; exit 1; }
[ -f "$FRONT" ] || { echo "error: no front at $FRONT" >&2; exit 1; }
[ -f "$ICON" ] || { echo "error: no icon at $ICON" >&2; exit 1; }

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
printf 'APPL????' > "$APP/Contents/PkgInfo"

plist=$(cat "$here/Info.plist")
plist="${plist//@NAME@/$APP_NAME}"
plist="${plist//@VERSION@/$VERSION}"
plist="${plist//@BUILD@/$BUILD}"
printf '%s\n' "$plist" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Inside out and never --deep to sign: the nested programs first, each with its identifier, then the app.
codesign --force --sign - --identifier "$SERVER_IDENTIFIER" "$APP/Contents/MacOS/$SERVER_EXECUTABLE"
codesign --force --sign - --identifier "$FRONT_IDENTIFIER" "$APP/Contents/MacOS/$FRONT_EXECUTABLE"
codesign --force --sign - "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"
echo "Built $APP (ad hoc signature)"
