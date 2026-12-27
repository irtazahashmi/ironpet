#!/usr/bin/env bash
# The "test" job of ci.yml (Mac): swift build, swift test, the bundle with its three checks, "Check scripts".
# Called as: mac.sh <checkout> <log folder> <commit>. Mirrors .github/workflows/ci.yml, see workflows.sha.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
lc_init mac "$1" "$2" "$3"
lc_dev_dir MAC

lc_info "swift" "$(swift --version 2>&1 | head -1)"
lc_sh "Toolchain" "$LC_CHECKOUT" 'sw_vers; swift --version'

# The .build folder stays between runs, like CI's cache. A swift or Xcode change makes SwiftPM rebuild what it must.
build_ok=true tests_ok=true
lc_sh "Build" "$LC_CHECKOUT" 'buildslot -- swift build' 3600 || build_ok=false

if [ "$build_ok" = true ]; then
  # SWIFT_BACKTRACE prints the crashing thread's stack when a test dies with a signal.
  lc_sh "Unit tests" "$LC_CHECKOUT" 'SWIFT_BACKTRACE=enable=yes,interactive=no buildslot -- swift test' 3600 || tests_ok=false
  lc_failing_from_log "$LC_LAST_LOG"
else
  # CI runs "swift test" after a failed "swift build" too and it fails the same way, so it would only repeat the error.
  lc_skip_step "Unit tests" "the build failed"
  tests_ok=false
fi

if [ "$tests_ok" = false ]; then
  lc_sh "Crash reports" "$LC_CHECKOUT" '
    for f in $(ls -t ~/Library/Logs/DiagnosticReports/*xctest* /Library/Logs/DiagnosticReports/*xctest* 2>/dev/null | head -3); do
      echo "== $f"
      head -c 100000 "$f"
      echo
    done
  ' || true
fi

# CI runs these two only when the tests passed (no `if:` on the steps), so they are skipped after a failed build or test step.
if [ "$tests_ok" = true ]; then
  lc_sh "Bundle the app (ad-hoc signed, includes the generated sprite sheet)" "$LC_CHECKOUT" '
    ./scripts/bundle.sh
    test -f build/IronPet.app/Contents/Resources/spritesheet.png
    codesign --verify --verbose build/IronPet.app
    ./scripts/check_adapters.sh build/IronPet.app
  '

  lc_sh "Check scripts" "$LC_CHECKOUT" '
    for script in scripts/*.sh; do bash -n "$script"; done
    python3 -m py_compile scripts/e2e.py scripts/gen_agent_catalog.py scripts/ios_revoke_certificates.py scripts/power_bench.py scripts/main_thread_bench.py scripts/main_thread_bench_ios.py
    scripts/test_bundle_vars.sh
    tools/helper-bench/test_build_bench_app.sh
    python3 -m unittest discover -s tools/helper-bench -p '"'"'test_bench.py'"'"'
    python3 -m unittest scripts/test_power_bench.py scripts/test_main_thread_bench.py
    for t in scripts/test_local_ci*.sh; do "$t" || exit 1; done
  '

else
  lc_skip_step "Bundle the app" "an earlier step failed"
  lc_skip_step "Check scripts" "an earlier step failed"
fi

lc_finish auto
