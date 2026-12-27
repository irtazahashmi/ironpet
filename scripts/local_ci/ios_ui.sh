#!/usr/bin/env bash
# The "UI tests" step of the ios part: the whole IronPetRemoteUITests target, split into shards that run at the same time.
# Called as: ios_ui.sh <checkout> <derived data> <results folder> <shards> <durations file>
#
# Every shard is one `simslot -- xcodebuild test-without-building` on its own simulator slot, all from the one build. Without a
# free slot a shard waits, like any simslot job. No shard names a simulator. The classes are enumerated from the built bundle, then
# balanced with the class times of the last run (ios_shards.py). Nothing lists classes by hand.
#
# Writes in the results folder: ui-enumeration.json, ui-plan.json, ui-shard-<k>.log and .xcresult, ui-shards.tsv
# (shard, exit code, seconds, estimated seconds, classes) for the report. Exit code 0 only when every shard passed and every
# enumerated class has a result in exactly one shard.
set -uo pipefail
CHECKOUT=$1 DD=$2 RESULTS=$3 SHARDS=$4 DURATIONS=$5
HERE=$(cd "$(dirname "$0")" && pwd)
PLANNER=(python3 "$HERE/ios_shards.py")
TARGET=IronPetRemoteUITests

case "$SHARDS" in '' | *[!0-9]*) echo "IOS_UI_SHARDS must be a whole number of 1 or more, not '$SHARDS'"; exit 1 ;; esac
[ "$SHARDS" -ge 1 ] || { echo "IOS_UI_SHARDS must be 1 or more, not '$SHARDS'"; exit 1; }

xctestrun=$(find "$DD/Build/Products" -maxdepth 1 -name '*.xctestrun' | head -n 1)
[ -f "$xctestrun" ] || { echo "no .xctestrun under $DD/Build/Products: the build did not produce one"; exit 1; }
cd "$CHECKOUT" || exit 1
: "${RESULTS:?}"

# The classes of the built bundle, compared with the classes in the sources. A difference fails the step.
rm -f "$RESULTS"/ui-shard-*.log "$RESULTS"/ui-shards.tsv "$RESULTS/ui-enumeration.json"
rm -rf "$RESULTS"/ui-shard-*.xcresult "$RESULTS"/ui-shard-*.json
echo "--- enumerate the test classes of the built bundle"
if ! simslot -- xcodebuild test-without-building -xctestrun "$xctestrun" -only-testing:$TARGET \
  -enumerate-tests -test-enumeration-style flat -test-enumeration-format json \
  -test-enumeration-output-path "$RESULTS/ui-enumeration.json" > "$RESULTS/ui-enumerate.log" 2>&1; then
  tail -n 30 "$RESULTS/ui-enumerate.log"
  echo "enumerating the tests failed"
  exit 1
fi
"${PLANNER[@]}" enumerated "$RESULTS/ui-enumeration.json" > "$RESULTS/ui-classes.txt" || exit 1
if ! "${PLANNER[@]}" compare "iOS/$TARGET" "$RESULTS/ui-enumeration.json"; then
  echo "the classes in the built bundle and in iOS/$TARGET/*.swift differ, see above"
  exit 1
fi
echo "$(wc -l < "$RESULTS/ui-classes.txt" | tr -d ' ') classes"

"${PLANNER[@]}" plan "$SHARDS" "$RESULTS/ui-classes.txt" "$DURATIONS" > "$RESULTS/ui-plan.json" || exit 1
count=$(jq '.shards | length' "$RESULTS/ui-plan.json")
echo "--- $count shard(s); a class with no recorded time counts as the median, $(jq -r .median "$RESULTS/ui-plan.json") s; unknown: $(jq -r '.unknown | length' "$RESULTS/ui-plan.json")"
for k in $(seq 1 "$count"); do
  echo "shard $k, about $(jq -r ".shards[$((k - 1))].estimate" "$RESULTS/ui-plan.json") s: $(jq -r ".shards[$((k - 1))].classes | join(\" \")" "$RESULTS/ui-plan.json")"
done

run_shard() { # run_shard <k>: one simslot job, its output prefixed with the shard and the seconds since the shard started
  local k=$1 args=() c start rc
  while IFS= read -r c; do args+=("-only-testing:$TARGET/$c"); done < <(jq -r ".shards[$((k - 1))].classes[]" "$RESULTS/ui-plan.json")
  start=$(date +%s)
  simslot -- xcodebuild test-without-building -xctestrun "$xctestrun" \
    -resultBundlePath "$RESULTS/ui-shard-$k.xcresult" -retry-tests-on-failure -test-iterations 2 "${args[@]}" 2>&1 |
    perl -pe 'BEGIN { $| = 1; $t = time } printf "[+%4ds] ", time - $t' | tee "$RESULTS/ui-shard-$k.log" | perl -pe "BEGIN { \$| = 1 } s/^/[shard $k] /"
  rc=${PIPESTATUS[0]}
  printf '%s\t%s\t%s\n' "$k" "$rc" "$(($(date +%s) - start))" > "$RESULTS/ui-shard-$k.rc"
}

pids=()
# Killing a shard's subshell alone would leave its simslot and xcodebuild running on a slot, so kill the children first.
stop_shards() { local p; for p in "${pids[@]}"; do pkill -TERM -P "$p" 2> /dev/null; kill "$p" 2> /dev/null; done; }
trap 'stop_shards; exit 130' INT TERM
for k in $(seq 1 "$count"); do
  run_shard "$k" &
  pids+=($!)
done
wait "${pids[@]}"

# One line per shard for the report, and the verdict.
failed=0
: > "$RESULTS/ui-shards.tsv"
echo "--- shards"
for k in $(seq 1 "$count"); do
  rc=1 secs=0
  if [ -f "$RESULTS/ui-shard-$k.rc" ]; then IFS=$'\t' read -r _ rc secs < "$RESULTS/ui-shard-$k.rc"; fi
  [ "$rc" -eq 0 ] || failed=1
  est=$(jq -r ".shards[$((k - 1))].estimate" "$RESULTS/ui-plan.json")
  classes=$(jq -r ".shards[$((k - 1))].classes | join(\" \")" "$RESULTS/ui-plan.json")
  printf '%s\t%s\t%s\t%s\t%s\n' "$k" "$rc" "$secs" "$est" "$classes" >> "$RESULTS/ui-shards.tsv"
  echo "shard $k: $([ "$rc" -eq 0 ] && echo passed || echo "FAILED, exit $rc") in $secs s (estimated $est s): $classes"
done

# Every enumerated test must have a result, once. A shard that crashed, timed out or lost its simulator leaves tests with no result
# (or no bundle at all), and that fails the step even when xcodebuild exited 0. Zero tests fails too.
tests_files=()
for k in $(seq 1 "$count"); do
  b="$RESULTS/ui-shard-$k.xcresult"
  if [ -d "$b" ] && xcrun xcresulttool get test-results tests --path "$b" > "$RESULTS/ui-shard-$k.json" 2> /dev/null; then
    tests_files+=("$RESULTS/ui-shard-$k.json")
  else
    echo "shard $k left no readable result bundle"
    failed=1
  fi
done
if [ ${#tests_files[@]} -gt 0 ]; then
  if "${PLANNER[@]}" verify "$RESULTS/ui-enumeration.json" "${tests_files[@]}"; then
    # Times from a run with a missing test would skew the next plan, so only a complete run is recorded.
    "${PLANNER[@]}" record "$DURATIONS" "${tests_files[@]}" || echo "could not write $DURATIONS"
  else
    failed=1
  fi
fi
[ "$failed" -eq 0 ] && echo "every enumerated test ran once across the shards" || echo "the UI tests failed, see above"
exit "$failed"
