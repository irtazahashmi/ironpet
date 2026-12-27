#!/usr/bin/env bash
# The "ios" job of ci.yml: XcodeGen, build for testing, the watch build, the unit tests and the whole UI test target. CI runs the UI tests
# on one simulator. Here they run in IOS_UI_SHARDS shards on separate simulators, see ios_ui.sh.
# Called as: ios.sh <checkout> <log folder> <commit>. Mirrors .github/workflows/ci.yml, see workflows.sha.
#
# CI boots a simulator in the background and passes -destination. Here simslot picks a simulator slot and adds the destination itself
# (an iPhone 17 on iOS 26.5, cloned from its golden image), so no step names a simulator.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
HERE=$(cd "$(dirname "$0")" && pwd)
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
  rm -rf "$RESULTS/unit.xcresult"
  lc_sh "Unit tests" "$LC_CHECKOUT" "
    xctestrun=\$(find '$DD/Build/Products' -maxdepth 1 -name '*.xctestrun')
    test -f \"\$xctestrun\"
    simslot -- xcodebuild test-without-building -xctestrun \"\$xctestrun\" \\
      -resultBundlePath '$RESULTS/unit.xcresult' \\
      -retry-tests-on-failure -test-iterations 2 \\
      -only-testing:IronPetRemoteTests
  " 3600
  lc_failing_from_xcresult "$RESULTS/unit.xcresult"
  # xcodebuild can exit 0 with tests missing (a crash, a lost simulator). Every enumerated test must have a result.
  lc_sh "Unit tests ran" "$LC_CHECKOUT" "xctestrun=\$(find '$DD/Build/Products' -maxdepth 1 -name '*.xctestrun' | head -n 1); '$HERE/ios_count.sh' \"\$xctestrun\" IronPetRemoteTests '$RESULTS' unit '$RESULTS/unit.xcresult'" 3600

  # Runs after a failed unit step too, so one run reports both. It does not run when the build failed. The whole IronPetRemoteUITests
  # target runs split into IOS_UI_SHARDS shards (default 2, set in the local config), each on its own simslot simulator, from the one
  # build. ios_ui.sh does the enumerating, planning and checking.
  shards=${IOS_UI_SHARDS:-2}
  lc_sh "UI tests" "$LC_CHECKOUT" "'$HERE/ios_ui.sh' '$LC_CHECKOUT' '$DD' '$RESULTS' '$shards' '$LC_CACHE/ios-ui-durations.json'" 5220
  if [ -f "$RESULTS/ui-shards.tsv" ]; then
    lc_info "ui shards" "$shards requested, $(wc -l < "$RESULTS/ui-shards.tsv" | tr -d ' ') run"
    while IFS=$'\t' read -r k rc secs est classes; do
      lc_info "ui shard $k" "$([ "$rc" -eq 0 ] && echo passed || echo "failed, exit $rc"), $secs s (estimated $est s): $classes"
    done < "$RESULTS/ui-shards.tsv"
  fi
  for bundle in "$RESULTS"/ui-shard-*.xcresult; do lc_failing_from_xcresult "$bundle"; done
else
  lc_skip_step "Unit tests" "the build failed"
  lc_skip_step "UI tests" "the build failed"
fi

lc_finish auto
