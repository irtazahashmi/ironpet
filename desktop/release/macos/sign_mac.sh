#!/bin/bash
# Signs the desktop app's bundle, makes the DMG and notarizes it. Usage: desktop/release/macos/sign_mac.sh <app> <version> <out-dir>
# It runs only this repository's scripts and Apple's tools: no cargo, npm or other third-party build, because the release workflow
# runs it where the Developer ID and the notary key are.
#
# With a "Developer ID Application" identity in a keychain on the search list, the app is signed with the hardened runtime and
# IronPet-Desktop.entitlements, and the DMG is <prefix>-<version>-macos-arm64.dmg. With notary credentials too, the DMG is notarized and
# stapled. The credentials are NOTARY_KEY_FILE (a .p8), NOTARY_KEY_ID and NOTARY_ISSUER_ID, or NOTARY_PROFILE.
# Without an identity the app keeps its ad hoc signature and the file is <prefix>-<version>-macos-arm64-unsigned.dmg.
# A bundle that holds IronPetHost is signed with a Developer ID only when every row of docs/release-checks/1289.md is `passed`
# (release_checks.sh). The only way past that guard is a test build (IRONPET_TEST_BUILD=1, a version like 1.2.3-test.4): it requires
# the identity and the notary credentials, prints each open row as a warning, and makes no Sparkle archive, so it cannot be published as
# an update. release.yml refuses a test version. An ad hoc local build is not a release and is not held back.
# One exception, for the update check on a signed build (scripts/desktop_update_check.py signed): IRONPET_UPDATE_TEST_KEY=1 makes a test
# build write <prefix>-<version>.zip too. It then requires IRONPET_SPARKLE_PUBLIC_KEY, the public half of a throwaway key, so the zip
# can only be signed for by that key and never by the release key. The test-build workflow sets both from its update_test_key input.
# Sparkle: the app carries Sparkle.framework, signed here from the inside out with the app's identity. IRONPET_SPARKLE_PUBLIC_KEY (the
# Swift app's public key, a repository variable, not a secret) is written into Info.plist when the bundle has none. With a Developer ID
# identity the script also writes <prefix>-<version>.zip, the archive Sparkle downloads; scripts/make_appcast.sh signs it in the release
# workflow, in the step that holds the private key. This script never sees that key.
# IRONPET_DEVELOPER_ID picks one identity by name. IRONPET_REQUIRE_NOTARIZED=1 turns every downgrade into an error.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

SRC="${1:?usage: sign_mac.sh <app> <version> <out-dir>}"
VERSION="${2:?version}"
OUT="${3:?out-dir}"
ENTITLEMENTS="${IRONPET_ENTITLEMENTS:-$here/IronPet-Desktop.entitlements}"
root="$(cd "$here/../../.." && pwd)"
fail() { echo "error: $*" >&2; exit 1; }
[ -d "$SRC" ] || fail "no app at $SRC"

# A test build is signed and notarized like a release, and is never published: no update archive is made for it.
TEST_BUILD=0
if [ "${IRONPET_TEST_BUILD:-}" = "1" ]; then
  TEST_BUILD=1
  [[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+-test\.[0-9]+$ ]] || fail "a test build needs a version like 0.1.0-test.1, not $VERSION"
  export IRONPET_REQUIRE_NOTARIZED=1
  if [ "${IRONPET_UPDATE_TEST_KEY:-}" = "1" ]; then
    [ -n "${IRONPET_SPARKLE_PUBLIC_KEY:-}" ] || fail "IRONPET_UPDATE_TEST_KEY=1 needs IRONPET_SPARKLE_PUBLIC_KEY, the public half of the throwaway update key"
  fi
fi

IDENTITY="${IRONPET_DEVELOPER_ID:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -p codesigning -v 2>/dev/null | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | sed -n 1p)
fi

NOTARY=()
if [ -n "${NOTARY_PROFILE:-}" ]; then
  NOTARY=(--keychain-profile "$NOTARY_PROFILE")
else
  given=0
  for value in "${NOTARY_KEY_FILE:-}" "${NOTARY_KEY_ID:-}" "${NOTARY_ISSUER_ID:-}"; do
    if [ -n "$value" ]; then given=$((given + 1)); fi
  done
  if [ "$given" -eq 3 ]; then
    NOTARY=(--key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
  elif [ "$given" -ne 0 ]; then
    fail "NOTARY_KEY_FILE, NOTARY_KEY_ID and NOTARY_ISSUER_ID go together; only $given of 3 are set"
  fi
fi

if [ "${IRONPET_REQUIRE_NOTARIZED:-}" = "1" ]; then
  [ -n "$IDENTITY" ] || fail "no 'Developer ID Application' identity is usable (an expired or untrusted certificate is skipped)"
  [ ${#NOTARY[@]} -gt 0 ] || fail "notary credentials are missing, so the build could not be notarized"
fi

# The release guard comes before anything is signed.
if [ -n "$IDENTITY" ] && [ -e "$SRC/Contents/MacOS/$SERVER_EXECUTABLE" ]; then
  if [ "$TEST_BUILD" = 1 ]; then
    # Any non-zero result is a warning here. The format of the file is covered by test_release_checks.sh.
    problems=$("$here/release_checks.sh" "$root/docs/release-checks/1289.md" 2>&1) || {
      while IFS= read -r line; do echo "warning: test build: signing with open checks: $line" >&2; done <<< "$problems"
    }
  else
    "$here/release_checks.sh" "$root/docs/release-checks/1289.md" || fail "the signed-build checks for the server are open, so $SRC is not signed"
  fi
fi

NAME="$APP_FILE_PREFIX-$VERSION-macos-arm64"
if [ -z "$IDENTITY" ]; then
  NAME="$NAME-unsigned"
  echo "No Developer ID Application identity found: building an unsigned file"
else
  echo "Signing with: $IDENTITY"
fi

mkdir -p "$OUT"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/ironpet-desktop-sign.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$APP_NAME.app"
ditto "$SRC" "$APP"

SPARKLE_KEY="${IRONPET_SPARKLE_PUBLIC_KEY:-}"
case "$SPARKLE_KEY" in *[!0-9A-Za-z+/=]*) fail "IRONPET_SPARKLE_PUBLIC_KEY may only contain letters, digits and + / =" ;; esac
if [ -n "$SPARKLE_KEY" ] && [ -f "$APP/Contents/Info.plist" ]; then
  if /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $SPARKLE_KEY" "$APP/Contents/Info.plist"
  else
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_KEY" "$APP/Contents/Info.plist"
  fi
fi

# Inside out: each nested program with its own identifier, the hardened runtime and its entitlements, then the app. Never --deep to sign.
sign_nested() { # <file name> <identifier> <entitlements>
  local file="$APP/Contents/MacOS/$1"
  if [ ! -e "$file" ]; then return 0; fi
  if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --identifier "$2" --options runtime --timestamp --entitlements "$3" "$file"
  else
    codesign --force --sign - --identifier "$2" "$file"
  fi
}
# Sparkle's updater must carry the app's identity, or the installed update would not launch. Its programs take no entitlements.
sparkle_b="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for sparkle in "$sparkle_b/Autoupdate" "$sparkle_b/Updater.app" "$APP/Contents/Frameworks/Sparkle.framework"; do
  [ -e "$sparkle" ] || continue
  if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$sparkle"
  else
    codesign --force --sign - "$sparkle"
  fi
done
sign_nested "$SERVER_EXECUTABLE" "$SERVER_IDENTIFIER" "$here/IronPetHost.entitlements"
sign_nested "$FRONT_EXECUTABLE" "$FRONT_IDENTIFIER" "$here/ironpet-front.entitlements"
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements "$ENTITLEMENTS" "$APP"
else
  codesign --force --sign - "$APP"
fi
codesign --verify --strict --deep --verbose=2 "$APP"

if [ -n "$IDENTITY" ]; then
  # Matched in the shell, not with `codesign | grep -q`: grep exits at the first match and pipefail would then fail the check.
  details=$(codesign -dv "$APP" 2>&1)
  [[ "$details" == *flags=*runtime* ]] || fail "the app is signed without the hardened runtime, so it cannot be notarized"
  # The Keychain item of the pairing grants access to the app by this requirement. It must name the bundle id and the team, so every
  # signed build, an update included, satisfies it. An ad hoc build has a hash of its code instead and loses the item at each build.
  for pair in "$SERVER_EXECUTABLE:$SERVER_IDENTIFIER" "$FRONT_EXECUTABLE:$FRONT_IDENTIFIER"; do
    [ -e "$APP/Contents/MacOS/${pair%%:*}" ] || continue
    nested=$(codesign -dv "$APP/Contents/MacOS/${pair%%:*}" 2>&1)
    [[ "$nested" == *flags=*runtime* ]] || fail "${pair%%:*} is signed without the hardened runtime, so it cannot be notarized"
    [[ "$nested" == *"Identifier=${pair##*:}"* ]] || fail "${pair%%:*} is not signed with the identifier ${pair##*:}: $nested"
  done
  requirement=$(codesign -d -r- "$APP" 2>&1)
  [[ "$requirement" == *"identifier \"$APP_BUNDLE_ID\""* ]] || fail "the designated requirement does not name $APP_BUNDLE_ID: $requirement"
  [[ "$requirement" == *"certificate leaf[subject.OU]"* ]] || fail "the designated requirement does not name the team: $requirement"
fi

DMG="$OUT/$NAME.dmg"
mkdir "$STAGE/dmg"
ditto "$APP" "$STAGE/dmg/$APP_NAME.app"
ln -s /Applications "$STAGE/dmg/Applications"
rm -f "$DMG"
# hdiutil sometimes fails with "Resource busy" on a fresh runner, so try a few times.
for attempt in 1 2 3; do
  if hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE/dmg" -ov -format UDZO "$DMG" >/dev/null; then break; fi
  [ "$attempt" -lt 3 ] || fail "hdiutil could not create the DMG"
  sleep "${IRONPET_RETRY_SLEEP:-5}"
done

NOTARIZED=no
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --timestamp "$DMG"
  if [ ${#NOTARY[@]} -gt 0 ]; then
    echo "Notarizing $DMG (this usually takes a few minutes)"
    # notarytool may exit non-zero for a rejected build, so read the verdict from its JSON instead of its exit code.
    RESULT=$(xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait --timeout 30m --output-format json) || true
    field() { printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1" 2>/dev/null || true; }
    STATUS=$(field status)
    if [ "$STATUS" != "Accepted" ]; then
      ID=$(field id)
      printf '%s\n' "$RESULT" >&2
      if [ -n "$ID" ]; then xcrun notarytool log "$ID" "${NOTARY[@]}" >&2 || true; fi
      fail "notarization finished with status '${STATUS:-unknown}'"
    fi
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    NOTARIZED=yes
  else
    echo "warning: no notary credentials; the DMG is signed but not notarized, so Gatekeeper will still warn" >&2
  fi
  # What Gatekeeper says about the app a person drags out of the DMG.
  if [ "$NOTARIZED" = yes ]; then spctl -a -vv -t exec "$APP"; fi
fi
hdiutil verify "$DMG" >/dev/null

# The archive Sparkle downloads. Only a Developer ID build gets one: an ad hoc build cannot replace a signed one. The app inside the DMG
# is covered by the DMG's notarization ticket, so staple it here before it is zipped, to open without a network check.
ZIP=""
if [ "$TEST_BUILD" = 1 ] && [ "${IRONPET_UPDATE_TEST_KEY:-}" != "1" ]; then
  echo "Test build: no update archive is made"
elif [ -n "$IDENTITY" ]; then
  if [ "$NOTARIZED" = yes ]; then
    xcrun stapler staple "$APP" || echo "warning: could not staple the app; the zip still works, Gatekeeper checks online" >&2
  fi
  ZIP="$OUT/$APP_FILE_PREFIX-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "Built $ZIP for Sparkle"
fi

(cd "$OUT" && shasum -a 256 "$NAME.dmg" > "$NAME.dmg.sha256")
echo "Built $DMG (notarized: $NOTARIZED)"
