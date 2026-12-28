#!/bin/bash
# Tests scripts/make_appcast.sh for the two feeds: the Swift app's appcast.xml and the macOS desktop app's appcast-desktop.xml.
# Usage: scripts/test_make_appcast.sh
#
# The key is made here with openssl, in a temporary folder that is deleted at the end. Nothing reads the login keychain or the release
# key: Sparkle's generate_keys is never run. sign_update comes from SPARKLE_SIGN_UPDATE or the SwiftPM artifacts (swift package resolve).
# An openssl without Ed25519 (the LibreSSL of macOS) cannot make the key: put a newer one first on PATH, such as Homebrew's.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }

OPENSSL=""
for candidate in openssl /opt/homebrew/bin/openssl /usr/local/bin/openssl; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" genpkey -algorithm ed25519 >/dev/null 2>&1; then OPENSSL=$(command -v "$candidate"); break; fi
done
[ -n "$OPENSSL" ] || fail "no openssl with Ed25519 on this Mac (brew install openssl)"
SIGN_UPDATE="${SPARKLE_SIGN_UPDATE:-$(find .build/artifacts -path '*/bin/sign_update' -type f 2>/dev/null | sed -n 1p)}"
[ -n "$SIGN_UPDATE" ] && [ -x "$SIGN_UPDATE" ] || fail "sign_update not found: run swift package resolve or set SPARKLE_SIGN_UPDATE"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ironpet-appcast-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
"$OPENSSL" genpkey -algorithm ed25519 -out "$WORK/key.pem" 2>/dev/null
# The last 32 bytes of the PKCS#8 and SPKI encodings are the raw seed and the raw public key.
SEED=$("$OPENSSL" pkey -in "$WORK/key.pem" -outform DER 2>/dev/null | tail -c 32 | base64)
PUBLIC=$("$OPENSSL" pkey -in "$WORK/key.pem" -pubout -outform DER 2>/dev/null | tail -c 32 | base64)
printf '%s\n' "$SEED" > "$WORK/seed.key"
chmod 600 "$WORK/seed.key"

# make_archive <dir> <app name> <archive name> <version> <build> <schema>
make_archive() {
  local app="$1/$2.app"
  mkdir -p "$app/Contents"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleShortVersionString</key><string>$4</string>
<key>CFBundleVersion</key><string>$5</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>IronPetSchemaVersion</key><string>$6</string>
<key>SUPublicEDKey</key><string>$PUBLIC</string>
</dict></plist>
PLIST
  (cd "$1" && ditto -c -k --keepParent "$2.app" "$3")
}
mkdir "$WORK/swift" "$WORK/desktop"
make_archive "$WORK/swift" "IronPet" "IronPet-1.2.3.zip" 1.2.3 45 7
make_archive "$WORK/desktop" "IronPet Desktop" "IronPet-Desktop-1.2.3.zip" 1.2.3 77 7
export SPARKLE_SIGN_UPDATE="$SIGN_UPDATE" SPARKLE_ED_PRIVATE_KEY="$SEED" GITHUB_REPOSITORY="example/ironpet"

# What the feed holds, with the publication date replaced: a feed's only run-dependent line.
normalized() { sed 's|<pubDate>.*</pubDate>|<pubDate>DATE</pubDate>|' "$1"; }
signature_of() { "$SIGN_UPDATE" --ed-key-file "$WORK/seed.key" -p "$1"; }
length_of() { stat -f %z "$1"; }
expected() { # <title> <build> <archive> <signature> <length> <tag>
  cat <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:ironpet="urn:ironpet:appcast">
  <channel>
    <title>$1</title>
    <item>
      <title>$1 1.2.3</title>
      <pubDate>DATE</pubDate>
      <sparkle:version>$2</sparkle:version>
      <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <ironpet:schemaVersion>7</ironpet:schemaVersion>
      <sparkle:releaseNotesLink>https://github.com/example/ironpet/releases/tag/v1.2.3</sparkle:releaseNotesLink>
      <enclosure url="https://github.com/example/ironpet/releases/download/v1.2.3/$3" length="$5" type="application/octet-stream" sparkle:edSignature="$4"/>
    </item>
  </channel>
</rss>
XML
}

# S1, Swift call: the arguments of today, the file name of today, the same text as before.
./scripts/make_appcast.sh "$WORK/swift/IronPet-1.2.3.zip" >/dev/null
[ -f "$WORK/swift/appcast.xml" ] || fail "the Swift call wrote no appcast.xml"
swift_zip="$WORK/swift/IronPet-1.2.3.zip"
expected "IronPet" 45 "IronPet-1.2.3.zip" "$(signature_of "$swift_zip")" "$(length_of "$swift_zip")" > "$WORK/swift.expected"
normalized "$WORK/swift/appcast.xml" | cmp - "$WORK/swift.expected" || fail "appcast.xml differs from the Swift feed's format"

# S1, desktop call: its own file, archive name, title and build number.
./scripts/make_appcast.sh "$WORK/desktop/IronPet-Desktop-1.2.3.zip" --feed-name appcast-desktop.xml \
  --archive-name 'IronPet-Desktop-@VERSION@.zip' --title "IronPet Desktop" >/dev/null
[ -f "$WORK/desktop/appcast-desktop.xml" ] || fail "the desktop call wrote no appcast-desktop.xml"
[ ! -e "$WORK/desktop/appcast.xml" ] || fail "the desktop call wrote appcast.xml"
desktop_zip="$WORK/desktop/IronPet-Desktop-1.2.3.zip"
expected "IronPet Desktop" 77 "IronPet-Desktop-1.2.3.zip" "$(signature_of "$desktop_zip")" "$(length_of "$desktop_zip")" > "$WORK/desktop.expected"
normalized "$WORK/desktop/appcast-desktop.xml" | cmp - "$WORK/desktop.expected" || fail "appcast-desktop.xml is not what the desktop feed should hold"

# Each feed has its own items only.
grep -q 'IronPet-Desktop-' "$WORK/swift/appcast.xml" && fail "appcast.xml names a desktop archive"
grep -q '/IronPet-1.2.3.zip' "$WORK/desktop/appcast-desktop.xml" && fail "appcast-desktop.xml names a Swift archive"
[ "$(grep -c '<item>' "$WORK/swift/appcast.xml")" = 1 ] || fail "appcast.xml should hold one item"
[ "$(grep -c '<item>' "$WORK/desktop/appcast-desktop.xml")" = 1 ] || fail "appcast-desktop.xml should hold one item"

# The signatures verify against the public key's pair.
"$SIGN_UPDATE" --ed-key-file "$WORK/seed.key" --verify "$swift_zip" "$(signature_of "$swift_zip")" >/dev/null || fail "the Swift signature does not verify"
"$SIGN_UPDATE" --ed-key-file "$WORK/seed.key" --verify "$desktop_zip" "$(signature_of "$desktop_zip")" >/dev/null || fail "the desktop signature does not verify"

# A feed refuses the other app's archive, so an update never crosses over.
if ./scripts/make_appcast.sh "$desktop_zip" --out "$WORK/wrong1.xml" >/dev/null 2>&1; then fail "the Swift feed took a desktop archive"; fi
if ./scripts/make_appcast.sh "$swift_zip" --out "$WORK/wrong2.xml" --archive-name 'IronPet-Desktop-@VERSION@.zip' >/dev/null 2>&1; then
  fail "the desktop feed took a Swift archive"
fi
[ ! -e "$WORK/wrong1.xml" ] && [ ! -e "$WORK/wrong2.xml" ] || fail "a refused archive still wrote a feed"

# Without the key nothing is written and the call succeeds, as before.
rm "$WORK/swift/appcast.xml"
SPARKLE_ED_PRIVATE_KEY="" ./scripts/make_appcast.sh "$swift_zip" >/dev/null
[ ! -e "$WORK/swift/appcast.xml" ] || fail "a feed was written without a key"
echo "test_make_appcast.sh: ok"
