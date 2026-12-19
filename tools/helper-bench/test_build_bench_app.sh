#!/usr/bin/env bash
# Checks build_bench_app.sh with stubbed codesign, pgrep and bundle.sh in a temporary folder: no keychain, no signing, no app is
# touched. Run it from anywhere: tools/helper-bench/test_build_bench_app.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

fail=0
check() { if [ "$2" != "$3" ]; then echo "FAIL: $1: got '$2', want '$3'"; fail=1; fi; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
REQ='identifier "dev.ironpet.bench" and certificate leaf = H"abc"'

# codesign: `-d -r-` prints the requirement saved in the bundle's .req file, as the real one does on stderr; --verify passes.
cat > "$work/bin/codesign" <<'STUB'
#!/bin/bash
if [ "$1" = "-d" ]; then echo "Executable=/x" >&2; echo "designated => $(cat "${@: -1}/.req")" >&2; exit 0; fi
exit 0
STUB
printf '#!/bin/bash\nexit 1\n' > "$work/bin/pgrep"
# bundle.sh stand-in: writes a "built" bundle with the requirement STUB_REQ, or exits with STUB_BUNDLE_EXIT.
cat > "$work/bundle.sh" <<'STUB'
#!/bin/bash
[ -n "${STUB_BUNDLE_EXIT:-}" ] && exit "$STUB_BUNDLE_EXIT"
rm -rf "$BENCH_BUILT_APP"; mkdir -p "$BENCH_BUILT_APP/Contents"
echo "new" > "$BENCH_BUILT_APP/Contents/marker"
echo "$STUB_REQ" > "$BENCH_BUILT_APP/.req"
echo "$IRONPET_BUNDLE_ID|$IRONPET_APP_NAME|$IRONPET_SIGN_IDENTITY|$IRONPET_SIGN_STRICT" > "$BENCH_BUILT_APP/Contents/env"
STUB
chmod +x "$work"/bin/* "$work/bundle.sh"
export PATH="$work/bin:$PATH"

stub="$work/stub/IronPet Bench.app"
mkdir -p "$stub/Contents"
echo "old" > "$stub/Contents/marker"; echo "stale" > "$stub/Contents/stale"; echo "$REQ" > "$stub/.req"
cat > "$work/bench.env" <<ENV
BENCH_BUNDLE_ID=dev.ironpet.bench
BENCH_APP_PATH="$stub"
BENCH_SIGN_IDENTITY=ironpet-dev
BENCH_REQUIREMENT='$REQ'
ENV
export BENCH_ENV="$work/bench.env" BENCH_BUILT_APP="$work/built/IronPet Bench.app" BENCH_BUNDLE_SCRIPT="$work/bundle.sh" BENCH_BUILD_PREFIX="env --"

run() { "$here/build_bench_app.sh" >"$work/out" 2>"$work/err"; echo $?; }

# S690: a build with the same bundle id and identity replaces the stub's contents in place and keeps its requirement.
check "same requirement status" "$(STUB_REQ="$REQ" run)" "0"
check "contents replaced" "$(cat "$stub/Contents/marker")" "new"
check "stale file removed" "$([ -e "$stub/Contents/stale" ] && echo present || echo gone)" "gone"
check "requirement kept" "$(cat "$stub/.req")" "$REQ"
check "build gets the bench names" "$(cat "$stub/Contents/env")" "dev.ironpet.bench|IronPet Bench|ironpet-dev|1"

# Another identity or bundle id (another requirement): stops with the differs message, stub untouched.
echo "old" > "$stub/Contents/marker"
check "other requirement status" "$(STUB_REQ='identifier "dev.other" and certificate leaf = H"zzz"' run)" "3"
check "differs message" "$(grep -c 'signature differs from the granted app' "$work/err")" "1"
check "stub untouched" "$(cat "$stub/Contents/marker")" "old"

# A locked keychain: bundle.sh's exit 4 passes through and the stub is untouched.
check "locked keychain status" "$(STUB_BUNDLE_EXIT=4 run)" "4"
check "stub untouched after lock" "$(cat "$stub/Contents/marker")" "old"

# A setup file with a missing field, and no stub, are usage errors.
grep -v BENCH_SIGN_IDENTITY "$work/bench.env" > "$work/partial.env"
check "missing field" "$(BENCH_ENV="$work/partial.env" run)" "2"
check "missing stub" "$(BENCH_ENV="$work/none.env" run)" "2"

if [ "$fail" = 0 ]; then echo "ok: build_bench_app"; fi
exit "$fail"
