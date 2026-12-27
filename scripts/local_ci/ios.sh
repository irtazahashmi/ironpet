#!/usr/bin/env bash
# The "ios" job of ci.yml: XcodeGen, build for testing, the watch build, the unit tests and the whole UI test target, on one simulator.
# Called as: ios.sh <checkout> <log folder> <commit>. Mirrors .github/workflows/ci.yml, see workflows.sha.
#
# CI boots a simulator in the background and passes -destination. Here simslot picks a simulator slot and adds the destination itself
# (an iPhone 17 on iOS 26.5, cloned from its golden image), so no step names a simulator.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
lc_init ios "$1" "$2" "$3"
lc_dev_dir IOS

DD="$LC_WORK/dd" DD_WATCH="$LC_WORK/dd-watch" RESULTS="$LC_LOG"
lc_info "xcode" "$(xcodebuild -version 2>&1 | tr '\n' ' ')"

build_ok=true
lc_sh "Generate the project" "$LC_CHECKOUT/iOS" 'xcodegen generate' || build_ok=false

if [ "$build_ok" = true ]; then
  lc_sh "Build for testing" "$LC_CHECKOUT" "
    buildslot -- xcodebuild build-for-testing -project iOS/IronPetRemote.xcodeproj -scheme IronPetRemote \\
      -destination 'generic/platform=iOS Simulator' -derivedDataPath '$DD' \\
      CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_IDENTITY=-
  " 7200 || build_ok=false
else
  lc_skip_step "Build for testing" "the project was not generated"
fi

# No watchOS simulator runtime is installed, so this builds for the generic destination and runs nothing.
if [ "$build_ok" = true ]; then
  lc_sh "Build the watch app" "$LC_CHECKOUT" "
    buildslot -- xcodebuild build -project iOS/IronPetRemote.xcodeproj -scheme IronPetWatch \\
      -destination 'generic/platform=watchOS Simulator' -derivedDataPath '$DD_WATCH' \\
      CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_IDENTITY=-
  "
else
  lc_skip_step "Build the watch app" "the build failed"
fi

if [ "$build_ok" = true ]; then
  rm -rf "$RESULTS/unit.xcresult" "$RESULTS/ui.xcresult"
  lc_sh "Unit tests" "$LC_CHECKOUT" "
    xctestrun=\$(find '$DD/Build/Products' -maxdepth 1 -name '*.xctestrun')
    test -f \"\$xctestrun\"
    simslot -- xcodebuild test-without-building -xctestrun \"\$xctestrun\" \\
      -resultBundlePath '$RESULTS/unit.xcresult' \\
      -retry-tests-on-failure -test-iterations 2 \\
      -only-testing:IronPetRemoteTests
  " 3600
  lc_failing_from_xcresult "$RESULTS/unit.xcresult"

  # Runs after a failed unit step too, so one run reports both. It does not run when the build failed.
  lc_sh "UI tests" "$LC_CHECKOUT" "
    xctestrun=\$(find '$DD/Build/Products' -maxdepth 1 -name '*.xctestrun')
    simslot -- xcodebuild test-without-building -xctestrun \"\$xctestrun\" \\
      -resultBundlePath '$RESULTS/ui.xcresult' \\
      -retry-tests-on-failure -test-iterations 2 \\
      -only-testing:IronPetRemoteUITests 2>&1 | perl -pe 'BEGIN { \$| = 1; \$t = time } printf \"[+%4ds] \", time - \$t'
  " 5220
  lc_failing_from_xcresult "$RESULTS/ui.xcresult"
else
  lc_skip_step "Unit tests" "the build failed"
  lc_skip_step "UI tests" "the build failed"
fi

lc_finish auto
