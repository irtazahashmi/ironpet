#!/usr/bin/env bash
# Checks check_schema.sh and linux/build_app.sh with a fake IronPetHost and a fake cargo.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

printf '#!/usr/bin/env bash\n[ "$1" = --schema-version ] && [ -z "${FAKE_FAIL:-}" ] || exit 1; echo "${FAKE_SCHEMA-7}"\n' > IronPetHost
printf '#!/usr/bin/env bash\necho "cargo $*" >> "%s/cargo.log"\n' "$work" > cargo
chmod +x IronPetHost cargo

expect_fail() { # <label> <text the reason holds> <command...>
  local label="$1" reason="$2"; shift 2
  if "$@" 2> err > /dev/null; then echo "FAIL: $label did not fail" >&2; exit 1; fi
  if [ "$(wc -l < err | tr -d ' ')" != 1 ] || ! grep -q "$reason" err; then echo "FAIL: $label reason: $(cat err)" >&2; exit 1; fi
  echo "ok   $label"
}

build() { CARGO="$work/cargo" "$here/linux/build_app.sh" "$work/IronPetHost"; }


[ "$(env -u IRONPET_SCHEMA "$here/check_schema.sh" ./IronPetHost)" = 7 ]
[ "$(IRONPET_SCHEMA= "$here/check_schema.sh" ./IronPetHost)" = 7 ]
[ "$(IRONPET_SCHEMA=7 "$here/check_schema.sh" ./IronPetHost)" = 7 ]
echo "ok   an unset or matching IRONPET_SCHEMA gives the host's number"
expect_fail "host fails" "failed" env FAKE_FAIL=1 "$here/check_schema.sh" ./IronPetHost
expect_fail "host prints text, unset" "not a positive integer" env -u IRONPET_SCHEMA FAKE_SCHEMA=dev "$here/check_schema.sh" ./IronPetHost
expect_fail "non-numeric" "not a positive integer" env IRONPET_SCHEMA=abc "$here/check_schema.sh" ./IronPetHost
expect_fail "zero" "not a positive integer" env IRONPET_SCHEMA=0 "$here/check_schema.sh" ./IronPetHost
expect_fail "different" "IRONPET_SCHEMA is 6 but the bundled server's schema is 7" env IRONPET_SCHEMA=6 "$here/check_schema.sh" ./IronPetHost
expect_fail "host prints text" "not a positive integer" env FAKE_SCHEMA=dev IRONPET_SCHEMA=7 "$here/check_schema.sh" ./IronPetHost
expect_fail "host prints two numbers" "not a positive integer" env -u IRONPET_SCHEMA FAKE_SCHEMA="7 8" "$here/check_schema.sh" ./IronPetHost

# The Linux build stops before cargo runs.
expect_fail "build, host fails" "failed" env -u IRONPET_SCHEMA FAKE_FAIL=1 bash -c "CARGO='$work/cargo' '$here/linux/build_app.sh' '$work/IronPetHost'"
expect_fail "build, different" "is 6 but" env IRONPET_SCHEMA=6 bash -c "CARGO='$work/cargo' '$here/linux/build_app.sh' '$work/IronPetHost'"
test ! -e cargo.log
echo "ok   cargo did not run after a failed check"

cat > cargo <<SH
#!/usr/bin/env bash
echo "cargo \$* schema=\${IRONPET_SCHEMA-unset}" >> "$work/cargo.log"
SH
(unset IRONPET_SCHEMA; build > /dev/null)
grep -q 'schema=7' cargo.log
echo "ok   an unset IRONPET_SCHEMA reaches cargo as the host's number"
IRONPET_SCHEMA=7 build > /dev/null
grep -q 'cargo build --release -p ironpet-desktop -p ironpet-front --locked' cargo.log
grep -q 'cargo build --release -p ironpet-speech --locked' cargo.log
if grep -q 'ironpet-desktop.*ironpet-speech' cargo.log; then echo "FAIL: the app and the helper share one cargo call, which turns ONNX Runtime on in the app" >&2; exit 1; fi
echo "ok   cargo builds the app and the front, then the speech helper alone, when the schema matches"
