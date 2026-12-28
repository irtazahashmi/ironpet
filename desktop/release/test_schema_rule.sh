#!/usr/bin/env bash
# Checks check_schema.sh and linux/build_app.sh with a fake IronPetHost and a fake cargo.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

printf '#!/usr/bin/env bash\n[ "$1" = --schema-version ] && echo "${FAKE_SCHEMA-7}"\n' > IronPetHost
printf '#!/usr/bin/env bash\necho "cargo $*" >> "%s/cargo.log"\n' "$work" > cargo
chmod +x IronPetHost cargo

expect_fail() { # <label> <text the reason holds> <command...>
  local label="$1" reason="$2"; shift 2
  if "$@" 2> err > /dev/null; then echo "FAIL: $label did not fail" >&2; exit 1; fi
  if [ "$(wc -l < err | tr -d ' ')" != 1 ] || ! grep -q "$reason" err; then echo "FAIL: $label reason: $(cat err)" >&2; exit 1; fi
  echo "ok   $label"
}

build() { CARGO="$work/cargo" "$here/linux/build_app.sh" "$work/IronPetHost"; }

[ "$("$here/check_schema.sh" --print ./IronPetHost)" = 7 ]
echo "ok   --print gives the host's schema"

expect_fail "unset" "IRONPET_SCHEMA is not set" env -u IRONPET_SCHEMA "$here/check_schema.sh" ./IronPetHost
expect_fail "non-numeric" "not a positive integer" env IRONPET_SCHEMA=abc "$here/check_schema.sh" ./IronPetHost
expect_fail "zero" "not a positive integer" env IRONPET_SCHEMA=0 "$here/check_schema.sh" ./IronPetHost
expect_fail "different" "IRONPET_SCHEMA is 6 but the bundled server's schema is 7" env IRONPET_SCHEMA=6 "$here/check_schema.sh" ./IronPetHost
expect_fail "host prints text" "not a positive integer" env FAKE_SCHEMA=dev IRONPET_SCHEMA=7 "$here/check_schema.sh" ./IronPetHost

# The Linux build stops before cargo runs.
expect_fail "build, unset" "not set" env -u IRONPET_SCHEMA bash -c "CARGO='$work/cargo' '$here/linux/build_app.sh' '$work/IronPetHost'"
expect_fail "build, different" "is 6 but" env IRONPET_SCHEMA=6 bash -c "CARGO='$work/cargo' '$here/linux/build_app.sh' '$work/IronPetHost'"
test ! -e cargo.log
echo "ok   cargo did not run after a failed check"

IRONPET_SCHEMA=7 build > /dev/null
grep -q 'cargo build --release -p ironpet-desktop -p ironpet-front --locked' cargo.log
echo "ok   cargo builds the app and the front when the schema matches"
