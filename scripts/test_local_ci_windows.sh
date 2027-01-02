#!/usr/bin/env bash
# Checks scripts/local_ci/windows.sh with a fake ssh that runs the remote commands in a local folder. No Windows machine, no builds,
# no network. Run it from anywhere: ./scripts/test_local_ci_windows.sh
# The local config of a machine sets WINDOWS_* and the runner passes it on. The test brings its own settings, so it passes on every machine.
for v in $(compgen -e | grep '^WINDOWS_'); do unset "$v"; done
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
check() { # check <description> <condition...>
  local what=$1; shift
  if ! "$@"; then echo "FAIL: $what"; fail=1; fi
}
contains() { grep -qF -- "$2" <<< "$1"; }
absent() { ! grep -rqF -- "$2" "$1"; }

tmp=${KEEP_TMP:-$(mktemp -d)}
[ -n "${KEEP_TMP:-}" ] || trap 'rm -rf "$tmp"' EXIT

# A repo with two commits, so the second copy sends only the difference.
R=$tmp/repo
mkdir -p "$R"
git -C "$R" init -q -b main
git -C "$R" config user.email test@example.com
git -C "$R" config user.name test
mkdir -p "$R/desktop"; echo one > "$R/desktop/a.txt"; git -C "$R" add -A; git -C "$R" commit -q -m one
C1=$(git -C "$R" rev-parse HEAD)
printf 'two\r\nlines\n' > "$R/b.txt"; git -C "$R" add -A; git -C "$R" commit -q -m two
C2=$(git -C "$R" rev-parse HEAD)

# The fake machine: ssh runs the command locally, Git Bash is bash, cygpath changes nothing, and the toolchains are scripts.
BIN=$tmp/bin
mkdir -p "$BIN"
cat > "$BIN/ssh" <<'FAKE'
#!/usr/bin/env bash
# fake ssh: skip the options, the host, and run the command. FAKE_SSH_DOWN=1 is a machine that is off.
echo "ssh $*" >> "$FAKE_SSH_LOG"
[ "${FAKE_SSH_DOWN:-}" != 1 ] || { echo "ssh: connect to host failed: Operation timed out" >&2; exit 255; }
while [ $# -gt 0 ]; do case "$1" in -o|-F) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift
if [ "${FAKE_DROP_ON:-}" ]; then
  script=$(cat)
  if grep -qF -- "$FAKE_DROP_ON" <<< "$script"; then echo "client_loop: send disconnect: Broken pipe" >&2; exit 255; fi
  exec bash -c "$*" <<< "$script"
fi
exec bash -c "$*"
FAKE
cat > "$BIN/fakebash" <<'FAKE'
#!/usr/bin/env bash
args=()
for a in "$@"; do case "$a" in -l) ;; -lc) args+=(-c) ;; *) args+=("$a") ;; esac; done
exec bash --noprofile --norc "${args[@]}"
FAKE
cat > "$BIN/cygpath" <<'FAKE'
#!/usr/bin/env bash
echo "${@: -1}"
FAKE
# The part runs each step under timeout or gtimeout. macOS has neither (GitHub's macOS runner too), so the test brings its own with the
# behaviour of GNU timeout: the command runs in its own process group, and after the limit the group gets TERM (then KILL after -k seconds),
# and the exit code is 124.
cat > "$BIN/timeout" <<'FAKE'
#!/usr/bin/perl
use strict; use warnings; use POSIX ":sys_wait_h";
my $kill_after = 0;
while (@ARGV && $ARGV[0] =~ /^-/) { my $o = shift @ARGV; $kill_after = shift @ARGV if $o eq "-k"; }
my $secs = shift @ARGV; my $pid = fork();
if ($pid == 0) { setpgrp(0, 0); exec @ARGV or exit 127; }
my $timed_out = 0;
$SIG{ALRM} = sub { $timed_out = 1; kill "TERM", -$pid; alarm($kill_after) if $kill_after; $SIG{ALRM} = sub { kill "KILL", -$pid }; };
$SIG{TERM} = sub { kill "TERM", -$pid };
alarm($secs + 0);
waitpid($pid, 0);
my $st = $?;
exit 124 if $timed_out;
exit(($st & 127) ? 128 + ($st & 127) : $st >> 8);
FAKE
chmod +x "$BIN/timeout"
cat > "$BIN/python3" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_NO_PYTHON:-}" ] || { echo "python3: command not found" >&2; exit 127; }
echo "Python 3.12.10"
FAKE
cat > "$BIN/swift" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  --version) echo "Swift version 6.1 (swift-6.1-RELEASE)"; echo "Target: x86_64-unknown-windows-msvc" ;;
  build)
    if [ "$2" = --show-bin-path ]; then echo "$FAKE_BIN_PATH"
    elif [ -n "${FAKE_BUILD_ERROR:-}" ]; then echo "$FAKE_BUILD_ERROR"; exit 1; fi ;;
  test)
    if [ "$2" = --skip-build ] && [ "$3" = --list-tests ]; then printf 'IronPetHostTests.HTTPBehaviourTests/testHang\nIronPetHostTests.HTTPBehaviourTests/testFine\n'; exit 0; fi
    if [ -n "${FAKE_HANG:-}" ]; then
      case "$*" in
        *'^IronPetCoreTests'*A\ *|*'^IronPetCoreTests\.A'*) echo "Test Case 'ProbeTests.testNextToTheHang' failed (0.1 seconds)"; exit 1 ;;
        *'^IronPetCoreTests'*|*'^IronPetHostTests'*) exit 0 ;;
        *testFine*) exit 0 ;;
        *) sleep 30; exit 0 ;;
      esac
    fi
    if [ -n "${FAKE_DATA_LOG:-}" ]; then
      mkdir -p "$LOCALAPPDATA/IronPet"
      if [ -e "$LOCALAPPDATA/IronPet/leftover" ]; then echo "leftover $LOCALAPPDATA" >> "$FAKE_DATA_LOG"; else echo "fresh $LOCALAPPDATA" >> "$FAKE_DATA_LOG"; fi
      : > "$LOCALAPPDATA/IronPet/leftover"
    fi
    echo "Test Case 'FooTests.testOk' passed (0.1 seconds)"
    if [ -n "${FAKE_TEST_FAIL:-}" ]; then echo "Test Case '$FAKE_TEST_FAIL' failed (0.2 seconds)"; exit 1; fi ;;
esac
FAKE
for t in vcpkg rustc; do printf '#!/usr/bin/env bash\necho "%s fake 1.0"\n' "$t" > "$BIN/$t"; done
chmod +x "$BIN"/*
printf '#!/usr/bin/env bash\necho "cargo fake 1.0"\n[ -z "${FAKE_CARGO_FAIL:-}" ] || { echo "test x ... FAILED"; exit 101; }\n' > "$BIN/cargo"; chmod +x "$BIN/cargo"
export FAKE_BIN_PATH=$tmp/swiftbin
mkdir -p "$FAKE_BIN_PATH"; : > "$FAKE_BIN_PATH/IronPetHost.exe"; : > "$FAKE_BIN_PATH/IronPetStubAgent.exe"
export FAKE_SSH_LOG=$tmp/ssh.log
: > "$FAKE_SSH_LOG"

N=0
run() { # run <env assignments...>: runs the part on commit $COMMIT. Sets OUT and LOGD.
  N=$((N + 1)); LOGD=$tmp/log$N
  OUT=$(env PATH="$BIN:$PATH" LOCAL_CI_CACHE="$tmp/cache" LOCAL_CI_REPO="$R" LC_RUN_ID="run$N" "$@" \
    bash scripts/local_ci/windows.sh "$tmp/checkout" "$LOGD" "${COMMIT:-$C1}" 2>&1 < /dev/null)
  RC=$?; : "$RC"
}
status() { jq -r .status "$LOGD/result.json"; }
reason() { jq -r .reason "$LOGD/result.json"; }
mkdir -p "$tmp/win/vcpkg/installed/x64-windows/lib"
FAKE_ENV=(WINDOWS_SSH_HOST=fakewin WINDOWS_DIR="$tmp/win" WINDOWS_BASH="$BIN/fakebash" WINDOWS_LOCK_POLL=1)

# ---- Not set up, unreachable: "not run" with the reason, and ssh is not even started when nothing is configured.
run
check "no config is not run" test "$(status)" = "not run"
check "no config says what to set" contains "$(reason)" "WINDOWS_SSH_HOST and WINDOWS_DIR"
check "no config never starts ssh" test ! -s "$FAKE_SSH_LOG"
run WINDOWS_SSH_HOST=fakewin
check "a host without a folder is not run" test "$(status)" = "not run"
run WINDOWS_SSH_HOST='a b' WINDOWS_DIR=C:/ci
check "an alias with a space is refused" test "$(status)" = "not run"
run WINDOWS_SSH_HOST=fakewin WINDOWS_DIR='C:/my folder'
check "a folder with a space is refused" test "$(status)" = "not run"
run "${FAKE_ENV[@]}" FAKE_SSH_DOWN=1
check "a machine that is off is not run" test "$(status)" = "not run"
check "a machine that is off says it cannot be reached" contains "$(reason)" "cannot be reached"

# A real ssh with an alias that points nowhere, in a temporary ssh config: not run, quickly, never by turning a machine off.
printf 'Host nowhere\n  ProxyCommand false\n' > "$tmp/ssh_config"
start=$(date +%s)
run WINDOWS_SSH=/usr/bin/ssh WINDOWS_SSH_HOST=nowhere WINDOWS_DIR=C:/ci "WINDOWS_SSH_OPTS=-F $tmp/ssh_config"
check "an alias that points nowhere is not run" test "$(status)" = "not run"
check "an alias that points nowhere ends within the connect timeout" test $(($(date +%s) - start)) -lt 15

# ---- A full run on the fake machine.
run "${FAKE_ENV[@]}"
check "a full run passes" test "$(status)" = passed
check "every windows.yml step ran in order" test "$(jq -r '[.steps[].name] | join("|")' "$LOGD/result.json")" = "Check out the commit (git clone on the machine, LF line endings)|Toolchain|Install SQLite|Build the core|Build the host|Build the hook|Core tests|Build the desktop shell|Test the desktop shell|Host smoke test|Phone pairing through the TLS front"
check "every step has a time" test "$(jq '[.steps[] | select(.seconds | type == "number")] | length' "$LOGD/result.json")" = 11
check "the lock is released" test ! -e "$tmp/win/lock"
check "the toolchain versions are in the report data" contains "$(jq -r '.info.swift' "$LOGD/result.json")" "Swift version 6.1"
check "the commit is checked out on the machine" test "$(git -C "$tmp/win/src" rev-parse HEAD)" = "$C1"
check "no folder of the machine in the logs" absent "$LOGD" "$tmp/win"
check "no alias in the logs" absent "$LOGD" "fakewin"

# The second commit goes over as a difference, and keeps a build folder.
mkdir -p "$tmp/win/src/.build"; echo keep > "$tmp/win/src/.build/x"; echo junk > "$tmp/win/src/junk.txt"
COMMIT=$C2 run "${FAKE_ENV[@]}"
check "the second run passes" test "$(status)" = passed
check "the second commit is checked out" test "$(git -C "$tmp/win/src" rev-parse HEAD)" = "$C2"
check ".build stays between runs" test -f "$tmp/win/src/.build/x"
check "an untracked file goes" test ! -e "$tmp/win/src/junk.txt"
check "line endings stay as committed" test "$(grep -c $'\r' "$tmp/win/src/b.txt")" = 1

# ---- A failing test and a compile error are named.
COMMIT=$C2 run "${FAKE_ENV[@]}" FAKE_TEST_FAIL=IronPetCoreTests.WinOnlyTests/testPaths
check "a failing test fails the part" test "$(status)" = failed
check "the failing test is named" test "$(jq -r '.failing_tests | join(",")' "$LOGD/result.json")" = "IronPetCoreTests.WinOnlyTests/testPaths"
check "the lock is released after a failure" test ! -e "$tmp/win/lock"
COMMIT=$C2 run "${FAKE_ENV[@]}" "FAKE_BUILD_ERROR=C:\\x\\src\\Tests\\IronPetCoreTests\\RemoteShellTests.swift:42:48: error: cannot find 'kill' in scope"
check "a compile error fails the part" test "$(status)" = failed
check "the compile error is named" contains "$(jq -r '.failing_tests | join("\n")' "$LOGD/result.json")" "build: Tests/IronPetCoreTests/RemoteShellTests.swift:42:48: error: cannot find 'kill' in scope"
check "steps after a failed core build are skipped" contains "$(jq -r '[.steps[] | select(.status == "skipped") | .name] | join("|")' "$LOGD/result.json")" "Core tests (the core build failed)"

# ---- A hang fails its own step, the later steps still run, and the hung test is named.
COMMIT=$C2 run "${FAKE_ENV[@]}" FAKE_HANG=1 WINDOWS_STEP_LIMIT=3 WINDOWS_HUNG_LIMIT=2
check "a hang fails the part" test "$(status)" = failed
check "the hung test is named" contains "$(jq -r '.failing_tests | join("\n")' "$LOGD/result.json")" "IronPetHostTests.HTTPBehaviourTests/testHang (hung: no result within its limit)"
check "the test that ends is not named" test "$(jq -r '.failing_tests | map(select(contains("testFine"))) | length' "$LOGD/result.json")" = 0
check "a failure next to the hang is named" contains "$(jq -r '.failing_tests | join("\n")' "$LOGD/result.json")" "ProbeTests.testNextToTheHang"
check "the core tests step failed" test "$(jq -r '.steps[] | select(.name == "Core tests") | .status' "$LOGD/result.json")" = failed
check "later steps still ran" test "$(jq -r '.steps[] | select(.name == "Build the desktop shell") | .status' "$LOGD/result.json")" = passed

# ---- A dropped connection is a failure, never a pass.
COMMIT=$C2 run "${FAKE_ENV[@]}" FAKE_DROP_ON="cargo test --workspace"
check "a dropped connection fails the part" test "$(status)" = failed
check "a dropped connection says so" contains "$OUT" "connection lost"
check "the lock is released after a drop" test ! -e "$tmp/win/lock"

# ---- Every test run starts with an empty data folder, as on a fresh windows-2022 job: data left by an earlier run must not reach the host tests.
mkdir -p "$tmp/win/appdata/IronPet"; : > "$tmp/win/appdata/IronPet/leftover"
COMMIT=$C2 run "${FAKE_ENV[@]}" FAKE_DATA_LOG="$tmp/data.log"
check "the data folder runs were recorded" test "$(wc -l < "$tmp/data.log" | tr -d ' ')" -ge 2
check "no test run finds data from an earlier run" test "$(grep -c '^leftover' "$tmp/data.log")" = 0
check "the data folder is inside the machine folder" test "$(grep -vc "^fresh $tmp/win/appdata" "$tmp/data.log")" = 0

# ---- A machine without python3 fails the Toolchain step early, and the report shows the version otherwise.
COMMIT=$C2 run "${FAKE_ENV[@]}"
check "the report shows the python version" test "$(jq -r '.info.python3' "$LOGD/result.json")" = "Python 3.12.10"
COMMIT=$C2 run "${FAKE_ENV[@]}" FAKE_NO_PYTHON=1
check "a missing python3 fails the Toolchain step" contains "$(jq -r '[.steps[] | select(.status == "failed") | .name] | join("|")' "$LOGD/result.json")" "Toolchain"
check "the missing python3 is named" grep -rq "python3 is missing" "$LOGD"

# ---- A step filter: only the matching steps run next to the setup steps, and the part is never "passed".
COMMIT=$C2 run "${FAKE_ENV[@]}" WINDOWS_ONLY_STEPS='^Test the desktop'
check "a partial run that passes is not run" test "$(status)" = "not run"
check "the partial run says so" contains "$(reason)" "partial run: steps matching '^Test the desktop' only"
check "the selected step ran" contains "$(jq -r '[.steps[] | select(.status == "passed") | .name] | join("|")' "$LOGD/result.json")" "Test the desktop shell"
check "the setup steps ran" contains "$(jq -r '[.steps[] | select(.status == "passed") | .name] | join("|")' "$LOGD/result.json")" "Install SQLite"
check "the other steps are skipped" contains "$(jq -r '[.steps[] | select(.status == "skipped") | .name] | join("|")' "$LOGD/result.json")" "Build the core (not selected by WINDOWS_ONLY_STEPS)"
check "the build of the core did not run" test "$(jq -r '[.steps[] | select(.name == "Build the core" and .status == "passed")] | length' "$LOGD/result.json")" = 0
COMMIT=$C2 run "${FAKE_ENV[@]}" WINDOWS_ONLY_STEPS='^Test the desktop' FAKE_CARGO_FAIL=1
check "a failing partial run is failed" test "$(status)" = failed
COMMIT=$C2 run "${FAKE_ENV[@]}" WINDOWS_ONLY_STEPS='no such step'
check "a filter that matches no step is not run" test "$(status)" = "not run"
check "that is said" contains "$(reason)" "no step matches"
COMMIT=$C2 run "${FAKE_ENV[@]}" WINDOWS_ONLY_STEPS='['
check "a bad regex is not run" test "$(status)" = "not run"
check "the bad regex is named" contains "$(reason)" "not a valid extended regex"
check "the lock is released after a partial run" test ! -e "$tmp/win/lock"

# ---- A terminated run releases the lock and stops its processes on the machine. TERM goes to the whole process group, as local_ci.sh sends it.
N=$((N + 1)); LOGD=$tmp/log$N
env PATH="$BIN:$PATH" LOCAL_CI_CACHE="$tmp/cache" LOCAL_CI_REPO="$R" LC_RUN_ID="runterm" "${FAKE_ENV[@]}" FAKE_HANG=1 WINDOWS_STEP_LIMIT=60 \
  perl -e 'setpgrp(0, 0); exec @ARGV' bash scripts/local_ci/windows.sh "$tmp/checkout" "$LOGD" "$C2" > "$tmp/term.out" 2>&1 < /dev/null &
TP=$!
for _ in $(seq 1 40); do [ -e "$tmp/win/lock" ] && grep -q 'Core tests' "$LOGD/windows.log" 2> /dev/null && break; sleep 0.5; done
check "the lock is held while the run works" test -e "$tmp/win/lock"
kill -TERM -- "-$TP"
for _ in $(seq 1 20); do kill -0 "$TP" 2> /dev/null || break; sleep 0.5; done
check "a terminated run ends" test ! -d "/proc/$TP" -a "$(kill -0 "$TP" 2> /dev/null; echo $?)" = 1
check "a terminated run releases the lock" test ! -e "$tmp/win/lock"
check "a terminated run writes a result" test -s "$LOGD/result.json"

# ---- Two runs: the second waits for the lock and says who holds it. A stale lock is taken over.
mkdir -p "$tmp/win/lock"; echo "otherrun abcd1234 $(date +%s) 10:00:00Z" > "$tmp/win/lock/info"
( sleep 3; rm -rf "$tmp/win/lock" ) &
COMMIT=$C2 run "${FAKE_ENV[@]}"
wait
check "a run waits for a held lock and then passes" test "$(status)" = passed
check "the waiting run says who holds the lock" contains "$OUT" "waiting. Run, commit, start epoch, time: otherrun abcd1234"
mkdir -p "$tmp/win/lock"; echo "gone abcd1234 $(( $(date +%s) - 7200 )) 08:00:00Z" > "$tmp/win/lock/info"
COMMIT=$C2 run "${FAKE_ENV[@]}"
check "a lock held for longer than the limit is taken over" test "$(status)" = passed
check "the takeover is reported" contains "$OUT" "took over a lock"
mkdir -p "$tmp/win/lock"; echo "other abcd1234 $(date +%s) 10:00:00Z" > "$tmp/win/lock/info"
COMMIT=$C2 run "${FAKE_ENV[@]}" WINDOWS_LOCK_LIMIT=1 WINDOWS_LOCK_POLL=2
check "a short limit makes a fresh lock stale" test "$(status)" = passed

if [ "$fail" -ne 0 ]; then echo "test_local_ci_windows.sh: FAILED"; exit 1; fi
echo "test_local_ci_windows.sh: all checks passed"
