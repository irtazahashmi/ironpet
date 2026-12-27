#!/usr/bin/env bash
# Checks scripts/local_ci.sh with fake part scripts, in a temporary git repo. No builds, no docker, no network.
# Run it from anywhere: ./scripts/test_local_ci.sh
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
check() { # check <description> <condition...>
  local what=$1; shift
  if ! "$@"; then echo "FAIL: $what"; fail=1; fi
}
contains() { grep -qF -- "$2" <<< "$1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- Every runner script parses. The scripts job of ci.yml only checks scripts/*.sh.
for f in scripts/local_ci.sh scripts/local_ci/*.sh; do check "$f parses" bash -n "$f"; done

# ---- Which parts a change needs (select.sh), on sample file lists, with this commit's own ci_changes.sh and workflow filters.
source scripts/local_ci/select.sh
select_for() { printf '%s\n' "$@" | lc_select scripts/ci_changes.sh .github/workflows/windows.yml .github/workflows/linux-desktop.yml; }

check "web only needs nothing" test "$(select_for web/content/docs/a.md web/src/x.ts)" = "mac=false linux-core=false ios=false scripts=false linux-desktop=false windows=false"
check "md only needs nothing" test "$(select_for README.md CONTRIBUTING.md)" = "mac=false linux-core=false ios=false scripts=false linux-desktop=false windows=false"
check "desktop only needs linux-desktop and windows" test "$(select_for desktop/app/src/main.rs)" = "mac=false linux-core=false ios=false scripts=false linux-desktop=true windows=true"
check "core change needs mac, linux-core and windows" test "$(select_for Sources/IronPetCore/Foo.swift)" = "mac=true linux-core=true ios=false scripts=false linux-desktop=false windows=true"
check "kit change needs ios too" test "$(select_for Sources/IronPetKit/Foo.swift)" = "mac=true linux-core=true ios=true scripts=false linux-desktop=false windows=true"
check "ios change needs only ios" test "$(select_for iOS/IronPetRemote/App.swift)" = "mac=false linux-core=false ios=true scripts=false linux-desktop=false windows=false"
check "script change needs the scripts job only" test "$(select_for scripts/e2e.py)" = "mac=false linux-core=false ios=false scripts=true linux-desktop=false windows=false"
check "an unknown path needs everything CI does" test "$(select_for NEWFILE)" = "mac=true linux-core=true ios=true scripts=false linux-desktop=false windows=false"
check "the linux-desktop workflow needs linux-desktop only" test "$(select_for .github/workflows/linux-desktop.yml)" = "mac=false linux-core=false ios=false scripts=false linux-desktop=true windows=false"
check "the ci workflow needs the Mac jobs" test "$(select_for .github/workflows/ci.yml)" = "mac=true linux-core=true ios=true scripts=false linux-desktop=false windows=false"
check "the path filter of windows.yml is read" test "$(lc_workflow_paths .github/workflows/windows.yml | grep -c .)" -ge 8
check "a workflow without a filter has no paths" test -z "$(lc_workflow_paths /nonexistent)"

# ---- A temporary repo with the runner and fake parts.
R=$tmp/repo
mkdir -p "$R/scripts/local_ci" "$R/.github/workflows" "$R/web"
cp scripts/local_ci.sh scripts/ci_changes.sh "$R/scripts/"
cp scripts/local_ci/select.sh scripts/local_ci/lib.sh "$R/scripts/local_ci/"
cp .github/workflows/windows.yml .github/workflows/linux-desktop.yml "$R/.github/workflows/"
git -C "$R" init -q -b main
git -C "$R" config user.email test@example.com
git -C "$R" config user.name test
git -C "$R" add -A
git -C "$R" commit -q -m "main"
MAIN=$(git -C "$R" rev-parse HEAD)
git -C "$R" update-ref refs/remotes/origin/main "$MAIN"

# Fake parts: one script, copied once per part. FAKE_<part> (dashes as underscores) picks what it does.
FAKES=$tmp/parts
mkdir -p "$FAKES"
cat > "$FAKES/fake.sh" <<'FAKE'
#!/usr/bin/env bash
part=$(basename "$0" .sh); part=${part//_/-}
var=FAKE_${part//-/_}
mode=${!var:-passed}
mkdir -p "$2"
case "$mode" in
  passed) echo '{"part":"'"$part"'","status":"passed","reason":"","seconds":3,"steps":[{"name":"Build","status":"passed","seconds":1}],"failing_tests":[]}' > "$2/result.json" ;;
  failed) echo '{"part":"'"$part"'","status":"failed","reason":"a step failed","seconds":4,"steps":[{"name":"Unit tests","status":"failed","seconds":2}],"failing_tests":["FooTests.testBar","BazTests.testQux"]}' > "$2/result.json" ;;
  notrun) echo '{"part":"'"$part"'","status":"not run","reason":"not set up here","seconds":0,"steps":[],"failing_tests":[]}' > "$2/result.json" ;;
  crash) exit 9 ;;
  garbage) echo 'not json' > "$2/result.json" ;;
esac
FAKE
for p in mac scripts ios linux_core linux_desktop windows; do cp "$FAKES/fake.sh" "$FAKES/$p.sh"; done

run() { # run <extra env> -- <args>: sets OUT and CODE
  OUT=$(cd "$R" && env LOCAL_CI_PARTS_DIR="$FAKES" LOCAL_CI_CACHE="$tmp/cache" LOCAL_CI_STATE="$tmp/state" LOCAL_CI_CONFIG="$tmp/none" LOCAL_CI_FAKE=1 "$@" 2>&1)
  CODE=$?
}
latest_report() { ls -dt "$tmp"/state/runs/*/ | head -1; }

# Every part passes on a commit that is on origin/main: green, exit 0, scripts covered by mac, windows is a fake here.
run scripts/local_ci.sh
check "a green run exits 0" test "$CODE" = 0
check "a green report starts with green and the commit" test "$(head -1 "$(latest_report)/report.md")" = "green: commit $MAIN"
check "scripts is skipped because mac runs" test "$(jq -r '.parts[] | select(.part == "scripts") | .status' "$(latest_report)/report.json")" = skipped
check "the commit on origin/main needs every other part" test "$(jq -r '[.parts[] | select(.status == "passed") | .part] | join(",")' "$(latest_report)/report.json")" = "mac,ios,linux-core,linux-desktop,windows"
run scripts/local_ci.sh --status "$MAIN"
check "--status is 0 after a green run of that commit" test "$CODE" = 0

# A part fails: exit 1, its tests named, every other part still ran.
run FAKE_ios=failed scripts/local_ci.sh
check "a failed part exits 1" test "$CODE" = 1
rep=$(cat "$(latest_report)/report.md")
check "a failed report starts with not green" test "$(head -1 "$(latest_report)/report.md")" = "not green: commit $MAIN"
check "the failing tests are named" contains "$rep" "- FooTests.testBar"
check "the other parts ran" test "$(jq -r '[.parts[] | select(.status == "passed")] | length' "$(latest_report)/report.json")" = 4

# A part that is killed or crashes, or writes junk: failed, never passed.
run FAKE_linux_core=crash scripts/local_ci.sh
check "a crashed part exits 1" test "$CODE" = 1
check "a crashed part is failed" test "$(jq -r '.parts[] | select(.part == "linux-core") | .status' "$(latest_report)/report.json")" = failed
check "a crashed part says why" contains "$(jq -r '.parts[] | select(.part == "linux-core") | .reason' "$(latest_report)/report.json")" "no result.json"
run FAKE_mac=garbage scripts/local_ci.sh
check "a part with a broken result.json is failed" test "$CODE" = 1

# Not run, and nothing failed: exit 2, not green.
run FAKE_windows=notrun scripts/local_ci.sh
check "a part that did not run exits 2" test "$CODE" = 2
check "the first line says not green" test "$(head -1 "$(latest_report)/report.md")" = "not green: commit $MAIN"
run scripts/local_ci.sh --status "$MAIN"
check "--status is 0 because an earlier run was green" test "$CODE" = 0
# A failed part beats a part that did not run.
run FAKE_windows=notrun FAKE_ios=failed scripts/local_ci.sh
check "a failure wins over not run" test "$CODE" = 1

# --status wants a green report for exactly that commit.
git -C "$R" commit -q --allow-empty -m "second"
SECOND=$(git -C "$R" rev-parse HEAD)
run scripts/local_ci.sh --status "$SECOND"
check "--status is 1 for a commit with no report" test "$CODE" = 1
run FAKE_ios=failed scripts/local_ci.sh --all "$SECOND"
run scripts/local_ci.sh --status "$SECOND"
check "--status is 1 when the only report is not green" test "$CODE" = 1
run scripts/local_ci.sh --parts mac "$SECOND"
check "a partial run of only mac passes" test "$CODE" = 0
check "a partial run says so" contains "$(head -1 "$(latest_report)/report.md")" "partial"
run scripts/local_ci.sh --status "$SECOND"
check "--status ignores a partial run" test "$CODE" = 1
run scripts/local_ci.sh --parts mac,bogus
check "an unknown part is refused" test "$CODE" = 3

# The change decides the parts. origin/main stays at MAIN, so "second" and the next commits are changes on top of it.
echo hi > "$R/web/page.md"; git -C "$R" add -A; git -C "$R" commit -q -m "web only"
run scripts/local_ci.sh --plan
check "a web-only commit needs nothing" test "$(grep -c ': needed' <<< "$OUT")" = 0
check "a web-only commit says why" contains "$OUT" "mac: skipped (not needed by this change)"
run scripts/local_ci.sh
check "a web-only run is green" test "$CODE" = 0
check "a web-only run skips mac" test "$(jq -r '.parts[] | select(.part == "mac") | .reason' "$(latest_report)/report.json")" = "not needed by this change"
mkdir -p "$R/desktop/app"; echo x > "$R/desktop/app/main.rs"; git -C "$R" add -A; git -C "$R" commit -q -m "desktop only"
run scripts/local_ci.sh --plan
check "a desktop-only commit needs linux-desktop" contains "$OUT" "linux-desktop: needed"
check "a desktop-only commit needs windows" contains "$OUT" "windows: needed"
check "a desktop-only commit skips mac" contains "$OUT" "mac: skipped"
check "a desktop-only commit skips ios" contains "$OUT" "ios: skipped"
run scripts/local_ci.sh --plan --all
check "--all needs every part" test "$(grep -c ': needed' <<< "$OUT")" = 5
check "--all skips scripts because mac runs" contains "$OUT" "scripts: skipped (covered by the mac part"

# Uncommitted changes stop the run with exit 3 before any part starts, and name the files.
rm -rf "$tmp/state"
echo change >> "$R/web/page.md"
run scripts/local_ci.sh
check "a tracked change exits 3" test "$CODE" = 3
check "it says commits only" contains "$OUT" "tests commits only"
check "it names the file" contains "$OUT" "web/page.md"
check "it starts no part" test ! -d "$tmp/state"
git -C "$R" add web/page.md
run scripts/local_ci.sh
check "a staged change exits 3" test "$CODE" = 3
git -C "$R" commit -q -m "web again"
echo new > "$R/untracked.txt"
run scripts/local_ci.sh
check "an untracked file exits 3" test "$CODE" = 3
check "it names the untracked file" contains "$OUT" "untracked.txt"
echo untracked.txt > "$R/.git/info/exclude"
run scripts/local_ci.sh --plan
check "an ignored file does not stop the run" test "$CODE" = 0

# The loop that runs every scripts/test_local_ci*.sh in the "Check scripts" steps stops at the first failing file, and the
# runner's mirrored steps use the same line.
loop='for t in scripts/test_local_ci*.sh; do "$t" || exit 1; done'
check "ci.yml has the loop twice" test "$(grep -cF -- "$loop" .github/workflows/ci.yml)" = 2
check "mac.sh has the loop" grep -qF -- "$loop" scripts/local_ci/mac.sh
check "scripts.sh has the loop" grep -qF -- "$loop" scripts/local_ci/scripts.sh
mkdir -p "$tmp/loop/scripts"
printf '#!/bin/sh\nexit 1\n' > "$tmp/loop/scripts/test_local_ci_a.sh"
printf '#!/bin/sh\nexit 0\n' > "$tmp/loop/scripts/test_local_ci_b.sh"
chmod +x "$tmp/loop/scripts/"*.sh
check "a failing first file fails the loop" bash -c 'cd "$1" && ! bash -eo pipefail -c "$2"' _ "$tmp/loop" "$loop"
rm "$tmp/loop/scripts/test_local_ci_a.sh"
check "passing files pass the loop" bash -c 'cd "$1" && bash -eo pipefail -c "$2"' _ "$tmp/loop" "$loop"

# The scripts run under the bash 3.2 that ships with macOS too.
if [ -x /bin/bash ] && /bin/bash --version 2> /dev/null | grep -q 'version 3'; then
  OUT=$(cd "$R" && env LOCAL_CI_PARTS_DIR="$FAKES" LOCAL_CI_CACHE="$tmp/cache" LOCAL_CI_STATE="$tmp/state" LOCAL_CI_CONFIG="$tmp/none" LOCAL_CI_FAKE=1 /bin/bash scripts/local_ci.sh --plan 2>&1)
  check "the runner works in bash 3.2" test "$?" = 0
fi

if [ "$fail" -ne 0 ]; then echo "test_local_ci.sh: FAILED"; exit 1; fi
echo "test_local_ci.sh: all checks passed"
