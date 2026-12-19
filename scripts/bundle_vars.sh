#!/bin/bash
# Sourced by bundle.sh. The variables that name the bundle and the strict signing check, kept apart so
# scripts/test_bundle_vars.sh can run them with stubbed codesign and security tools and no keychain.
#
# IRONPET_BUNDLE_ID (default dev.ironpet.app) is the CFBundleIdentifier. IRONPET_APP_NAME (default IronPet) names
# build/<name>.app and sets CFBundleName and CFBundleDisplayName (without it they stay "ironpet"); the executable stays IronPet.
# IRONPET_SIGN_STRICT=1 makes signing fail instead of falling back to an ad-hoc signature, because an ad-hoc signature
# changes on every build and loses the permissions the user granted to the app.

KEYCHAIN_LOCKED_MESSAGE="the keychain is locked: ask the orchestrator to have it unlocked"

# Sets BUNDLE_ID, APP_NAME and DISPLAY_NAME, or prints why not and returns 1.
bundle_names() {
  BUNDLE_ID="${IRONPET_BUNDLE_ID:-dev.ironpet.app}"
  APP_NAME="${IRONPET_APP_NAME:-IronPet}"
  DISPLAY_NAME="${IRONPET_APP_NAME:-ironpet}"
  case "$BUNDLE_ID" in
    ''|*[!0-9A-Za-z.-]*) echo "error: IRONPET_BUNDLE_ID may only contain letters, digits, . and -" >&2; return 1 ;;
  esac
  case "$APP_NAME" in
    ''|*[!0-9A-Za-z\ .-]*) echo "error: IRONPET_APP_NAME may only contain letters, digits, spaces, . and -" >&2; return 1 ;;
  esac
}

# Sets IDENTITY. Without IRONPET_SIGN_IDENTITY it uses ironpet-dev when the keychain has it, else "-" (ad hoc). With
# IRONPET_SIGN_STRICT=1 an ad-hoc result is an error.
bundle_identity() {
  IDENTITY="${IRONPET_SIGN_IDENTITY:-}"
  if [ -z "$IDENTITY" ]; then
    IDENTITY="-"
    if security find-identity -p codesigning 2>/dev/null | grep -q '"ironpet-dev"'; then IDENTITY="ironpet-dev"; fi
  fi
  if [ "${IRONPET_SIGN_STRICT:-}" = "1" ] && [ "$IDENTITY" = "-" ]; then
    echo "error: IRONPET_SIGN_STRICT=1 needs a signing identity (set IRONPET_SIGN_IDENTITY); it will not sign ad hoc" >&2
    return 1
  fi
  return 0
}

# True when codesign's output says the keychain would have to ask the user.
bundle_keychain_refused() {
  case "$1" in
    *errSecInternalComponent*|*"User interaction is not allowed"*) return 0 ;;
  esac
  return 1
}

# codesign with the locked-keychain check. Returns 4 with the message when the keychain is locked, else codesign's status.
bundle_codesign() {
  local out status=0
  out=$(codesign "$@" 2>&1) || status=$?
  if [ "$status" -ne 0 ]; then
    if bundle_keychain_refused "$out"; then echo "$KEYCHAIN_LOCKED_MESSAGE" >&2; return 4; fi
    printf '%s\n' "$out" >&2
    return "$status"
  fi
  return 0
}

# With strict signing: signs a throwaway copy of /usr/bin/true under a 20 s limit before the real signing starts. A locked
# keychain either refuses at once or waits for a prompt nobody answers, so both a refusal and the timeout mean locked.
# BUNDLE_PROBE_SECONDS shortens the limit for the test.
bundle_strict_probe() {
  [ "${IRONPET_SIGN_STRICT:-}" = "1" ] || return 0
  local dir probe out status=0 waited=0 limit="${BUNDLE_PROBE_SECONDS:-20}" pid
  dir=$(mktemp -d)
  probe="$dir/true"
  cp /usr/bin/true "$probe"
  codesign --force --sign "$IDENTITY" --timestamp=none "$probe" >"$dir/out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$limit" ]; then
      kill "$pid" 2>/dev/null || true
      # Reap it here, with the shell's own notice ("Terminated: 15" on some bash versions) sent away, so the message below is the only line.
      { wait "$pid"; } 2>/dev/null || true
      rm -rf "$dir"
      echo "$KEYCHAIN_LOCKED_MESSAGE" >&2
      return 4
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$pid" || status=$?
  out=$(cat "$dir/out")
  rm -rf "$dir"
  if [ "$status" -ne 0 ]; then
    if bundle_keychain_refused "$out"; then echo "$KEYCHAIN_LOCKED_MESSAGE" >&2; return 4; fi
    printf '%s\n' "$out" >&2
    return 1
  fi
  return 0
}
