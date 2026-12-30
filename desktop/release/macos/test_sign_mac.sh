#!/bin/bash
# Tests sign_mac.sh with stubbed codesign, xcrun, spctl, hdiutil and security for the signed, the unsigned and the failing cases, and
# on a Mac with the real tools and the ad hoc identity. It also checks that the docs name the app as names.sh does.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# Stubs. Each one appends its arguments to $STUB_LOG. FAKE_REQUIREMENT, NOTARY_STATUS and FAKE_RUNTIME change what they answer.
stubs="$work/stubs"
mkdir -p "$stubs"
cat > "$stubs/codesign" <<'SH'
#!/bin/bash
echo "codesign $*" >> "$STUB_LOG"
case "$*" in
  *"-dv "*"/IronPetHost"*) echo "Identifier=${FAKE_SERVER_ID:-ai.ironpet.desktop.server}"; if [ "${FAKE_RUNTIME:-yes}" = yes ]; then echo "CodeDirectory v=20500 flags=0x10000(runtime) hashes=1"; fi ;;
  *"-dv "*"/ironpet-front"*) echo "Identifier=ai.ironpet.desktop.front"; if [ "${FAKE_RUNTIME:-yes}" = yes ]; then echo "CodeDirectory v=20500 flags=0x10000(runtime) hashes=1"; fi ;;
  *"-dv "*) if [ "${FAKE_RUNTIME:-yes}" = yes ]; then echo "CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1"; else echo "CodeDirectory v=20400 flags=0x0(none)"; fi ;;
  *"-d -r-"*) echo "${FAKE_REQUIREMENT:-designated => identifier \"ai.ironpet.desktop\" and anchor apple generic and certificate leaf[subject.OU] = \"TEAM123456\"}" ;;
esac
SH
cat > "$stubs/xcrun" <<'SH'
#!/bin/bash
echo "xcrun $*" >> "$STUB_LOG"
if [ "$1 $2" = "notarytool submit" ]; then echo "{\"id\":\"abc\",\"status\":\"${NOTARY_STATUS:-Accepted}\"}"; fi
SH
cat > "$stubs/spctl" <<'SH'
#!/bin/bash
echo "spctl $*" >> "$STUB_LOG"
SH
cat > "$stubs/hdiutil" <<'SH'
#!/bin/bash
echo "hdiutil $*" >> "$STUB_LOG"
if [ "$1" = create ]; then
  if [ -n "${HDIUTIL_FAILS:-}" ]; then exit 1; fi
  eval "last=\${$#}"; echo dmg > "$last"
fi
SH
cat > "$stubs/security" <<'SH'
#!/bin/bash
echo "security $*" >> "$STUB_LOG"
SH
chmod +x "$stubs"/*

app_src="$work/src/$APP_NAME.app"
mkdir -p "$app_src/Contents/MacOS"
echo bin > "$app_src/Contents/MacOS/$APP_EXECUTABLE"
echo server > "$app_src/Contents/MacOS/$SERVER_EXECUTABLE"
echo front > "$app_src/Contents/MacOS/$FRONT_EXECUTABLE"
# Sparkle's nested code, which sign_mac.sh signs before the server.
sparkle_b="$app_src/Contents/Frameworks/Sparkle.framework/Versions/B"
mkdir -p "$sparkle_b/Updater.app"
echo updater > "$sparkle_b/Autoupdate"

# The release guard reads docs/release-checks/1289.md next to the scripts' repository root and has no override, so each case runs a
# copy of the scripts in its own tree: one with every row passed, one built from the real file with every row set to open.
make_tree() { # <name> <passed|real>
  mkdir -p "$work/$1/desktop/release/macos" "$work/$1/docs/release-checks"
  cp "$here"/*.sh "$here"/*.entitlements "$work/$1/desktop/release/macos/"
  if [ "$2" = passed ]; then sed 's/| open |/| passed |/' "$root/docs/release-checks/1289.md" > "$work/$1/docs/release-checks/1289.md"
  else sed 's/| passed |/| open |/' "$root/docs/release-checks/1289.md" > "$work/$1/docs/release-checks/1289.md"; fi
}
make_tree passed_tree passed
make_tree open_tree real
sdir="$work/passed_tree/desktop/release/macos"

# run <name> <env assignments...>: runs sign_mac.sh with the stubs first on PATH. Sets $out and $log. $version is the version, 1.2.3
# unless a case sets it first.
version=1.2.3
run() {
  name=$1; shift
  out="$work/$name"; log="$work/$name.log"
  : > "$log"
  set +e
  env -i PATH="$stubs:/usr/bin:/bin" HOME="$work" TMPDIR="$work" STUB_LOG="$log" IRONPET_RETRY_SLEEP=0 "$@" \
    bash "$sdir/sign_mac.sh" "$app_src" "$version" "$out" > "$work/$name.out" 2>&1
  status=$?
  set -e
}
have() { grep -q -- "$1" "$log" || fail "$name: the stubs were not called with: $1"; }
lacks() { if grep -q -- "$1" "$log"; then fail "$name: the stubs were called with: $1"; fi; }

signed=(IRONPET_DEVELOPER_ID="Developer ID Application: Test (TEAM123456)" NOTARY_KEY_FILE=/k.p8 NOTARY_KEY_ID=K NOTARY_ISSUER_ID=I)

run signed "${signed[@]}" IRONPET_REQUIRE_NOTARIZED=1
[ "$status" = 0 ] || { cat "$work/signed.out"; fail "signed: exit $status"; }
have "codesign --force --sign Developer ID Application: Test (TEAM123456) --options runtime --timestamp --entitlements $sdir/IronPet-Desktop.entitlements"

have "xcrun notarytool submit"
have "xcrun stapler staple"
have "xcrun stapler validate"
have "spctl -a -vv -t exec"
dmg="$APP_FILE_PREFIX-1.2.3-macos-arm64.dmg"
[ -f "$work/signed/$dmg" ] || fail "signed: no $dmg in $(ls "$work/signed")"
[ "$(cat "$work/signed/$dmg.sha256")" = "$(cd "$work/signed" && shasum -a 256 "$dmg")" ] || fail "signed: the .sha256 is wrong"
[[ "$(cat "$work/signed/$dmg.sha256")" == *"  $dmg" ]] || fail "signed: the .sha256 does not hold the bare file name"
ok "a Developer ID and notary key give the hardened, notarized, stapled $dmg and its .sha256"

# The update archive: only a Developer ID build gets one, named as make_appcast.sh's desktop feed expects.
zip="$work/signed/$APP_FILE_PREFIX-1.2.3.zip"
[ -f "$zip" ] || fail "signed: no $zip in $(ls "$work/signed")"
[[ "$(basename "$zip")" == "$UPDATE_ARCHIVE_PREFIX"* ]] || fail "signed: the archive name does not start with $UPDATE_ARCHIVE_PREFIX"
have "xcrun stapler staple $work/"
ok "a Developer ID build also gets $(basename "$zip"), stapled, for Sparkle"

# Sparkle's code is signed with the runtime and a timestamp, without entitlements, before the server.
sparkle_signs=$(grep '^codesign --force.*Sparkle.framework' "$work/signed.log")
[ "$(printf '%s\n' "$sparkle_signs" | wc -l | tr -d ' ')" = 3 ] || fail "signed: want three Sparkle signatures, got: $sparkle_signs"
[[ "$(printf '%s\n' "$sparkle_signs" | sed -n 1p)" == *"--options runtime --timestamp "*"/Versions/B/Autoupdate" ]] || fail "signed: Autoupdate is not signed first"
[[ "$(printf '%s\n' "$sparkle_signs" | sed -n 2p)" == *"/Versions/B/Updater.app" ]] || fail "signed: Updater.app is not second"
[[ "$(printf '%s\n' "$sparkle_signs" | sed -n 3p)" == *"/Sparkle.framework" ]] || fail "signed: the framework is not third"
if [[ "$sparkle_signs" == *--entitlements* || "$sparkle_signs" == *--deep* ]]; then fail "signed: Sparkle was signed with entitlements or --deep"; fi
[ "$(grep -n 'Autoupdate' "$work/signed.log" | head -1 | cut -d: -f1)" -lt "$(grep -n "MacOS/$SERVER_EXECUTABLE" "$work/signed.log" | head -1 | cut -d: -f1)" ] || fail "signed: Sparkle was signed after the server"
ok "Autoupdate, Updater.app and the framework are signed inside out with the runtime, before the server"

# S2: the order and the arguments of the nested signatures.
signs=$(grep '^codesign --force.*--entitlements' "$work/signed.log")
[ "$(printf '%s\n' "$signs" | wc -l | tr -d ' ')" = 3 ] || fail "signed: want three signatures, got: $signs"
first=$(printf '%s\n' "$signs" | sed -n 1p); second=$(printf '%s\n' "$signs" | sed -n 2p); third=$(printf '%s\n' "$signs" | sed -n 3p)
[[ "$first" == *"--identifier $SERVER_IDENTIFIER --options runtime --timestamp --entitlements $sdir/IronPetHost.entitlements "*"/Contents/MacOS/$SERVER_EXECUTABLE" ]] || fail "signed: the first signature is not the server's: $first"
[[ "$second" == *"--identifier $FRONT_IDENTIFIER --options runtime --timestamp --entitlements $sdir/ironpet-front.entitlements "*"/Contents/MacOS/$FRONT_EXECUTABLE" ]] || fail "signed: the second signature is not the front's: $second"
[[ "$third" == *"--options runtime --timestamp --entitlements $sdir/IronPet-Desktop.entitlements "*".app" && "$third" != *--identifier* ]] || fail "signed: the third signature is not the app's: $third"
if [[ "$signs" == *--deep* ]]; then fail "signed: a signature used --deep"; fi
ok "the server and the front are signed before the app, each with its identifier, the hardened runtime, a timestamp and its entitlements, never with --deep"

run bad_nested_id "${signed[@]}" FAKE_SERVER_ID=com.example.other
[ "$status" != 0 ] || fail "bad_nested_id: a server with another identifier did not fail"
ok "a server signed with another identifier fails"

# S3: the guard. The tree built from the real file has every row open.
sdir="$work/open_tree/desktop/release/macos"
run guard "${signed[@]}"
[ "$status" = 1 ] || { cat "$work/guard.out"; fail "guard: with open rows signing exited $status, want 1"; }
[ "$(grep -c '^open: ' "$work/guard.out")" = 8 ] || { cat "$work/guard.out"; fail "guard: the output does not list each open row"; }
lacks "codesign"
lacks "hdiutil"
ok "with open rows and an identity, a bundle with the server is refused before anything is signed, and each open row is printed"
run guard_adhoc
[ "$status" = 0 ] || fail "guard_adhoc: an ad hoc local build was refused"
ok "without an identity, the ad hoc build is not held back"

# A test build gets past the open rows, with a warning for each, and makes no update archive.
version=1.2.3-test.4
run test_build "${signed[@]}" IRONPET_TEST_BUILD=1
[ "$status" = 0 ] || { cat "$work/test_build.out"; fail "test_build: exit $status, want 0"; }
[ "$(grep -c '^warning: test build: signing with open checks: open: ' "$work/test_build.out")" = 8 ] || { cat "$work/test_build.out"; fail "test_build: each open row is not printed as a warning"; }
have "codesign --force --sign Developer ID Application: Test (TEAM123456) --options runtime --timestamp --entitlements"
have "xcrun notarytool submit"
have "xcrun stapler staple"
have "xcrun stapler validate"
tdmg="$APP_FILE_PREFIX-1.2.3-test.4-macos-arm64.dmg"
[ -f "$work/test_build/$tdmg" ] && [ -f "$work/test_build/$tdmg.sha256" ] || fail "test_build: want $tdmg and its .sha256, got: $(ls "$work/test_build")"
[ ! -e "$work/test_build/$APP_FILE_PREFIX-1.2.3-test.4.zip" ] || fail "test_build: a test build got an update archive"
[ "$(find "$work/test_build" -name '*.zip' | wc -l | tr -d ' ')" = 0 ] || fail "test_build: a zip exists"
ok "a test build with open rows is signed, notarized and stapled as $tdmg with its .sha256, warns for each open row and makes no zip"

# Anything else still meets the guard, before any codesign call.
for case in "release:1.2.3:IRONPET_TEST_BUILD=1" "plain:1.2.3:X=1" "unflagged:1.2.3-test.4:X=1"; do
  IFS=: read -r cname cversion cenv <<< "$case"
  version=$cversion
  run "test_$cname" "${signed[@]}" "$cenv"
  [ "$status" = 1 ] || { cat "$work/test_$cname.out"; fail "test_$cname: exit $status, want 1"; }
  lacks "codesign"
done
ok "a test build needs the flag and a -test.N version: 1.2.3 with the flag, and 1.2.3-test.4 without it, fail before any codesign call"
version=1.2.3-test.4
run test_no_identity IRONPET_TEST_BUILD=1 NOTARY_KEY_FILE=/k.p8 NOTARY_KEY_ID=K NOTARY_ISSUER_ID=I
{ [ "$status" != 0 ] && grep -q "Developer ID Application" "$work/test_no_identity.out"; } || fail "test_no_identity: a test build without an identity did not fail with the reason"
run test_no_notary IRONPET_TEST_BUILD=1 IRONPET_DEVELOPER_ID="Developer ID Application: Test (TEAM123456)"
{ [ "$status" != 0 ] && grep -q "notary credentials are missing" "$work/test_no_notary.out"; } || fail "test_no_notary: a test build without notary credentials did not fail with the reason"
lacks "hdiutil create"
ok "a test build without an identity or without notary credentials fails and says what is missing"
# A test build with IRONPET_UPDATE_TEST_KEY=1 (the workflow's update_test_key input) also writes the Sparkle archive, and needs the test key.
version=1.2.3-test.4
TESTKEY=$(head -c 32 /dev/urandom | base64)
run test_zip "${signed[@]}" IRONPET_TEST_BUILD=1 IRONPET_UPDATE_TEST_KEY=1 IRONPET_SPARKLE_PUBLIC_KEY="$TESTKEY"
[ "$status" = 0 ] || { cat "$work/test_zip.out"; fail "test_zip: exit $status, want 0"; }
[ -f "$work/test_zip/$APP_FILE_PREFIX-1.2.3-test.4.zip" ] || fail "test_zip: no update archive in $(ls "$work/test_zip")"
[ -f "$work/test_zip/$tdmg" ] || fail "test_zip: no DMG"
grep -q "Built .*$APP_FILE_PREFIX-1.2.3-test.4.zip for Sparkle" "$work/test_zip.out" || fail "test_zip: the output does not say the archive was built"
run test_zip_nokey "${signed[@]}" IRONPET_TEST_BUILD=1 IRONPET_UPDATE_TEST_KEY=1
{ [ "$status" != 0 ] && grep -q "IRONPET_UPDATE_TEST_KEY=1 needs IRONPET_SPARKLE_PUBLIC_KEY" "$work/test_zip_nokey.out"; } || fail "test_zip_nokey: the test archive without a key did not fail with the reason"
lacks "codesign"
run test_nozip_key "${signed[@]}" IRONPET_TEST_BUILD=1 IRONPET_SPARKLE_PUBLIC_KEY="$TESTKEY"
[ "$status" = 0 ] && [ "$(find "$work/test_nozip_key" -name '*.zip' | wc -l | tr -d ' ')" = 0 ] || fail "test_nozip_key: a test build with a key but without IRONPET_UPDATE_TEST_KEY=1 got a zip"
grep -q "Test build: no update archive is made" "$work/test_nozip_key.out" || fail "test_nozip_key: the output does not say no archive is made"
ok "a test build writes the zip only with IRONPET_UPDATE_TEST_KEY=1, then needs IRONPET_SPARKLE_PUBLIC_KEY, and without the flag still makes none"
version=1.2.3
sdir="$work/passed_tree/desktop/release/macos"

run unsigned
[ "$status" = 0 ] || { cat "$work/unsigned.out"; fail "unsigned: exit $status"; }
[ -f "$work/unsigned/$APP_FILE_PREFIX-1.2.3-macos-arm64-unsigned.dmg" ] || fail "unsigned: wrong name: $(ls "$work/unsigned")"
lacks "notarytool"
lacks "--options runtime"
[ ! -e "$work/unsigned/$APP_FILE_PREFIX-1.2.3.zip" ] || fail "unsigned: an ad hoc build got an update archive"
ok "without a certificate the file is named ...-unsigned.dmg and nothing is notarized"

run unsigned_required IRONPET_REQUIRE_NOTARIZED=1
[ "$status" != 0 ] || fail "unsigned_required: no identity with IRONPET_REQUIRE_NOTARIZED=1 did not fail"
grep -q "Developer ID Application" "$work/unsigned_required.out" || fail "unsigned_required: the error does not say why"
ok "with the certificate required and none found the script fails"

run no_notary IRONPET_DEVELOPER_ID="Developer ID Application: Test (TEAM123456)" IRONPET_REQUIRE_NOTARIZED=1
[ "$status" != 0 ] || fail "no_notary: a certificate without a notary key did not fail"
grep -q "notary credentials are missing" "$work/no_notary.out" || fail "no_notary: the error does not say why"
lacks "hdiutil create"
ok "a certificate without a notary key fails before the DMG is made"

run rejected "${signed[@]}" NOTARY_STATUS=Invalid
[ "$status" != 0 ] || fail "rejected: a rejected notarization did not fail"
have "notarytool log"
lacks "stapler staple"
ok "a rejected notarization fails and fetches the log"

run no_runtime "${signed[@]}" FAKE_RUNTIME=no
[ "$status" != 0 ] || fail "no_runtime: a signature without the hardened runtime did not fail"
ok "a signature without the hardened runtime fails"

run bad_requirement "${signed[@]}" FAKE_REQUIREMENT='designated => cdhash H"abcdef"'
[ "$status" != 0 ] || fail "bad_requirement: a requirement without the bundle id and team did not fail"
grep -q "designated requirement" "$work/bad_requirement.out" || fail "bad_requirement: the error does not say why"
ok "a designated requirement that is not the bundle id and the team fails"

run half_key IRONPET_DEVELOPER_ID=x NOTARY_KEY_FILE=/k.p8
[ "$status" != 0 ] || fail "half_key: two missing notary values did not fail"
ok "a notary key given in part fails"

run busy HDIUTIL_FAILS=1
[ "$status" != 0 ] || fail "busy: a failing hdiutil did not fail"
[ "$(grep -c '^hdiutil create' "$work/busy.log")" = 3 ] || fail "busy: hdiutil was not tried three times"
ok "hdiutil is tried three times"

# The real tools, with the ad hoc identity, on a Mac.
if [ "$(uname)" = Darwin ]; then
  real="$work/real"
  mkdir -p "$real"
  cp /usr/bin/true "$real/ironpet"
  cp /usr/bin/true "$real/$SERVER_EXECUTABLE"
  cp /usr/bin/true "$real/$FRONT_EXECUTABLE"
  # package_mac.sh needs the chat adapters; any non-empty file does here.
  mkdir "$real/acp"
  for adapter in claude codex pi; do echo "export default 1" > "$real/acp/$adapter.mjs"; done
  # It also needs the six pet sheets: files with a PNG signature.
  mkdir "$real/pets"
  for pet in ghost mochi hamster panda bunny cat; do printf '\x89PNG\r\n\x1a\nfake' > "$real/pets/$pet.png"; done
  ACP_DIR="$real/acp" PETS_DIR="$real/pets" IRONPET_ICON="$root/Resources/AppIcon.icns" bash "$here/package_mac.sh" "$real/ironpet" "$real/$SERVER_EXECUTABLE" "$real/$FRONT_EXECUTABLE" 1.2.3 7 "$real/pkg" > "$real/package.out" 2>&1 || { cat "$real/package.out"; fail "package_mac.sh failed"; }
  [ -d "$real/pkg/$APP_NAME.app" ] || fail "package_mac.sh made no bundle"
  # The stand-in binary is not built for macOS 14, so only the bundle's own keys and signature are checked here.
  # S1: the server and the front are in the bundle next to the app's program, each with its identifier, and the bundle verifies.
  for pair in "$SERVER_EXECUTABLE:$SERVER_IDENTIFIER" "$FRONT_EXECUTABLE:$FRONT_IDENTIFIER"; do
    [ -x "$real/pkg/$APP_NAME.app/Contents/MacOS/${pair%%:*}" ] || fail "the bundle has no ${pair%%:*}"
    [[ "$(codesign -dv "$real/pkg/$APP_NAME.app/Contents/MacOS/${pair%%:*}" 2>&1)" == *"Identifier=${pair##*:}"* ]] || fail "${pair%%:*} has no identifier ${pair##*:}"
  done
  codesign --verify --strict --deep "$real/pkg/$APP_NAME.app" || fail "the ad hoc bundle does not verify with --deep"
  [ "$(plutil -extract CFBundleShortVersionString raw -o - "$real/pkg/$APP_NAME.app/Contents/Info.plist")" = 1.2.3 ] || fail "the version is not in Info.plist"
  [ "$(plutil -extract CFBundleVersion raw -o - "$real/pkg/$APP_NAME.app/Contents/Info.plist")" = 7 ] || fail "the build number is not in Info.plist"
  [ "$(plutil -extract SUFeedURL raw -o - "$real/pkg/$APP_NAME.app/Contents/Info.plist")" = "$UPDATE_FEED_URL" ] || fail "the desktop feed is not in Info.plist"
  [ -d "$real/pkg/$APP_NAME.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" ] || fail "the bundle holds no Sparkle.framework"
  [ ! -e "$real/pkg/$APP_NAME.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" ] || fail "the bundle holds Sparkle's XPC services"
  env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$work" TMPDIR="$work" IRONPET_DEVELOPER_ID= bash -c '
    security() { :; }; export -f security
    exec "$0" "$@"' bash "$here/sign_mac.sh" "$real/pkg/$APP_NAME.app" 1.2.3 "$real/dist" > "$real/sign.out" 2>&1 || { cat "$real/sign.out"; fail "the real ad hoc run failed"; }
  f="$real/dist/$APP_FILE_PREFIX-1.2.3-macos-arm64-unsigned.dmg"
  [ -f "$f" ] || fail "the real ad hoc run made no $f"
  [[ "$(codesign -dv "$real/dist/../pkg/$APP_NAME.app/Contents/MacOS/$SERVER_EXECUTABLE" 2>&1)" == *"Identifier=$SERVER_IDENTIFIER"* ]] || fail "the server lost its identifier"
  (cd "$real/dist" && shasum -a 256 -c "$(basename "$f").sha256" >/dev/null) || fail "the real .sha256 does not check"
  mkdir "$real/mount"
  hdiutil attach "$f" -nobrowse -readonly -mountpoint "$real/mount" >/dev/null 2>&1
  codesign --verify --strict "$real/mount/$APP_NAME.app" && [ -L "$real/mount/Applications" ] || { hdiutil detach "$real/mount" -quiet; fail "the real DMG holds no signed app and Applications link"; }
  hdiutil detach "$real/mount" -quiet
  ok "the real tools and the ad hoc identity make a DMG with the signed app and an Applications link"
fi

# The docs show the name that names.sh holds.
grep -q -- "$APP_NAME" "$root/web/content/docs/windows.md" || fail "web/content/docs/windows.md does not name the app '$APP_NAME'"
ok "the docs name the app as names.sh does"
