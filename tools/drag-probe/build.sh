#!/bin/sh
# Builds DragProbe.app: a small agent app that sends one drag the twelve ways of ironpet's drag experiment. Ad-hoc signed, so macOS keeps
# the Accessibility, Input Monitoring and Screen Recording choices for it as long as the file is not rebuilt. It never runs the app.
#
#   tools/drag-probe/build.sh [output folder]
#
# The default output is .build/drag-probe/DragProbe.app, which git ignores. Run it under `buildslot --` on a shared Mac.
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="${1:-$root/.build/drag-probe}"
cd "$root"
swift build -c release --product DragProbe
bin="$(swift build -c release --show-bin-path)/DragProbe"
app="$out/DragProbe.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin" "$app/Contents/MacOS/DragProbe"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.ironpet.dragprobe</string>
    <key>CFBundleName</key><string>DragProbe</string>
    <key>CFBundleExecutable</key><string>DragProbe</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSScreenCaptureUsageDescription</key><string>DragProbe looks at the screen to see whether a drag moved something.</string>
</dict>
</plist>
PLIST
codesign --force --sign - --identifier dev.ironpet.dragprobe "$app"
codesign --verify --strict "$app"
echo "$app"
