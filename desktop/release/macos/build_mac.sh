#!/bin/bash
# Builds the server, the phone front and the desktop app, and makes the bundle: <out-dir>/<name>.app, signed ad hoc.
# Usage: desktop/release/macos/build_mac.sh <version> <build-number> <out-dir>
# Order: IronPetHost first, because the desktop app records the schema of the database that server writes (IRONPET_SCHEMA, read in
# shell-core/src/bundled_server.rs) and compares it with the data it finds. The schema comes from `IronPetHost --schema-version`;
# the build stops before `cargo build` with a one-line reason when IRONPET_SCHEMA is set to anything else.
# <version> and <build-number> are exported as IRONPET_VERSION and IRONPET_BUILD for `cargo build`.
# IRONPET_TARGET (default aarch64-apple-darwin) is the Rust target. IRONPET_SWIFT_WRAPPER is a command put in front of swift build
# (a developer machine runs it as `buildslot --`).
# ACP_DIR is the folder with the built chat adapters (claude.mjs, codex.mjs, pi.mjs). Unset, the script builds them with
# scripts/build_adapters.sh (needs npm and bun) into <out-dir>/acp-build before anything else and uses that folder.
# PETS_DIR is the folder with the six bundled pet sheets. Unset, the script draws them with scripts/draw_pets.sh into <out-dir>/pets.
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
# First, so a machine without npm or bun stops before the long builds.
if [ -z "${ACP_DIR:-}" ]; then
  "$root/scripts/build_adapters.sh" "$OUT/acp-build"
  ACP_DIR="$OUT/acp-build"
fi
export ACP_DIR
if [ -z "${PETS_DIR:-}" ]; then
  "$root/scripts/draw_pets.sh" "$OUT/pets"
  PETS_DIR="$OUT/pets"
fi
export PETS_DIR
# shellcheck disable=SC2086
${IRONPET_SWIFT_WRAPPER:-} swift build -c release --product "$SERVER_EXECUTABLE"
# shellcheck disable=SC2086
bin_path=$(${IRONPET_SWIFT_WRAPPER:-} swift build -c release --show-bin-path)
SERVER="$bin_path/$SERVER_EXECUTABLE"
[ -x "$SERVER" ] || fail "swift build made no $SERVER"

# The schema rule is shared with the Linux package. An unset IRONPET_SCHEMA is the server's own number. The script stops with one
# line, before cargo, when the server prints no positive integer or a set IRONPET_SCHEMA is not that number.
schema=$("$here/../check_schema.sh" "$SERVER")
export IRONPET_SCHEMA="$schema"
# The app and the server it bundles report the same release version: the app from these two (APP_VERSION and APP_BUILD in
# shell-core/src/bundled_server.rs), the server from the bundle's Info.plist, which package_mac.sh writes from the same arguments.
export IRONPET_VERSION="$VERSION"
export IRONPET_BUILD="$BUILD"

(cd desktop && cargo build --release --target "$TARGET" -p ironpet-desktop -p ironpet-front --locked)
release="desktop/target/$TARGET/release"
"$here/package_mac.sh" "$release/ironpet" "$SERVER" "$release/$FRONT_EXECUTABLE" "$VERSION" "$BUILD" "$OUT"
