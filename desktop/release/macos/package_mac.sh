#!/bin/bash
# Makes the desktop app's bundle from the release binary: <out-dir>/<name>.app, signed ad hoc, and the binary's dSYM next to it.
# Usage: desktop/release/macos/package_mac.sh <binary> <version> <build-number> <out-dir>
# sign_mac.sh signs the same bundle with a Developer ID in the release workflow. The display name is in names.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

BINARY="${1:?usage: package_mac.sh <binary> <version> <build-number> <out-dir>}"
VERSION="${2:?version}"
BUILD="${3:?build number}"
OUT="${4:?out-dir}"
ICON="${IRONPET_ICON:-$root/Resources/AppIcon.icns}"
[ -f "$BINARY" ] || { echo "error: no binary at $BINARY" >&2; exit 1; }
[ -f "$ICON" ] || { echo "error: no icon at $ICON" >&2; exit 1; }

APP="$OUT/$APP_NAME.app"
rm -rf "$APP" "$OUT/$APP_FILE_PREFIX.dSYM"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/$APP_EXECUTABLE"
chmod 755 "$APP/Contents/MacOS/$APP_EXECUTABLE"
# The debug info stays next to the bundle to symbolicate a crash report. It is not published. A binary without any is not an error.
dsymutil "$APP/Contents/MacOS/$APP_EXECUTABLE" -o "$OUT/$APP_FILE_PREFIX.dSYM" 2>/dev/null || true
strip -x "$APP/Contents/MacOS/$APP_EXECUTABLE"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

plist=$(cat "$here/Info.plist")
plist="${plist//@NAME@/$APP_NAME}"
plist="${plist//@VERSION@/$VERSION}"
plist="${plist//@BUILD@/$BUILD}"
printf '%s\n' "$plist" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

codesign --force --sign - "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "Built $APP (ad hoc signature)"
