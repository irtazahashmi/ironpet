#!/bin/bash
# Wraps the fixture's release binary in a small .app, so the helper sees an app with a bundle id and a name it can open and operate.
# A bare binary has no bundle id, and the helper treats an app without one as uncontrollable. The bundle goes to the bench data folder,
# never into the repository. Build the binary first: buildslot -- swift build -c release --package-path tools/helper-bench/fixture
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
data="${BENCH_DATA:-$HOME/.local/share/ironpet-bench}"
binary="${FIXTURE_BINARY:-$here/fixture/.build/release/BenchFixture}"
app="$data/Bench Fixture.app"
[ -x "$binary" ] || { echo "error: $binary is missing; build the fixture first" >&2; exit 2; }
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$binary" "$app/Contents/MacOS/BenchFixture"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.ironpet.bench.fixture</string>
  <key>CFBundleName</key><string>Bench Fixture</string>
  <key>CFBundleDisplayName</key><string>Bench Fixture</string>
  <key>CFBundleExecutable</key><string>BenchFixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - --timestamp=none "$app" >/dev/null 2>&1
echo "$app"
