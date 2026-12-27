#!/usr/bin/env bash
# Checks the shard planner of the iPhone part (scripts/local_ci/ios_shards.py) with fake class lists, fake times and fake result
# files. No builds, no simulators. Run it from anywhere: ./scripts/test_local_ci_ios.sh
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
check() { # check <description> <condition...>
  local what=$1; shift
  if ! "$@"; then echo "FAIL: $what"; fail=1; fi
}
P=(python3 scripts/local_ci/ios_shards.py)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for f in scripts/local_ci/ios.sh scripts/local_ci/ios_ui.sh scripts/local_ci/ios_count.sh; do check "$f parses" bash -n "$f"; done

# ---- scan: direct XCTestCase classes, classes that derive from one in another file, and no other classes.
mkdir -p "$tmp/src"
cat > "$tmp/src/A.swift" <<'SWIFT'
import XCTest
final class AUITests: XCTestCase {}
class BaseUITests: XCTestCase {}
final class Helper: NSObject {}
    final class IndentedUITests : XCTestCase {}
SWIFT
cat > "$tmp/src/B.swift" <<'SWIFT'
final class ChildUITests: BaseUITests {}
public final class GrandChildUITests: ChildUITests {}
final class Unrelated: SomethingElse {}
SWIFT
check "scan finds XCTestCase classes and their children" test "$("${P[@]}" scan "$tmp/src" | tr '\n' ' ')" = "AUITests BaseUITests ChildUITests GrandChildUITests IndentedUITests "

# ---- enumerated and compare.
cat > "$tmp/enum.json" <<'JSON'
{"errors": [], "values": [{"disabledTests": [], "enabledTests": [
 {"identifier": "UITarget/AUITests/testOne()"}, {"identifier": "UITarget/AUITests/testTwo()"},
 {"identifier": "UITarget/BaseUITests/testOne()"}, {"identifier": "UITarget/ChildUITests/testOne()"},
 {"identifier": "UITarget/GrandChildUITests/testOne()"}, {"identifier": "UITarget/IndentedUITests/testOne()"}]}]}
JSON
check "enumerated lists each class once" test "$("${P[@]}" enumerated "$tmp/enum.json" | tr '\n' ' ')" = "AUITests BaseUITests ChildUITests GrandChildUITests IndentedUITests "
check "compare passes when both agree" "${P[@]}" compare "$tmp/src" "$tmp/enum.json"
cat > "$tmp/src/C.swift" <<'SWIFT'
final class AddedInACommitUITests: XCTestCase {}
SWIFT
out=$("${P[@]}" compare "$tmp/src" "$tmp/enum.json" 2>&1); rc=$?
check "compare fails for a class that is not in the built bundle" test "$rc" -eq 1
check "compare names the class" grep -q "AddedInACommitUITests is in the sources" <<< "$out"
rm "$tmp/src/C.swift"
sed -i.bak 's/"identifier": "UITarget\/BaseUITests\/testOne()"/"identifier": "UITarget\/GoneUITests\/testOne()"/' "$tmp/enum.json"
out=$("${P[@]}" compare "$tmp/src" "$tmp/enum.json" 2>&1); rc=$?
check "compare fails for a built class the scan misses" test "$rc" -eq 1
check "compare names it" grep -q "GoneUITests is in the built" <<< "$out"

# ---- plan: balanced by time, every class once, a new class lands in a shard without a list, an unknown class gets the median.
printf '%s\n' A B C D E F G > "$tmp/classes.txt"
echo '{"A": 100, "B": 90, "C": 60, "D": 50, "E": 40, "F": 10}' > "$tmp/durations.json"
plan=$("${P[@]}" plan 2 "$tmp/classes.txt" "$tmp/durations.json")
check "plan has 2 shards" test "$(jq '.shards | length' <<< "$plan")" -eq 2
check "plan puts every class in exactly one shard" test "$(jq -r '[.shards[].classes[]] | sort | join(" ")' <<< "$plan")" = "A B C D E F G"
# median of 100 90 60 50 40 10 is 55. Longest first: A100 B90 C60 G55 D50 E40 F10.
check "G, new and unknown, gets the median" test "$(jq '.median == 55' <<< "$plan")" = "true"
check "G is listed as unknown" test "$(jq -r '.unknown | join(" ")' <<< "$plan")" = "G"
check "the shards differ by at most the longest class" test "$(jq '[.shards[].estimate] | max - min < 100' <<< "$plan")" = "true"
check "the estimates add up to the total" test "$(jq '[.shards[].estimate] | add' <<< "$plan")" = "405"
plan3=$("${P[@]}" plan 3 "$tmp/classes.txt" "$tmp/durations.json")
check "3 shards hold every class once" test "$(jq -r '[.shards[].classes[]] | sort | join(" ")' <<< "$plan3")" = "A B C D E F G"
check "3 shards are balanced: the longest is at most 150" test "$(jq '[.shards[].estimate] | max <= 150' <<< "$plan3")" = "true"
plan1=$("${P[@]}" plan 1 "$tmp/classes.txt" "$tmp/durations.json")
check "1 shard holds everything" test "$(jq '.shards | length' <<< "$plan1")" -eq 1
plan9=$("${P[@]}" plan 9 "$tmp/classes.txt" "$tmp/durations.json")
check "more shards than classes gives one class per shard at most" test "$(jq '[.shards[].classes | length] | max' <<< "$plan9")" -eq 1
planx=$("${P[@]}" plan 2 "$tmp/classes.txt" "$tmp/nonexistent.json")
check "no durations file gives a plan with all classes unknown" test "$(jq '.unknown | length' <<< "$planx")" -eq 7
check "the plan is the same twice" test "$plan" = "$("${P[@]}" plan 2 "$tmp/classes.txt" "$tmp/durations.json")"

# ---- record and verify, on files shaped like `xcrun xcresulttool get test-results tests`.
tests_json() { # tests_json <class:seconds[:result]>...: two test cases per class, t1() takes the seconds
  local nodes="" sep="" c s r rest
  for pair in "$@"; do
    c=${pair%%:*}; rest=${pair#*:}; s=${rest%%:*}; r=Passed; [ "$rest" = "$s" ] || r=${rest#*:}
    nodes+="$sep{\"nodeType\":\"Test Suite\",\"name\":\"$c\",\"children\":[{\"nodeType\":\"Test Case\",\"name\":\"t1()\",\"nodeIdentifier\":\"$c/t1()\",\"result\":\"$r\",\"durationInSeconds\":$s},{\"nodeType\":\"Test Case\",\"name\":\"t2()\",\"nodeIdentifier\":\"$c/t2()\",\"result\":\"Passed\",\"durationInSeconds\":1.5}]}"
    sep=","
  done
  echo "{\"testNodes\":[{\"nodeType\":\"Test Plan\",\"name\":\"P\",\"children\":[{\"nodeType\":\"UI test bundle\",\"name\":\"UITarget\",\"children\":[$nodes]}]}]}"
}
enum_json() { # enum_json <class>...: two enumerated tests per class
  local ids="" sep="" c
  for c in "$@"; do ids+="$sep{\"identifier\":\"UITarget/$c/t1()\"},{\"identifier\":\"UITarget/$c/t2()\"}"; sep=","; done
  echo "{\"errors\":[],\"values\":[{\"disabledTests\":[],\"enabledTests\":[$ids]}]}"
}
tests_json A:10 B:20 > "$tmp/s1.json"
tests_json C:30 > "$tmp/s2.json"
enum_json A B C > "$tmp/e3.json"
enum_json A B > "$tmp/e2.json"
check "verify passes when every test ran once" "${P[@]}" verify "$tmp/e3.json" "$tmp/s1.json" "$tmp/s2.json"
out=$("${P[@]}" verify "$tmp/e3.json" "$tmp/s1.json" 2>&1); rc=$?
check "verify fails when a shard left no result for a class" test "$rc" -eq 1
check "verify names the missing class" grep -q "2 test(s) of C did not run" <<< "$out"
out=$("${P[@]}" verify "$tmp/e3.json" "$tmp/s1.json" "$tmp/s1.json" "$tmp/s2.json" 2>&1); rc=$?
check "verify fails when a test ran twice" test "$rc" -eq 1
check "verify names the repeated test" grep -q "A/t1() ran in more than one shard" <<< "$out"
out=$("${P[@]}" verify "$tmp/e2.json" "$tmp/s1.json" "$tmp/s2.json" 2>&1); rc=$?
check "verify fails for a test that ran and was not enumerated" test "$rc" -eq 1
check "verify names it" grep -q "C/t1() ran but is not" <<< "$out"
echo '{"testNodes":[]}' > "$tmp/none.json"
out=$("${P[@]}" verify "$tmp/e3.json" "$tmp/none.json" 2>&1); rc=$?
check "verify fails when zero tests ran" test "$rc" -eq 1
check "verify says no test ran" grep -q "no test ran" <<< "$out"
echo '{"errors":[],"values":[]}' > "$tmp/noenum.json"
check "verify fails when the bundle lists no tests" test "$("${P[@]}" verify "$tmp/noenum.json" "$tmp/s1.json" > /dev/null 2>&1; echo $?)" -eq 1
tests_json A:10:Skipped B:20 > "$tmp/s4.json"
out=$("${P[@]}" verify "$tmp/e2.json" "$tmp/s4.json" 2>&1); rc=$?
check "a test that skipped itself counts as run" test "$rc" -eq 0
check "the skipped count is shown" grep -q "1 of them skipped" <<< "$out"

"${P[@]}" record "$tmp/new/durations.json" "$tmp/s1.json" "$tmp/s2.json"
check "record sums the test cases of a class" test "$(jq -c '[.A, .B, .C]' "$tmp/new/durations.json")" = "[11.5,21.5,31.5]"
tests_json A:50 > "$tmp/s3.json"
"${P[@]}" record "$tmp/new/durations.json" "$tmp/s3.json"
check "record replaces a class and keeps the others" test "$(jq -c '[.A, .B, .C]' "$tmp/new/durations.json")" = "[51.5,21.5,31.5]"

# ---- ios_ui.sh end to end, with a fake simslot and xcrun on the PATH. FAKE_MODE picks what the shard that has class C does:
#   ok (default)  every shard passes
#   fail          a test of C fails and xcodebuild exits 65
#   crash         the shard exits 1 and writes no result bundle, as when its simulator died
#   drop          the shard exits 0 but its bundle has no result for the tests of C (a timeout or a lost run)
#   noexit        every shard exits 0 with an empty bundle (zero tests)
BIN=$tmp/bin
mkdir -p "$BIN" "$tmp/checkout/iOS/IronPetRemoteUITests" "$tmp/dd/Build/Products"
touch "$tmp/dd/Build/Products/Fake.xctestrun"
for c in A B C D; do echo "final class ${c}UITests: XCTestCase {}" > "$tmp/checkout/iOS/IronPetRemoteUITests/$c.swift"; done
enum_json AUITests BUITests CUITests DUITests > "$tmp/fake-enum.json"
cat > "$BIN/simslot" <<'FAKE'
#!/usr/bin/env bash
# simslot -- xcodebuild test-without-building -xctestrun X [-enumerate-tests ... -test-enumeration-output-path P] [-resultBundlePath B] [-only-testing:T/C]...
shift 2
out="" bundle="" classes=()
while [ $# -gt 0 ]; do
  case "$1" in
    -test-enumeration-output-path) out=$2; shift ;;
    -resultBundlePath) bundle=$2; shift ;;
    -only-testing:*/*) classes+=("${1#*/}") ;;
  esac
  shift
done
if [ -n "$out" ]; then cp "$FAKE_ENUM" "$out"; exit 0; fi
mode=${FAKE_MODE:-ok} has_c=false rc=0
for c in "${classes[@]}"; do [ "$c" = CUITests ] && has_c=true; done
[ "$mode" = crash ] && [ "$has_c" = true ] && { echo "Test crashed with signal kill"; exit 1; }
mkdir -p "$bundle"
nodes="" sep=""
for c in "${classes[@]}"; do
  r=Passed
  [ "$mode" = noexit ] && continue
  [ "$mode" = drop ] && [ "$c" = CUITests ] && continue
  if [ "$mode" = fail ] && [ "$c" = CUITests ]; then r=Failed; rc=65; fi
  nodes+="$sep{\"nodeType\":\"Test Suite\",\"name\":\"$c\",\"children\":[{\"nodeType\":\"Test Case\",\"name\":\"t1()\",\"nodeIdentifier\":\"$c/t1()\",\"result\":\"$r\",\"durationInSeconds\":3},{\"nodeType\":\"Test Case\",\"name\":\"t2()\",\"nodeIdentifier\":\"$c/t2()\",\"result\":\"Passed\",\"durationInSeconds\":2}]}"
  sep=","
done
echo "{\"testNodes\":[{\"nodeType\":\"Test Plan\",\"name\":\"P\",\"children\":[{\"nodeType\":\"UI test bundle\",\"name\":\"T\",\"children\":[$nodes]}]}]}" > "$bundle/tests.json"
echo "Test run with ${#classes[@]} classes"
exit "$rc"
FAKE
cat > "$BIN/xcrun" <<'FAKE'
#!/usr/bin/env bash
# xcrun xcresulttool get test-results tests --path B
[ -f "${6:-}/tests.json" ] || exit 1
cat "$6/tests.json"
FAKE
chmod +x "$BIN/simslot" "$BIN/xcrun"
run_ui() { # run_ui <mode> <shards>: runs ios_ui.sh, output in $tmp/ui.out, results in $tmp/res
  rm -rf "$tmp/res"; mkdir -p "$tmp/res"
  FAKE_MODE=$1 FAKE_ENUM=$tmp/fake-enum.json PATH="$BIN:$PATH" scripts/local_ci/ios_ui.sh "$tmp/checkout" "$tmp/dd" "$tmp/res" "$2" "$tmp/res-durations.json" > "$tmp/ui.out" 2>&1
}
run_ui ok 2; rc=$?
check "ios_ui.sh passes when every test ran" test "$rc" -eq 0
check "ios_ui.sh reports every test once" grep -q "every enumerated test ran once" "$tmp/ui.out"
check "ios_ui.sh writes two shard lines" test "$(wc -l < "$tmp/res/ui-shards.tsv" | tr -d ' ')" -eq 2
check "ios_ui.sh records the class times" test "$(jq -r 'keys | join(" ")' "$tmp/res-durations.json")" = "AUITests BUITests CUITests DUITests"
run_ui ok 9; rc=$?
check "ios_ui.sh with more shards than classes still passes" test "$rc" -eq 0
check "...and runs one shard per class" test "$(wc -l < "$tmp/res/ui-shards.tsv" | tr -d ' ')" -eq 4
run_ui ok x; rc=$?
check "ios_ui.sh rejects a shard count that is not a number" test "$rc" -eq 1
run_ui ok 0; rc=$?
check "ios_ui.sh rejects a shard count of 0" test "$rc" -eq 1
run_ui fail 2; rc=$?
check "ios_ui.sh fails when a test fails" test "$rc" -eq 1
run_ui crash 2; rc=$?
check "ios_ui.sh fails when a shard crashes and leaves no bundle" test "$rc" -eq 1
check "...and says which tests did not run" grep -q "did not run" "$tmp/ui.out"
check "...and that the shard left no bundle" grep -q "left no readable result bundle" "$tmp/ui.out"
run_ui drop 2; rc=$?
check "ios_ui.sh fails when a shard exits 0 with tests missing" test "$rc" -eq 1
check "...and names the class" grep -q "of CUITests did not run" "$tmp/ui.out"
run_ui noexit 2; rc=$?
check "ios_ui.sh fails when zero tests ran" test "$rc" -eq 1
check "...and says so" grep -q "no test ran" "$tmp/ui.out"
echo "final class EUITests: XCTestCase {}" > "$tmp/checkout/iOS/IronPetRemoteUITests/E.swift"
run_ui ok 2; rc=$?
check "ios_ui.sh fails when a new class is in the sources but not in the built bundle" test "$rc" -eq 1
check "...and names it" grep -q "EUITests is in the sources" "$tmp/ui.out"

[ "$fail" -eq 0 ] && echo "test_local_ci_ios.sh: all checks passed"
exit "$fail"
