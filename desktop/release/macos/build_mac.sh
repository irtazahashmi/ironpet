#!/bin/bash
# Builds the server, the phone front and the desktop app, and makes the bundle: <out-dir>/<name>.app, signed ad hoc.
# Usage: desktop/release/macos/build_mac.sh <version> <build-number> <out-dir>
# Order: IronPetHost first, because the desktop app records the schema of the database that server writes (IRONPET_SCHEMA, read in
# shell-core/src/bundled_server.rs) and compares it with the data it finds. The schema comes from `IronPetHost --schema-version`;
# the build stops before `cargo build` with a one-line reason when IRONPET_SCHEMA is set to anything else.
# IRONPET_TARGET (default aarch64-apple-darwin) is the Rust target. IRONPET_SWIFT_WRAPPER is a command put in front of swift build
# (a developer machine runs it as `buildslot --`).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
# shellcheck source=names.sh
. "$here/names.sh"

VERSION="${1:?usage: build_mac.sh <version> <build-number> <out-dir>}"
BUILD="${2:?build number}"
OUT="${3:?out-dir}"
TARGET="${IRONPET_TARGET:-aarch64-apple-darwin}"
fail() { echo "error: $*" >&2; exit 1; }

cd "$root"
# shellcheck disable=SC2086
${IRONPET_SWIFT_WRAPPER:-} swift build -c release --product "$SERVER_EXECUTABLE"
# shellcheck disable=SC2086
bin_path=$(${IRONPET_SWIFT_WRAPPER:-} swift build -c release --show-bin-path)
SERVER="$bin_path/$SERVER_EXECUTABLE"
[ -x "$SERVER" ] || fail "swift build made no $SERVER"

# The schema rule is shared with the Linux package: it prints the server's number, and fails for a wrong IRONPET_SCHEMA.
schema=$("$here/../check_schema.sh" --print "$SERVER")
if [ -n "${IRONPET_SCHEMA:-}" ] && [ "$IRONPET_SCHEMA" != "$schema" ]; then
  fail "IRONPET_SCHEMA is $IRONPET_SCHEMA but the bundled server's schema is $schema"
fi
export IRONPET_SCHEMA="$schema"
"$here/../check_schema.sh" "$SERVER" > /dev/null

(cd desktop && cargo build --release --target "$TARGET" -p ironpet-desktop -p ironpet-front --locked)
release="desktop/target/$TARGET/release"
"$here/package_mac.sh" "$release/ironpet" "$SERVER" "$release/$FRONT_EXECUTABLE" "$VERSION" "$BUILD" "$OUT"
