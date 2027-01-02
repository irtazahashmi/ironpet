#!/usr/bin/env bash
# The "windows" job of windows.yml, run on a Windows machine over SSH. Mirrors .github/workflows/windows.yml, see workflows.sha.
# Called as: windows.sh <checkout> <log folder> <commit>.
#
# Settings come from the local config (~/.config/ironpet-local-ci/config), never from the repo:
#   WINDOWS_SSH_HOST   a Host alias of ~/.ssh/config. Without it the part is "not run".
#   WINDOWS_DIR        the folder on the machine that belongs to this project, as C:/folder (forward slashes, no spaces).
# Optional:
#   WINDOWS_SSH        the ssh command (default ssh).
#   WINDOWS_SSH_OPTS   more ssh options, such as "-F <file>".
#   WINDOWS_BASH       Git Bash on the machine (default bash). Every step runs through `bash -l -s`, as `shell: bash` does in CI.
#   WINDOWS_JOBS       a job limit for swift build, swift test and cargo, for a machine with less memory than windows-2022.
#   WINDOWS_LOCK_LIMIT seconds after which a held lock counts as stale (default 5400, the timeout of the part).
#   WINDOWS_BUSY_PATTERN  an extended regex of process and scheduled task names of another project that uses the machine. After the lock is taken,
#                      the run waits while a running process or task matches it.
#   WINDOWS_LOCK_POLL  seconds between two tries while another run holds the machine (default 10).
#   WINDOWS_STEP_LIMIT the time limit of every step in seconds (default 1200, 20 minutes).
#   WINDOWS_HUNG_LIMIT seconds a host test may run alone when a step was cut by its limit (default 100).
#   WINDOWS_ONLY_STEPS an extended regex on the step names. Only the steps that match run, next to Toolchain and Install SQLite, which they need;
#                      the others are skipped. The part is then a partial run: it is never "passed" (status "not run" when the steps pass,
#                      "failed" when one fails), so a partial run never counts as green.
#
# On the machine, in WINDOWS_DIR: src (a git clone of the commit, with .build and desktop/target kept between runs), lock (a folder
# that exists while a run uses the machine), env.sh (sourced before every step: PATH and variables of the toolchains) and
# vcpkg/installed/x64-windows (SQLite). CONTRIBUTING.md, "Run CI locally", says how to set it up.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

LOG_DIR=$2
HOST=${WINDOWS_SSH_HOST:-}
DIR=${WINDOWS_DIR:-}
if [ -z "$HOST" ] || [ -z "$DIR" ]; then
  lc_not_run windows "$LOG_DIR" "no Windows machine is set in the local config (WINDOWS_SSH_HOST and WINDOWS_DIR)"
  exit 0
fi
# The values go into remote commands, so only plain characters are allowed.
if ! [[ $HOST =~ ^[A-Za-z0-9_.-]+$ ]]; then lc_not_run windows "$LOG_DIR" "WINDOWS_SSH_HOST must be a Host alias of ~/.ssh/config"; exit 0; fi
if ! [[ $DIR =~ ^([A-Za-z]:)?/[A-Za-z0-9_./-]+$ ]]; then lc_not_run windows "$LOG_DIR" "WINDOWS_DIR must look like C:/folder, with forward slashes and no spaces"; exit 0; fi
DIR=${DIR%/}
SSH_BIN=${WINDOWS_SSH:-ssh}
REMOTE_BASH=${WINDOWS_BASH:-bash}
LOCK_LIMIT=${WINDOWS_LOCK_LIMIT:-5400}
JOBS=${WINDOWS_JOBS:-}
if [ -n "$JOBS" ] && ! [[ $JOBS =~ ^[0-9]+$ ]]; then lc_not_run windows "$LOG_DIR" "WINDOWS_JOBS must be a number"; exit 0; fi
ONLY=${WINDOWS_ONLY_STEPS:-}
if [ -n "$ONLY" ]; then
  rc=0; grep -Eq -- "$ONLY" <<< "" 2> /dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then lc_not_run windows "$LOG_DIR" "WINDOWS_ONLY_STEPS is not a valid extended regex"; exit 0; fi
fi
ONLY_RAN=0
# A dropped connection must end the step, not hang it. -n is not used because stdin carries the script.
SSH_OPTS="${WINDOWS_SSH_OPTS:-} -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=6"
SSH_LINE="$SSH_BIN $SSH_OPTS $HOST '$REMOTE_BASH -l -s'"

# win <remote script on stdin>: run a script on the machine through Git Bash. Used for short commands.
# shellcheck disable=SC2086
win() { "$SSH_BIN" $SSH_OPTS "$HOST" "$REMOTE_BASH -l -s"; }

# Reachability first, so a machine that is off is "not run" within the connect timeout, not a failed build.
if ! reach=$(printf 'echo reachable\n' | win 2>&1) || ! grep -q '^reachable$' <<< "$reach"; then
  lc_not_run windows "$LOG_DIR" "the Windows machine cannot be reached over SSH (connect timeout 10 s)"
  exit 0
fi

lc_init windows "$1" "$2" "$3"
SHA=$LC_COMMIT
SHA8=${SHA:0:8}

# Nothing about the machine goes into a log or the report: its alias, its folder and the user's profile folder are replaced.
SAN=$(mktemp)
esc() { printf '%s' "$1" | sed 's/[][\.*^$#/|(){}+?]/\\&/g'; }
{
  printf 's#%s#<windows>#g\n' "$(esc "$HOST")"
  printf 's#%s#<dir>#g\n' "$(esc "$DIR")"
  bs=$(printf '%s' "$DIR" | tr / '\\')
  printf 's#%s#<dir>#g\n' "$(esc "$bs")"
  printf 's#%s#<dir>#g\n' "$(esc "$bs" | sed 's/\\\\/\\\\\\\\/g')"
  printf 's#/[A-Za-z]%s#<dir>#g\n' "$(esc "${DIR#?:}")"
  printf 's#[A-Za-z]:[\\\\/]+Users[\\\\/]+[^\\\\/ ]+#C:/Users/<user>#g\n'
  printf 's#/[A-Za-z]/Users/[^/ ]+#/c/Users/<user>#g\n'
} > "$SAN"
sanitize() { sed -E -f "$SAN"; }

# win_info <key> <remote command>: one line of the report header.
win_info() { lc_info "$1" "$(printf '%s\n' "$2" | win 2>&1 | sanitize | head -1)"; }

# ---- The lock, a folder on the machine in our own folder. mkdir is atomic on NTFS. It holds the run id, the commit and the start.
RUN_ID=${LC_RUN_ID:-manual$$}
HAVE_LOCK=false
kill_remote_leftovers() {
  # Only the run that holds the lock may stop processes by name: another run's build would die otherwise.
  [ "$HAVE_LOCK" = true ] || return 0
  printf '%s\n' "for n in swift-test swift-build swift-frontend swiftc IronPetPackageTests.xctest IronPetHost IronPetStubAgent cargo rustc; do taskkill //F //T //IM \$n.exe > /dev/null 2>&1; done; true" | win > /dev/null 2>&1
}
release_lock() {
  [ "$HAVE_LOCK" = true ] || return 0
  HAVE_LOCK=false
  printf '%s\n' "lock=\$(cygpath -u '$DIR')/lock
[ \"\$(awk '{print \$1}' \"\$lock/info\" 2>/dev/null)\" = '$RUN_ID' ] && rm -rf \"\$lock\"; true" | win > /dev/null 2>&1
}
trap 'release_lock; rm -f "${SAN:-}"' EXIT
stop_step() {
  [ -n "${STEP_PID:-}" ] || return 0
  pkill -TERM -P "$STEP_PID" 2> /dev/null; kill -TERM "$STEP_PID" 2> /dev/null; true
}
trap 'stop_step; kill_remote_leftovers; release_lock; lc_finish failed "interrupted"; exit 143' INT TERM HUP

acquire_lock() {
  local out rc
  waited=0
  while :; do
    out=$(printf '%s\n' "set -u
d=\$(cygpath -u '$DIR'); mkdir -p \"\$d\" || exit 3
lock=\$d/lock; now=\$(date +%s)
if mkdir \"\$lock\" 2>/dev/null; then echo \"$RUN_ID $SHA8 \$now \$(date -u +%H:%M:%SZ)\" > \"\$lock/info\"; echo acquired; exit 0; fi
info=\$(cat \"\$lock/info\" 2>/dev/null || true)
start=\$(printf '%s' \"\$info\" | awk '{print \$3}'); [ -n \"\$start\" ] || start=\$(stat -c %Y \"\$lock\" 2>/dev/null || echo \"\$now\")
if [ \$((now - start)) -gt $LOCK_LIMIT ]; then mv \"\$lock\" \"\$lock.stale.\$\$\" 2>/dev/null && rm -rf \"\$lock.stale.\$\$\"; echo \"stale: \$info\"; exit 4; fi
echo \"held: \$info\"; exit 5" | win 2>&1)
    rc=$?
    # PowerShell, the default shell of the machine, does not pass the exit code of bash on, so the first word of the answer decides.
    case $(grep -E '^(acquired|stale|held)' <<< "$out" | head -1 | cut -d' ' -f1 | tr -d ':\r') in
      acquired) HAVE_LOCK=true; return 0 ;;
      stale) echo "windows: took over a lock held for more than $LOCK_LIMIT s ($(grep '^stale' <<< "$out" | tr -d '\r'))"; lc_info "lock" "took over a stale lock" ;;
      held)
        if [ $((waited % 60)) -eq 0 ]; then
          echo "windows: the machine is in use, waiting. Run, commit, start epoch, time: $(grep '^held' <<< "$out" | sed 's/^held: //' | tr -d '\r')"
        fi
        sleep "${WINDOWS_LOCK_POLL:-10}"; waited=$((waited + ${WINDOWS_LOCK_POLL:-10})) ;;
      *) echo "windows: the lock answer was not understood (exit $rc): $(sanitize <<< "$out")"; return 1 ;;
    esac
  done
}

# Another project may use the machine outside our lock. Wait while a process or a running scheduled task matches the pattern.
wait_while_busy() {
  local pat=${WINDOWS_BUSY_PATTERN:-} hit waited_busy=0
  [ -n "$pat" ] || return 0
  [[ $pat =~ ^[A-Za-z0-9_.|*+?()-]+$ ]] || { echo "windows: WINDOWS_BUSY_PATTERN has characters that are not allowed"; return 1; }
  while :; do
    hit=$(printf '%s\n' "{ tasklist //FO CSV //NH 2>/dev/null | cut -d, -f1 | tr -d '\"\r'; schtasks //Query //FO CSV //NH //V 2>/dev/null | grep -i '\"Running\"' | cut -d, -f2 | tr -d '\"\r'; } | sed 's#.*[\\\\/]##' | grep -iE '^($pat)' | head -3 | tr '\n' ' '" | win 2>/dev/null)
    [ -z "$hit" ] && return 0
    if [ $((waited_busy % 60)) -eq 0 ]; then echo "windows: another project is using the machine, waiting"; fi
    sleep "${WINDOWS_LOCK_POLL:-10}"; waited_busy=$((waited_busy + ${WINDOWS_LOCK_POLL:-10}))
  done
}

echo "windows: taking the lock on the machine"
if ! acquire_lock; then lc_finish failed "cannot take the lock on the Windows machine"; exit 0; fi
wait_while_busy || { lc_finish failed "bad WINDOWS_BUSY_PATTERN"; exit 0; }
lc_info "lock waited" "${waited:-0} s"

# ---- Copy the exact commit. A git clone on the machine keeps unchanged files unchanged, so .build and desktop/target stay valid.
# Line endings stay LF: autocrlf is off in the clone only, and git never converts.
copy_commit() {
  local known bundle=$LC_LOG/commit.bundle gitdir
  # Our own clone of the commit on this Mac, which the bundle is made from, so the caller's refs stay untouched.
  gitdir=$(cd "${LOCAL_CI_REPO:-.}" && cd "$(git rev-parse --git-common-dir)" && pwd) || return 1
  [ -d "$LC_CHECKOUT/.git" ] || { mkdir -p "$LC_CHECKOUT" && git init -q "$LC_CHECKOUT"; } || return 1
  if ! git -C "$LC_CHECKOUT" cat-file -e "$SHA^{commit}" 2> /dev/null; then
    git -C "$LC_CHECKOUT" fetch -q --no-tags --upload-pack='git -c uploadpack.allowAnySHA1InWant=true upload-pack' "$gitdir" "$SHA" || return 1
  fi
  git -C "$LC_CHECKOUT" update-ref refs/ci/head "$SHA" || return 1
  known=$(printf '%s\n' "d=\$(cygpath -u '$DIR')/src; git -C \"\$d\" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true" | win 2>/dev/null | tr -d '\r' | head -1)
  if [ -n "$known" ] && [ "$known" != "$SHA" ] && git -C "$LC_CHECKOUT" cat-file -e "$known^{commit}" 2> /dev/null; then
    git -C "$LC_CHECKOUT" bundle create "$bundle" refs/ci/head "^$known" || return 1
  elif [ "$known" = "$SHA" ]; then
    bundle=""
  else
    git -C "$LC_CHECKOUT" bundle create "$bundle" refs/ci/head || return 1
  fi
  if [ -n "$bundle" ]; then
    echo "windows: sending $(wc -c < "$bundle" | tr -d ' ') bytes"
    # shellcheck disable=SC2086
    "$SSH_BIN" $SSH_OPTS "$HOST" "$REMOTE_BASH -lc \"cat > '$DIR/in.bundle'\"" < "$bundle" || return 1
  fi
  printf '%s\n' "set -eo pipefail
d=\$(cygpath -u '$DIR'); mkdir -p \"\$d/src\"; cd \"\$d/src\"
[ -d .git ] || git init -q
git config core.autocrlf false; git config core.eol lf; git config core.safecrlf false
if [ -f \"\$d/in.bundle\" ]; then git fetch -q --no-tags \"\$d/in.bundle\" +refs/ci/head:refs/ci/head; rm -f \"\$d/in.bundle\"; fi
git checkout -q --detach -f $SHA
git clean -ffdxq -e .build -e desktop/target
test \"\$(git rev-parse HEAD)\" = $SHA
echo \"checked out \$(git rev-parse --short=8 HEAD), \$(git ls-files | wc -l) files\"" | win 2>&1 | sanitize
  [ "${PIPESTATUS[1]}" -eq 0 ]
}
echo "::: [windows] Check out the commit"
copy_start=$(date +%s)
LC_STEP_N=1
copy_log=$(printf '%s/01-check-out-the-commit.log' "$LC_LOG")
if copy_commit 2>&1 | tee "$copy_log"; [ "${PIPESTATUS[0]}" -eq 0 ]; then copy_status=passed; else copy_status=failed; fi
lc_record "Check out the commit (git clone on the machine, LF line endings)" "$copy_status" $(($(date +%s) - copy_start))
if [ "$copy_status" != passed ]; then
  lc_finish failed "cannot copy the commit to the Windows machine"
  exit 0
fi

# ---- The environment of every step. env.sh on the machine holds PATH and variables of the toolchains.
PRELUDE="set -eo pipefail
d=\$(cygpath -u '$DIR')
[ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"
cd \"\$d/src\"
export CI=true GITHUB_ACTIONS=true GITHUB_PATH=/dev/null
export VCPKG_SQLITE=\"\${VCPKG_SQLITE:-\$(cygpath -w \"\$d/vcpkg/installed/x64-windows\")}\"
export CARGO_TERM_COLOR=never
# The hook that the host tests run (windows.yml sets it on the Core tests step). The Build the hook step builds it.
export IRONPET_HOOK_EXE=\"\$(cygpath -w \"\$d/src/desktop/target/debug/ironpet-hook.exe\")\"
# windows-2022 starts every job with an empty %LOCALAPPDATA%, so the host tests find no earlier data folder. This machine keeps its
# own, so each test run gets an empty one.
fresh_data() { rm -rf \"\$d/appdata\"; mkdir -p \"\$d/appdata\"; export LOCALAPPDATA=\$(cygpath -w \"\$d/appdata\"); }"
if [ -n "$JOBS" ]; then PRELUDE="$PRELUDE
export CARGO_BUILD_JOBS=$JOBS SWIFT_J='-j $JOBS'"; else PRELUDE="$PRELUDE
export SWIFT_J="; fi

win_info "swift" "d=\$(cygpath -u '$DIR'); [ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"; swift --version 2>&1 | head -1"
win_info "rustc" "d=\$(cygpath -u '$DIR'); [ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"; rustc --version 2>&1 | head -1"
win_info "cargo" "d=\$(cygpath -u '$DIR'); [ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"; cargo --version 2>&1 | head -1"
win_info "vcpkg sqlite3" "d=\$(cygpath -u '$DIR'); [ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"; vcpkg list sqlite3 2>&1 | head -1"
win_info "python3" "d=\$(cygpath -u '$DIR'); [ -f \"\$d/env.sh\" ] && . \"\$d/env.sh\"; python3 --version 2>&1 | head -1"
win_info "git" "git --version"
win_info "system" "uname -sr"
win_info "cores" "echo \${NUMBER_OF_PROCESSORS:-?}"
[ -z "$JOBS" ] || lc_info "job limit" "$JOBS (windows-2022 has 4 cores and 16 GB)"

# win_step <name> <limit seconds> <body>: one workflow step, through Git Bash, with its time. A dropped connection is a failure.
win_step() {
  local rc
  if [ -n "$ONLY" ]; then
    case $1 in
      "Toolchain" | "Install SQLite" | "Core tests again"*) ;;
      *)
        if ! grep -Eq -- "$ONLY" <<< "$1"; then lc_skip_step "$1" "not selected by WINDOWS_ONLY_STEPS"; return 0; fi
        ONLY_RAN=$((ONLY_RAN + 1)) ;;
    esac
  fi
  WIN_SCRIPT="$PRELUDE
$3"
  export WIN_SCRIPT
  # bash runs a trap only when the foreground command ends, so a step in the foreground would hold off the trap for up to its limit.
  # In the background, "wait" ends at once when a trapped signal arrives.
  lc_sh "$1" "$LC_CHECKOUT" "printf '%s\\n' \"\$WIN_SCRIPT\" | $SSH_LINE 2>&1 | sed -E -f '$SAN'" "$2" &
  STEP_PID=$!
  wait "$STEP_PID"
  rc=$?
  STEP_PID=
  LC_STEP_N=$((LC_STEP_N + 1))
  LC_LAST_LOG=$(ls "$LC_LOG/$(printf '%02d' "$LC_STEP_N")-"*.log 2> /dev/null | head -1)
  if [ "$rc" -eq 255 ]; then echo "::: [windows] $1: failed: connection lost"; lc_info "connection lost" "$1"; fi
  # A step cut by the time limit or a dropped connection leaves its processes on the machine. Stop the ones this project starts.
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 255 ]; then kill_remote_leftovers; fi
  # Build errors of the compiler are the failure the report shows when a build step fails.
  if [ "$rc" -ne 0 ]; then
    grep -E ': error: ' "$LC_LAST_LOG" 2> /dev/null | tr -d '\r' | sed -E -e 's#^.*[\\/]src[\\/](Tests|Sources|desktop)[\\/]#\1/#' -e ':a' -e 's#^([^: ]*)\\#\1/#' -e 'ta' | sort -u | head -5 | sed 's/^/build: /' >> "$LC_LOG/.failing"
  fi
  return "$rc"
}

# A swift test run on Windows writes nothing until it ends, so a run cut by its limit names no test. The tests that can hang are the
# host tests (sockets), so each one is run alone, with its own limit, and a test with no result is named.
HUNG_DONE=false
HUNG_SCRIPT=$(cat <<'REMOTE'
cd "$d/src"
export SWIFT_J=
swift test --skip-build --list-tests 2> /dev/null | grep '^IronPetHostTests\.' | tr -d '\r' > "$d/host-tests.txt" || true
while read -r t; do
  fresh_data
  timeout $HUNG_LIMIT swift test --skip-build --filter "$t\$" -Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib" > /dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then echo "hung $t"; elif [ "$rc" -ne 0 ]; then echo "failed $t"; fi
done < "$d/host-tests.txt"
echo finished
REMOTE
)
name_hung_tests() {
  [ "$HUNG_DONE" = true ] && return 0
  HUNG_DONE=true
  echo "::: [windows] naming the test that did not end: one run per host test"
  local out
  # shellcheck disable=SC2086
  out=$(printf '%s\n' "$PRELUDE
set +e
HUNG_LIMIT=${WINDOWS_HUNG_LIMIT:-100}
$HUNG_SCRIPT" | timeout 1200 "$SSH_BIN" $SSH_OPTS "$HOST" "$REMOTE_BASH -l -s" 2>&1 | sanitize)
  echo "$out"
  grep -E '^(hung|failed) ' <<< "$out" | tr -d '\r' | sed -E 's/^hung (.*)$/\1 (hung: no result within its limit)/; s/^failed (.*)$/\1 (failed when run alone)/' >> "$LC_LOG/.failing"
  HUNG_IDS=$(grep -E '^hung ' <<< "$out" | tr -d '\r' | sed 's/^hung //')
}
# The output of a run that was cut is lost, so the other failures of that run are unknown. Run the suite again in groups, without the hung
# tests, so a failure next to a hang is named too. A selection of many tests does not fit on a Windows command line (swift test then stops
# with "The file name is invalid"), so the core tests run by the first letter of the class, and a letter that is too big runs by its first
# two letters, and so on. The step is extra: windows.yml has no such step, and the part already failed.
RERUN_SCRIPT=$(cat <<'REMOTE'
cd "$d/src"
FLAGS=(-Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib")
run_prefix() {
  local mod=$1 pre=$2 out rc c
  fresh_data
  out=$(timeout 600 swift test --skip-build --filter "^$mod\\.$pre" "${FLAGS[@]}" 2>&1); rc=$?
  if grep -q 'file name is invalid' <<< "$out" && [ "${#pre}" -lt 4 ]; then
    for c in {A..Z} {a..z} {0..9} _; do run_prefix "$mod" "$pre$c"; done
    return
  fi
  if [ "$rc" -eq 124 ]; then echo "group $mod.$pre did not end"; fi
  if grep -q 'file name is invalid' <<< "$out"; then echo "group $mod.$pre could not be selected"; fi
  grep -E "^Test Case .* failed|✘|Executed [0-9]+ tests" <<< "$out" | tr -d '\r'
}
for p in {A..Z}; do run_prefix IronPetCoreTests "$p"; done
fresh_data
out=$(timeout 900 swift test --skip-build --filter '^IronPetHostTests\.' $SKIPS "${FLAGS[@]}" 2>&1)
grep -E "^Test Case .* failed|✘|Executed [0-9]+ tests" <<< "$out" | tr -d '\r'
echo finished
REMOTE
)
rerun_without_hung() {
  [ -n "${HUNG_IDS:-}" ] || return 0
  local skips="" id
  for id in $HUNG_IDS; do skips="$skips --skip $id"; done
  win_step "Core tests again, in groups, without the hung tests" $((L * 2)) "set +e
SKIPS='$skips'
$RERUN_SCRIPT" || true
  lc_failing_from_log "$LC_LAST_LOG"
}

# Each step stops at 1.5 times its time in CI, and at least 20 minutes (WINDOWS_STEP_LIMIT, in seconds, raises that minimum, for the first
# build on a clean machine). A hang then fails its own step, the later steps still run and the part ends well before its own 90 minutes.
L=${WINDOWS_STEP_LIMIT:-1200}
# Each body is the `run:` of the step in windows.yml. The line `swift ... ${SWIFT_J}` is the only addition, empty unless WINDOWS_JOBS is set.
win_step "Toolchain" $L 'swift --version
swift --version 2>&1 | head -1 | grep -q "Swift version 6.1" || { echo "the Swift toolchain on this machine is not 6.1"; exit 1; }
py=$(python3 --version 2>&1) || true
echo "$py"
case $py in "Python 3."*) ;; *) echo "python3 is missing on this machine (windows-2022 has Python 3.12; env.sh must put it on the PATH as python3)"; exit 1 ;; esac' || true

win_step "Install SQLite" $L 'vcpkg install "sqlite3[fts5,json1]:x64-windows"
ls "$(cygpath -u "$VCPKG_SQLITE")/lib"' || true

core_ok=true host_ok=true
win_step "Build the core" $L 'echo "$VCPKG_SQLITE\\bin" >> "$GITHUB_PATH"
swift build $SWIFT_J --target IronPetCore -Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib"' || core_ok=false

if [ "$core_ok" = true ]; then
  win_step "Build the host" $L 'export PATH="$PATH:$(cygpath -u "$VCPKG_SQLITE\\bin")"
swift build $SWIFT_J --product IronPetHost --product IronPetStubAgent -Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib"' || host_ok=false
  win_step "Build the hook" $L 'cd desktop
cargo build -p ironpet-hook --locked' || true
  win_step "Core tests" $L 'export PATH="$PATH:$(cygpath -u "$VCPKG_SQLITE\\bin")"
fresh_data
swift test $SWIFT_J -Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib"' || [ "$?" -ne 124 ] || { name_hung_tests; rerun_without_hung; }
  lc_failing_from_log "$LC_LAST_LOG"
else
  host_ok=false
  lc_skip_step "Build the host" "the core build failed"
  lc_skip_step "Build the hook" "the core build failed"
  lc_skip_step "Core tests" "the core build failed"
fi

desk_ok=true
win_step "Build the desktop shell" $L 'cd desktop
cargo build -p ironpet-desktop --locked' || desk_ok=false
if [ "$desk_ok" = true ]; then
  win_step "Test the desktop shell" $L 'cd desktop
cargo test --workspace --locked' || true
  lc_failing_from_log "$LC_LAST_LOG"
else
  lc_skip_step "Test the desktop shell" "the desktop build failed"
fi

if [ "$core_ok" = true ]; then
  win_step "Host smoke test" $L 'export PATH="$PATH:$(cygpath -u "$VCPKG_SQLITE\\bin")"
fresh_data
swift test $SWIFT_J --filter "HostSmokeTests|HTTPBehaviourTests|WebSocketBackpressureTests" -Xcc "-I$VCPKG_SQLITE\\include" -Xswiftc "-L$VCPKG_SQLITE\\lib" -Xlinker "-LIBPATH:$VCPKG_SQLITE\\lib"' || [ "$?" -ne 124 ] || name_hung_tests
  lc_failing_from_log "$LC_LAST_LOG"
else
  lc_skip_step "Host smoke test" "the core build failed"
fi

if [ "$host_ok" = true ] && [ "$desk_ok" = true ]; then
  win_step "Phone pairing through the TLS front" $L 'export PATH="$PATH:$(cygpath -u "$VCPKG_SQLITE\\bin")"
fresh_data
bin="$(swift build --show-bin-path)"
ls "$bin"/IronPetHost.exe "$bin"/IronPetStubAgent.exe
cd desktop
IRONPET_HOST_EXE="$(cygpath -w "$bin/IronPetHost.exe")" IRONPET_STUB_EXE="$(cygpath -w "$bin/IronPetStubAgent.exe")" \
  cargo test -p ironpet-front --test host_e2e --locked -- --ignored --nocapture' || true
  lc_failing_from_log "$LC_LAST_LOG"
else
  lc_skip_step "Phone pairing through the TLS front" "the host or the desktop build failed"
fi

release_lock
if [ -n "$ONLY" ]; then
  lc_info "partial run" "steps matching '$ONLY' only"
  if [ "$ONLY_RAN" -eq 0 ]; then lc_finish "not run" "partial run: no step matches WINDOWS_ONLY_STEPS"
  elif grep -q "	failed	" "$LC_LOG/.steps.tsv"; then lc_finish failed "a step failed (partial run: steps matching '$ONLY' only)"
  else lc_finish "not run" "partial run: steps matching '$ONLY' only, not the whole Windows part"; fi
else
  lc_finish auto
fi
