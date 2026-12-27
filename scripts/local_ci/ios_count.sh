#!/usr/bin/env bash
# Fails when tests of a target did not run. Called as: ios_count.sh <xctestrun> <target> <results folder> <name> <result bundle>
# Enumerates the tests of the built target and compares them with the test cases in the result bundle. A missing bundle, zero tests, or
# an enumerated test with no result (a crash, a timeout, a simulator that died) exits 1, even when xcodebuild exited 0.
# A test that skipped itself (XCTSkip) has a result and counts as run. A passed run is never reported for tests that did not run.
set -uo pipefail
XCTESTRUN=$1 TARGET=$2 RESULTS=$3 NAME=$4 BUNDLE=$5
HERE=$(cd "$(dirname "$0")" && pwd)
[ -d "$BUNDLE" ] || { echo "$NAME: no result bundle at $BUNDLE, so no test ran"; exit 1; }
if ! simslot -- xcodebuild test-without-building -xctestrun "$XCTESTRUN" -only-testing:"$TARGET" \
  -enumerate-tests -test-enumeration-style flat -test-enumeration-format json \
  -test-enumeration-output-path "$RESULTS/$NAME-enumeration.json" > "$RESULTS/$NAME-enumerate.log" 2>&1; then
  tail -n 30 "$RESULTS/$NAME-enumerate.log"; echo "$NAME: enumerating the tests failed"; exit 1
fi
xcrun xcresulttool get test-results tests --path "$BUNDLE" > "$RESULTS/$NAME-tests.json" 2> /dev/null || { echo "$NAME: the result bundle is unreadable"; exit 1; }
python3 "$HERE/ios_shards.py" verify "$RESULTS/$NAME-enumeration.json" "$RESULTS/$NAME-tests.json"
