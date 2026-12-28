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

# run <name> <env assignments...>: runs sign_mac.sh with the stubs first on PATH. Sets $out and $log.
run() {
  name=$1; shift
  out="$work/$name"; log="$work/$name.log"
  : > "$log"
  set +e
  env -i PATH="$stubs:/usr/bin:/bin" HOME="$work" TMPDIR="$work" STUB_LOG="$log" IRONPET_RETRY_SLEEP=0 "$@" \
    bash "$here/sign_mac.sh" "$app_src" 1.2.3 "$out" > "$work/$name.out" 2>&1
  status=$?
  set -e
}
have() { grep -q -- "$1" "$log" || fail "$name: the stubs were not called with: $1"; }
lacks() { if grep -q -- "$1" "$log"; then fail "$name: the stubs were called with: $1"; fi; }

signed=(IRONPET_DEVELOPER_ID="Developer ID Application: Test (TEAM123456)" NOTARY_KEY_FILE=/k.p8 NOTARY_KEY_ID=K NOTARY_ISSUER_ID=I)

run signed "${signed[@]}" IRONPET_REQUIRE_NOTARIZED=1
[ "$status" = 0 ] || { cat "$work/signed.out"; fail "signed: exit $status"; }
have "codesign --force --sign Developer ID Application: Test (TEAM123456) --options runtime --timestamp --entitlements $here/IronPet-Desktop.entitlements"
have "xcrun notarytool submit"
have "xcrun stapler staple"
have "xcrun stapler validate"
have "spctl -a -vv -t exec"
dmg="$APP_FILE_PREFIX-1.2.3-macos-arm64.dmg"
[ -f "$work/signed/$dmg" ] || fail "signed: no $dmg in $(ls "$work/signed")"
[ "$(cat "$work/signed/$dmg.sha256")" = "$(cd "$work/signed" && shasum -a 256 "$dmg")" ] || fail "signed: the .sha256 is wrong"
[[ "$(cat "$work/signed/$dmg.sha256")" == *"  $dmg" ]] || fail "signed: the .sha256 does not hold the bare file name"
ok "a Developer ID and notary key give the hardened, notarized, stapled $dmg and its .sha256"

run unsigned
[ "$status" = 0 ] || { cat "$work/unsigned.out"; fail "unsigned: exit $status"; }
[ -f "$work/unsigned/$APP_FILE_PREFIX-1.2.3-macos-arm64-unsigned.dmg" ] || fail "unsigned: wrong name: $(ls "$work/unsigned")"
lacks "notarytool"
lacks "--options runtime"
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
  IRONPET_ICON="$root/Resources/AppIcon.icns" bash "$here/package_mac.sh" "$real/ironpet" 1.2.3 7 "$real/pkg" > "$real/package.out" 2>&1 || { cat "$real/package.out"; fail "package_mac.sh failed"; }
  [ -d "$real/pkg/$APP_NAME.app" ] || fail "package_mac.sh made no bundle"
  # The stand-in binary is not built for macOS 14, so only the bundle's own keys and signature are checked here.
  [ "$(plutil -extract CFBundleShortVersionString raw -o - "$real/pkg/$APP_NAME.app/Contents/Info.plist")" = 1.2.3 ] || fail "the version is not in Info.plist"
  [ "$(plutil -extract CFBundleVersion raw -o - "$real/pkg/$APP_NAME.app/Contents/Info.plist")" = 7 ] || fail "the build number is not in Info.plist"
  env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$work" TMPDIR="$work" IRONPET_DEVELOPER_ID= bash -c '
    security() { :; }; export -f security
    exec "$0" "$@"' bash "$here/sign_mac.sh" "$real/pkg/$APP_NAME.app" 1.2.3 "$real/dist" > "$real/sign.out" 2>&1 || { cat "$real/sign.out"; fail "the real ad hoc run failed"; }
  f="$real/dist/$APP_FILE_PREFIX-1.2.3-macos-arm64-unsigned.dmg"
  [ -f "$f" ] || fail "the real ad hoc run made no $f"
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
