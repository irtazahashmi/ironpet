#!/bin/bash
# Tests build_mac.sh with stubbed swift, cargo and package_mac.sh: the schema of the bundled IronPetHost reaches `cargo build` as
# IRONPET_SCHEMA, and a schema that is wrong stops the script before `cargo build` with exit 1 and one line of reason.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# A copy of the scripts in a tree of its own: build_mac.sh builds in the tree it lives in.
tree="$work/tree"
mkdir -p "$tree/desktop/release/macos" "$tree/desktop/front"
cp "$here"/*.sh "$here"/*.entitlements "$tree/desktop/release/macos/"
cp "$here/../check_schema.sh" "$tree/desktop/release/"
mkdir -p "$tree/scripts"
printf '#!/bin/bash\necho "adapters $*" >> "$STUB_LOG"\n' > "$tree/scripts/build_adapters.sh"; chmod +x "$tree/scripts/build_adapters.sh"
printf '#!/bin/bash\necho "pets $*" >> "$STUB_LOG"\n' > "$tree/scripts/draw_pets.sh"; chmod +x "$tree/scripts/draw_pets.sh"
printf '#!/bin/bash\necho "package $* PETS_DIR=${PETS_DIR-unset}" >> "$STUB_LOG"\n' > "$tree/desktop/release/macos/package_mac.sh"

stubs="$work/stubs"; bin="$work/bin"
mkdir -p "$stubs" "$bin"
cat > "$stubs/swift" <<'SH'
#!/bin/bash
echo "swift $*" >> "$STUB_LOG"
if [ "$*" = "build -c release --show-bin-path" ]; then echo "$STUB_BIN"; fi
SH
cat > "$stubs/cargo" <<'SH'
#!/bin/bash
echo "cargo $* IRONPET_SCHEMA=${IRONPET_SCHEMA:-unset} IRONPET_VERSION=${IRONPET_VERSION:-unset} IRONPET_BUILD=${IRONPET_BUILD:-unset}" >> "$STUB_LOG"
SH
chmod +x "$stubs"/*
# The server prints what FAKE_SCHEMA says.
printf '#!/bin/bash\n[ "$1" = --schema-version ] && printf "%%s\\n" "${FAKE_SCHEMA-}"\n' > "$bin/IronPetHost"; chmod +x "$bin/IronPetHost"

# run <name> <env...>: sets $status, $log and $out.
run() {
  name=$1; shift
  log="$work/$name.log"; out="$work/$name.out"; : > "$log"
  set +e
  env -i PATH="$stubs:/usr/bin:/bin" HOME="$work" STUB_LOG="$log" STUB_BIN="$bin" "$@" bash "$tree/desktop/release/macos/build_mac.sh" 1.2.3 7 "$work/out" > "$out" 2>&1
  status=$?
  set -e
}
expect_stop() { # <name> <text the reason holds>
  [ "$status" = 1 ] || { cat "$out"; fail "$1: exit $status, want 1"; }
  if grep -q '^cargo' "$log"; then fail "$1: cargo ran"; fi
  [ "$(grep -c '^error:' "$out")" = 1 ] || { cat "$out"; fail "$1: want one error line"; }
  grep -q "$2" "$out" || { cat "$out"; fail "$1: the reason does not hold '$2'"; }
}

run good FAKE_SCHEMA=41
[ "$status" = 0 ] || { cat "$out"; fail "good: exit $status"; }
grep -q "^swift build -c release --product IronPetHost" "$log" || fail "good: the server was not built with SwiftPM in release mode"
grep -q "^cargo build --release --target aarch64-apple-darwin -p ironpet-desktop -p ironpet-front --locked IRONPET_SCHEMA=41 IRONPET_VERSION=1.2.3 IRONPET_BUILD=7$" "$log" || { cat "$log"; fail "good: cargo did not get IRONPET_SCHEMA=41, IRONPET_VERSION=1.2.3 and IRONPET_BUILD=7"; }
[ "$(grep -n '^swift build -c release --product' "$log" | cut -d: -f1)" -lt "$(grep -n '^cargo' "$log" | cut -d: -f1)" ] || fail "good: the server was not built before the app"
grep -q "^package .*/IronPetHost .*/ironpet-front 1.2.3 7 $work/out" "$log" || { cat "$log"; fail "good: package_mac.sh did not get the server and the front"; }
grep -q "^adapters $work/out/acp-build$" "$log" || { cat "$log"; fail "good: the adapters were not built into the out dir"; }
[ "$(grep -n '^adapters' "$log" | cut -d: -f1)" -lt "$(grep -n '^swift build -c release --product' "$log" | cut -d: -f1)" ] || fail "good: the adapters were not built before the server"
ok "the server is built first, its schema is the app's IRONPET_SCHEMA, and cargo gets the package version and build"

run given FAKE_SCHEMA=41 ACP_DIR="$work/given-acp"
[ "$status" = 0 ] || { cat "$out"; fail "given: exit $status"; }
if grep -q '^adapters' "$log"; then fail "given: the adapters were built although ACP_DIR is set"; fi
ok "a set ACP_DIR is used and the adapters are not built again"

run drawn FAKE_SCHEMA=41
grep -q "^pets $work/out/pets$" "$log" || { cat "$log"; fail "drawn: the pets were not drawn into the out dir"; }
grep -q "PETS_DIR=$work/out/pets$" "$log" || { cat "$log"; fail "drawn: package_mac.sh did not get PETS_DIR"; }
run petsgiven FAKE_SCHEMA=41 PETS_DIR="$work/given-pets"
if grep -q '^pets' "$log"; then fail "petsgiven: the pets were drawn although PETS_DIR is set"; fi
grep -q "PETS_DIR=$work/given-pets$" "$log" || { cat "$log"; fail "petsgiven: package_mac.sh did not get the given PETS_DIR"; }
ok "the pets are drawn into the out dir unless PETS_DIR is set, and package_mac.sh gets the folder"

run stale FAKE_SCHEMA=41 IRONPET_VERSION=9.9.9 IRONPET_BUILD=99
grep -q "IRONPET_VERSION=1.2.3 IRONPET_BUILD=7$" "$log" || { cat "$log"; fail "stale: the argument did not win over the environment"; }
ok "the <version> and <build-number> arguments win over IRONPET_VERSION and IRONPET_BUILD of the environment"

run same FAKE_SCHEMA=41 IRONPET_SCHEMA=41
[ "$status" = 0 ] || { cat "$out"; fail "same: exit $status"; }
ok "an IRONPET_SCHEMA equal to the server's is accepted"

run different FAKE_SCHEMA=41 IRONPET_SCHEMA=40
expect_stop different "IRONPET_SCHEMA is 40 but the bundled server's schema is 41"
run setbad FAKE_SCHEMA=41 IRONPET_SCHEMA=abc
expect_stop setbad "not a positive integer"
run empty FAKE_SCHEMA=
expect_stop empty "not a positive integer"
run text FAKE_SCHEMA=abc
expect_stop text "not a positive integer"
run zero FAKE_SCHEMA=0
expect_stop zero "not a positive integer"
ok "a different, empty, non-numeric or zero schema stops the build before cargo with exit 1 and one reason"
