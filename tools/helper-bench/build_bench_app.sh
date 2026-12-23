#!/bin/bash
# Builds the bench copy of the app and puts it over the stub that already has the user's Screen Recording and Accessibility grant.
#
# The grant follows the bundle id and the designated requirement, not the folder, so the build keeps both: it signs with the
# stub's identity (strict, never ad hoc), compares the new bundle's requirement with the saved one, and only then replaces the
# stub's contents in place with rsync, so the path is never empty. A build with another identity or bundle id is not copied.
#
# The machine facts come from ~/.config/ironpet-bench/bench.env (BENCH_ENV overrides the path). It is local and holds no secret:
#   BENCH_BUNDLE_ID=dev.ironpet.bench
#   BENCH_APP_PATH="/Applications/IronPet Bench.app"
#   BENCH_SIGN_IDENTITY=ironpet-dev
#   BENCH_REQUIREMENT='identifier "dev.ironpet.bench" and certificate leaf = H"<hash>"'   (the stub's `codesign -d -r-` line)
#
# Run it from a Herdr terminal of the logged-in GUI session, whose login keychain is unlocked. Exit codes: 2 the setup file is
# incomplete or the stub is missing, 3 the signature differs from the granted one, 4 the keychain is locked (from bundle.sh).
set -euo pipefail
cd "$(dirname "$0")/../.."

ENV_FILE="${BENCH_ENV:-$HOME/.config/ironpet-bench/bench.env}"
if [ ! -f "$ENV_FILE" ]; then echo "error: $ENV_FILE is missing; see tools/helper-bench/build_bench_app.sh" >&2; exit 2; fi
# shellcheck disable=SC1090
. "$ENV_FILE"
for name in BENCH_BUNDLE_ID BENCH_APP_PATH BENCH_SIGN_IDENTITY BENCH_REQUIREMENT; do
  if [ -z "${!name:-}" ]; then echo "error: $name is not set in $ENV_FILE" >&2; exit 2; fi
done
if [ ! -d "$BENCH_APP_PATH" ]; then echo "error: the stub app $BENCH_APP_PATH is missing; it is made once by hand" >&2; exit 2; fi

# The designated requirement of a bundle, the text after "designated => ".
requirement() { codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }

app_name="IronPet Bench"
built="${BENCH_BUILT_APP:-build/$app_name.app}"
read -r -a prefix <<<"${BENCH_BUILD_PREFIX:-buildslot --}"

# 1. Build, signed with the stub's identity. A locked keychain makes bundle.sh exit 4, and that code passes through.
"${prefix[@]}" env IRONPET_BUNDLE_ID="$BENCH_BUNDLE_ID" IRONPET_APP_NAME="$app_name" IRONPET_SIGN_IDENTITY="$BENCH_SIGN_IDENTITY" \
  IRONPET_SIGN_STRICT=1 IRONPET_DEV=1 "${BENCH_BUNDLE_SCRIPT:-./scripts/bundle.sh}" || exit $?

# 2. The new bundle must carry the granted requirement.
new=$(requirement "$built")
if [ "$new" != "$BENCH_REQUIREMENT" ]; then
  echo "the build's signature differs from the granted app: built '$new', granted '$BENCH_REQUIREMENT'; not replaced" >&2
  exit 3
fi

# 3. Quit a running bench app, so its files can change.
if pgrep -f "$BENCH_APP_PATH/Contents/MacOS" >/dev/null 2>&1; then
  osascript -e "tell application id \"$BENCH_BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  sleep 2
fi

# 4. Replace the contents in place; the bundle folder stays. --checksum, because a rebuilt file can keep its size and its second.
rsync -a --checksum --delete "$built/" "$BENCH_APP_PATH/"

# 5. The result verifies and still carries the granted requirement.
codesign --verify --strict "$BENCH_APP_PATH"
after=$(requirement "$BENCH_APP_PATH")
if [ "$after" != "$BENCH_REQUIREMENT" ]; then
  echo "the app at $BENCH_APP_PATH has requirement '$after' after the copy, granted '$BENCH_REQUIREMENT'" >&2
  exit 3
fi
echo "Bench app updated: $BENCH_APP_PATH"
