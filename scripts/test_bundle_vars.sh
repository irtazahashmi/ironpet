#!/usr/bin/env bash
# Checks scripts/bundle_vars.sh (the names and the strict signing of scripts/bundle.sh) with stubbed codesign and security
# tools, so it touches no keychain and signs nothing real. Run it from anywhere: ./scripts/test_bundle_vars.sh
set -uo pipefail
cd "$(dirname "$0")"

fail=0
check() { # check "<what>" "<got>" "<want>"
  if [ "$2" != "$3" ]; then echo "FAIL: $1: got '$2', want '$3'"; fail=1; fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stubs="$work/bin"
mkdir -p "$stubs"

# security: lists ironpet-dev only when STUB_IDENTITY=1.
cat > "$stubs/security" <<'STUB'
#!/bin/bash
if [ "${STUB_IDENTITY:-}" = "1" ]; then echo '  1) ABC "ironpet-dev"'; fi
exit 0
STUB
# codesign: STUB_CODESIGN picks the behaviour.
cat > "$stubs/codesign" <<'STUB'
#!/bin/bash
case "${STUB_CODESIGN:-ok}" in
  ok) exit 0 ;;
  internal) echo "/tmp/x: errSecInternalComponent" >&2; exit 1 ;;
  interaction) echo "User interaction is not allowed." >&2; exit 1 ;;
  other) echo "codesign: some other failure" >&2; exit 1 ;;
  hang) sleep 30 ;;
esac
STUB
chmod +x "$stubs/security" "$stubs/codesign"
export PATH="$stubs:$PATH"

# Runs a snippet in a fresh shell that sources bundle_vars.sh. Prints "<stdout>|<status>".
run() {
  local out status
  out=$(bash -c ". ./bundle_vars.sh; $1" 2>"$work/err"); status=$?
  echo "$out|$status"
}

# S655: with no variables the names are today's.
unset IRONPET_BUNDLE_ID IRONPET_APP_NAME IRONPET_SIGN_STRICT IRONPET_SIGN_IDENTITY
check "defaults" "$(run 'bundle_names; echo "$BUNDLE_ID $APP_NAME $DISPLAY_NAME"')" "dev.ironpet.app IronPet ironpet|0"
# With the bench variables the bundle id and the name change.
check "bench names" "$(IRONPET_BUNDLE_ID=dev.ironpet.bench IRONPET_APP_NAME="IronPet Bench" run 'bundle_names; echo "$BUNDLE_ID|$APP_NAME|$DISPLAY_NAME"')" "dev.ironpet.bench|IronPet Bench|IronPet Bench|0"
# A value that could break out of the plist or the sed expression is refused.
check "bad bundle id" "$(IRONPET_BUNDLE_ID='a/b' run 'bundle_names')" "|1"
check "bad name" "$(IRONPET_APP_NAME='x&y' run 'bundle_names')" "|1"

# Identity: ad hoc without ironpet-dev (the old behaviour), ironpet-dev when present, the named one when set.
check "ad hoc default" "$(run 'bundle_identity; echo "$IDENTITY"')" "-|0"
check "ironpet-dev found" "$(STUB_IDENTITY=1 run 'bundle_identity; echo "$IDENTITY"')" "ironpet-dev|0"
check "named identity" "$(IRONPET_SIGN_IDENTITY=ironpet-dev run 'bundle_identity; echo "$IDENTITY"')" "ironpet-dev|0"
# Strict signing with no identity fails and never falls back to ad hoc.
check "strict without identity" "$(IRONPET_SIGN_STRICT=1 run 'bundle_identity')" "|1"
check "strict with identity" "$(IRONPET_SIGN_STRICT=1 IRONPET_SIGN_IDENTITY=ironpet-dev run 'bundle_identity; echo "$IDENTITY"')" "ironpet-dev|0"
check "strict, identity forced to ad hoc" "$(IRONPET_SIGN_STRICT=1 IRONPET_SIGN_IDENTITY=- run 'bundle_identity')" "|1"

# S691: a locked keychain prints the message and exits 4, with no ad-hoc fallback.
msg="the keychain is locked: ask the orchestrator to have it unlocked"
export IRONPET_SIGN_STRICT=1 IRONPET_SIGN_IDENTITY=ironpet-dev
for mode in internal interaction; do
  check "probe $mode status" "$(STUB_CODESIGN=$mode run 'IDENTITY=ironpet-dev; bundle_strict_probe')" "|4"
  check "probe $mode message" "$(cat "$work/err")" "$msg"
  check "sign $mode status" "$(STUB_CODESIGN=$mode run 'bundle_codesign --force --sign ironpet-dev x')" "|4"
  check "sign $mode message" "$(cat "$work/err")" "$msg"
done
# A prompt nobody answers (codesign hangs) is the same as locked.
check "probe hang" "$(STUB_CODESIGN=hang BUNDLE_PROBE_SECONDS=1 run 'IDENTITY=ironpet-dev; bundle_strict_probe')" "|4"
check "probe hang message" "$(cat "$work/err")" "$msg"
# Another codesign failure is not reported as a locked keychain.
check "probe other" "$(STUB_CODESIGN=other run 'IDENTITY=ironpet-dev; bundle_strict_probe')" "|1"
check "probe other message" "$(grep -c 'keychain is locked' "$work/err")" "0"
check "probe ok" "$(STUB_CODESIGN=ok run 'IDENTITY=ironpet-dev; bundle_strict_probe')" "|0"
# Without strict signing there is no probe at all.
unset IRONPET_SIGN_STRICT
check "no probe without strict" "$(STUB_CODESIGN=internal run 'IDENTITY=ironpet-dev; bundle_strict_probe')" "|0"

# bundle.sh itself sources the file and names the plist values from it.
check "bundle.sh sources the variables" "$(grep -c '^\. scripts/bundle_vars.sh' bundle.sh)" "1"
check "plist bundle id" "$(grep -c '@BUNDLE_ID@</string>' bundle.sh)" "1"

if [ "$fail" = 0 ]; then echo "ok: bundle_vars"; fi
exit "$fail"
