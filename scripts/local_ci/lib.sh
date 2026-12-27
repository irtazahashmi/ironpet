#!/usr/bin/env bash
# Shared by the part scripts of scripts/local_ci.sh. Source it, do not run it.
#
# A part script is called as `<part>.sh <checkout> <log folder> <commit>`. It runs its steps with lc_sh, which times a step, records
# its status and goes on, then ends with lc_finish, which writes <log folder>/result.json:
#   {"part", "status": "passed"|"failed"|"not run"|"skipped", "reason", "seconds", "steps": [{"name","status","seconds"}],
#    "failing_tests": [...], "info": {...}}
# The driver reads only that file, so a part that crashes before lc_finish is reported as failed.

LC_CACHE=${LOCAL_CI_CACHE:-$HOME/Library/Caches/ironpet-local-ci}

# lc_init <part> <checkout> <log folder> <commit>
lc_init() {
  LC_PART=$1 LC_CHECKOUT=$2 LC_LOG=$3 LC_COMMIT=$4
  LC_WORK=$(dirname "$LC_CHECKOUT")
  LC_STARTED=$(date +%s)
  LC_STEP_N=0
  mkdir -p "$LC_LOG"
  : > "$LC_LOG/.steps.tsv"
  : > "$LC_LOG/.failing"
  : > "$LC_LOG/.info.tsv"
  export CI=true GITHUB_ACTIONS=true
  if [ -d "${LOCAL_CI_TOOLS:-$LC_CACHE/tools}/bin" ]; then
    export PATH="${LOCAL_CI_TOOLS:-$LC_CACHE/tools}/bin:$PATH"
  fi
  exec > >(tee -a "$LC_LOG/$LC_PART.log") 2>&1
}

# lc_sh <name> <directory> <script> [timeout seconds]: run the script the way GitHub runs a `run:` step (bash -eo pipefail), in the directory.
# The output goes to the part log and to <log folder>/NN-<name>.log. A failed step does not stop the part. The status of the
# step is the return value.
lc_sh() {
  local name=$1 dir=$2 script=$3 limit=${4:-0} start rc slug log tmo=""
  # The limit is CI's timeout for the job or step. A step that hangs fails, so the part still ends and the run still reports.
  if [ "$limit" -gt 0 ]; then
    tmo=$(command -v timeout || command -v gtimeout || true)
    [ -n "$tmo" ] || { echo "::: [$LC_PART] $name: no timeout or gtimeout command, the limit of $limit s is not enforced"; lc_info "timeout" "no timeout command, limits not enforced"; }
  fi
  LC_STEP_N=$((LC_STEP_N + 1))
  slug=$(printf '%s' "$name" | tr -c 'A-Za-z0-9\n' '-' | tr 'A-Z' 'a-z' | sed 's/--*/-/g; s/-$//')
  log=$(printf '%s/%02d-%s.log' "$LC_LOG" "$LC_STEP_N" "$slug")
  LC_LAST_LOG=$log
  echo "::: [$LC_PART] $name"
  start=$(date +%s)
  if [ -n "$tmo" ]; then
    ( cd "$dir" && "$tmo" -k 30 "$limit" bash --noprofile --norc -eo pipefail -c "$script" ) 2>&1 | tee "$log"
  else
    ( cd "$dir" && bash --noprofile --norc -eo pipefail -c "$script" ) 2>&1 | tee "$log"
  fi
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 124 ]; then echo "::: [$LC_PART] $name: stopped after the time limit of $limit s"; lc_info "timeout" "$name stopped after $limit s"; fi
  lc_record "$name" "$([ "$rc" -eq 0 ] && echo passed || echo failed)" $(($(date +%s) - start))
  echo "::: [$LC_PART] $name: exit $rc"
  return "$rc"
}

# lc_record <name> <status> <seconds>
lc_record() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$LC_LOG/.steps.tsv"; }

# lc_skip_step <name> <why>: a step that did not run, shown in the report.
lc_skip_step() { echo "::: [$LC_PART] $1: skipped ($2)"; lc_record "$1 ($2)" skipped 0; }

# lc_info <key> <value>: a line for the part in the report, such as a tool version.
lc_info() { printf '%s\t%s\n' "$1" "$2" >> "$LC_LOG/.info.tsv"; }

# lc_failing_from_log <file>: add the failing tests named in the output of swift test (XCTest and Swift Testing) or cargo test.
lc_failing_from_log() {
  local f=$1
  [ -f "$f" ] || return 0
  {
    # XCTest on Linux: Test Case 'Class.method' failed ... ; on macOS: Test Case '-[Module.Class method]' failed ...
    sed -n "s/^Test Case '\(.*\)' failed.*/\1/p" "$f"
    # Swift Testing: ✘ Test "name" failed after ... / ✘ Test name() recorded an issue
    sed -n 's/^[^A-Za-z0-9]*✘ Test "\{0,1\}\(.*[^"]\)"\{0,1\} \(failed\|recorded\) .*/\1/p' "$f"
    # cargo test: test path::name ... FAILED
    sed -n 's/^test \(.*\) \.\.\. FAILED$/\1/p' "$f"
  } | sort -u >> "$LC_LOG/.failing"
}

# lc_failing_from_xcresult <bundle>: add the failed test cases of an xcresult bundle.
lc_failing_from_xcresult() {
  local b=$1
  [ -d "$b" ] || return 0
  xcrun xcresulttool get test-results tests --path "$b" 2>/dev/null |
    jq -r '.. | objects | select(.nodeType? == "Test Case" and .result? == "Failed") | (.nodeIdentifier // .name)' 2>/dev/null |
    sort -u >> "$LC_LOG/.failing"
}

# lc_finish <status> <reason>: write result.json. With status "auto", the part is failed when a step failed and passed otherwise.
lc_finish() {
  local status=$1 reason=${2:-} seconds
  if [ "$status" = auto ]; then
    if grep -q "	failed	" "$LC_LOG/.steps.tsv"; then status=failed; [ -n "$reason" ] || reason="a step failed"
    else status=passed; fi
  fi
  seconds=$(($(date +%s) - LC_STARTED))
  jq -n --arg part "$LC_PART" --arg status "$status" --arg reason "$reason" --argjson seconds "$seconds" \
    --rawfile steps "$LC_LOG/.steps.tsv" --rawfile failing "$LC_LOG/.failing" --rawfile info "$LC_LOG/.info.tsv" '
    {part: $part, status: $status, reason: $reason, seconds: $seconds,
     steps: [$steps | split("\n")[] | select(length > 0) | split("\t") | {name: .[0], status: .[1], seconds: (.[2] | tonumber)}],
     failing_tests: [$failing | split("\n")[] | select(length > 0)] | unique,
     info: ([$info | split("\n")[] | select(length > 0) | split("\t") | {key: .[0], value: .[1]}] | from_entries)}' \
    > "$LC_LOG/result.json.tmp" && mv "$LC_LOG/result.json.tmp" "$LC_LOG/result.json"
  echo "::: [$LC_PART] $status${reason:+: $reason} (${seconds}s)"
}

# lc_not_run <part> <log folder> <reason>: a result for a part that cannot start. Does not need lc_init.
lc_not_run() {
  mkdir -p "$2"
  jq -n --arg part "$1" --arg reason "$3" '{part: $part, status: "not run", reason: $reason, seconds: 0, steps: [], failing_tests: [], info: {}}' > "$2/result.json"
  echo "::: [$1] not run: $3"
}

# lc_dev_dir <MAC|IOS>: export DEVELOPER_DIR from MAC_DEVELOPER_DIR or IOS_DEVELOPER_DIR in the local config, when set.
lc_dev_dir() {
  local var=${1}_DEVELOPER_DIR
  if [ -n "${!var:-}" ]; then export DEVELOPER_DIR=${!var}; fi
}

# lc_container_name <suffix>: ironpet-local-ci-<run id>-<suffix>. The driver removes every container of the run when it ends.
lc_container_name() { echo "ironpet-local-ci-${LC_RUN_ID:-manual$$}-$1"; }

# ---- Linux containers. GitHub runs a `container:` job as `docker create --entrypoint tail <image> -f /dev/null`, starts it, mounts
# the checkout at /__w/<repo>/<repo> and runs every step as `docker exec`. PID 1 is tail, which never reaps an orphan. CONTRIBUTING.md
# ("Run CI locally") says why that matters. The helpers below copy that layout.
LC_WORKDIR=/__w/ironpet/ironpet

# lc_docker_ready: succeeds when the docker daemon (colima) answers. Never starts or configures it.
lc_docker_ready() { command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1; }

# lc_container_start <name> <image> <docker create arguments...>: a container with tail -f /dev/null as PID 1, the checkout at
# /__w/ironpet/ironpet, root, CI=true and GITHUB_ACTIONS=true. Removed when the part ends, also on Ctrl-C.
lc_container_start() {
  local name=$1 image=$2; shift 2
  LC_CONTAINER=$name
  trap 'lc_container_remove' EXIT
  trap 'lc_container_remove; exit 143' INT TERM HUP
  docker rm -f "$name" > /dev/null 2>&1
  docker create --name "$name" --user root --entrypoint tail -v "$LC_CHECKOUT:$LC_WORKDIR" -w "$LC_WORKDIR" \
    -e CI=true -e GITHUB_ACTIONS=true "$@" "$image" -f /dev/null > /dev/null && docker start "$name" > /dev/null
}
lc_container_remove() { [ -z "${LC_CONTAINER:-}" ] || docker rm -f "$LC_CONTAINER" > /dev/null 2>&1; LC_CONTAINER=; }

# lc_exec_line <container> <workdir inside> <script>: the shell line a step runs, as `docker exec ... bash -eo pipefail -c`. The
# script travels in an environment variable so quotes and backslashes arrive unchanged.
lc_exec_line() { printf 'docker exec -e LC_SCRIPT -w %q %q bash --noprofile --norc -eo pipefail -c "$LC_SCRIPT"' "$2" "$1"; }

# lc_exec <step name> <container> <workdir inside> <script> [timeout seconds]: one step as docker exec, through buildslot, which slots swift and cargo
# builds with the other work on this Mac.
lc_exec() {
  LC_SCRIPT=$4
  export LC_SCRIPT
  lc_sh "$1" "$LC_CHECKOUT" "buildslot -- $(lc_exec_line "$2" "$3")" "${5:-0}"
}
