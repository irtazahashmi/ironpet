#!/usr/bin/env bash
# Runs the checks of CI on this Mac for one commit and writes one report. Usage:
#   scripts/local_ci.sh [--all] [--parts mac,ios,...] [--plan] [<commit>]    run the parts the commit needs (default commit: HEAD)
#   scripts/local_ci.sh --status <commit>                                       exit 0 when a green report exists for exactly that commit
# Parts: mac, scripts, ios, linux-core, linux-desktop, windows. See CONTRIBUTING.md, "Run CI locally".
#
# It tests commits, in its own checkouts under ~/Library/Caches/ironpet-local-ci/, never the working tree of the checkout that
# calls it, so it also tests old commits that do not contain it. The reports are in ~/.local/state/ironpet-local-ci/runs/.
# Exit code: 0 green, 1 a part failed, 2 no part failed but a needed part did not run, 3 uncommitted changes or a bad argument.
#
# For tests of the runner itself (scripts/test_local_ci.sh): LOCAL_CI_PARTS_DIR replaces the folder of part scripts,
# LOCAL_CI_CACHE, LOCAL_CI_STATE and LOCAL_CI_CONFIG move the cache, the reports and the config, and LOCAL_CI_FAKE=1 skips the
# fetch, the tool downloads and the checkouts (a part then gets the cache folder as its checkout).
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$SCRIPT_DIR/.." && pwd)
PARTS_DIR=${LOCAL_CI_PARTS_DIR:-$SCRIPT_DIR/local_ci}
CACHE=${LOCAL_CI_CACHE:-$HOME/Library/Caches/ironpet-local-ci}
STATE=${LOCAL_CI_STATE:-$HOME/.local/state/ironpet-local-ci}
CONFIG=${LOCAL_CI_CONFIG:-$HOME/.config/ironpet-local-ci/config}
ALL_PARTS="mac scripts ios linux-core linux-desktop windows"

# shellcheck source=local_ci/select.sh
source "$SCRIPT_DIR/local_ci/select.sh"

die() { echo "local_ci: $*" >&2; exit "${2:-3}"; }
part_script() { echo "${1//-/_}.sh"; }

want_all=false parts_arg="" status_mode=false plan_only=false commit_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --all) want_all=true ;;
    --parts) shift; [ $# -gt 0 ] || die "--parts needs a list"; parts_arg=$1 ;;
    --parts=*) parts_arg=${1#--parts=} ;;
    --status) status_mode=true ;;
    --plan) plan_only=true ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) [ -z "$commit_arg" ] || die "one commit only"; commit_arg=$1 ;;
  esac
  shift
done

cd "$REPO" || die "cannot enter $REPO"
commit_arg=${commit_arg:-HEAD}
SHA=$(git rev-parse --verify "$commit_arg^{commit}" 2>/dev/null) || die "not a commit: $commit_arg"
SHA8=${SHA:0:8}

# --status: a green, complete report for exactly this commit.
if [ "$status_mode" = true ]; then
  for r in $(ls -dt "$STATE"/runs/*-"$SHA8" 2>/dev/null); do
    if [ -f "$r/report.json" ] && jq -e --arg c "$SHA" '.commit == $c and .green == true and .complete == true' "$r/report.json" > /dev/null 2>&1; then
      echo "green: $SHA ($r/report.md)"
      exit 0
    fi
  done
  echo "no green report for $SHA"
  exit 1
fi

SELECTED=""
if [ -n "$parts_arg" ]; then
  SELECTED=${parts_arg//,/ }
  for p in $SELECTED; do
    case " $ALL_PARTS " in *" $p "*) ;; *) die "unknown part $p (parts: ${ALL_PARTS// /, })" ;; esac
  done
fi

# Commits only: a change that is not in a commit would be tested as if it were not there.
dirty=$(git status --porcelain --untracked-files=all 2>/dev/null)
if [ -n "$dirty" ]; then
  echo "local_ci tests commits only: commit or stash first. These files are not committed:" >&2
  echo "$dirty" >&2
  exit 3
fi

# Configuration of this Mac (shell variables): MAC_DEVELOPER_DIR, IOS_DEVELOPER_DIR, settings of the Windows part.
if [ -f "$CONFIG" ]; then
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG"
  set +a
fi

# Which parts the commit needs.
if [ "${LOCAL_CI_FAKE:-}" != 1 ] && git remote get-url origin > /dev/null 2>&1; then
  git fetch -q origin main 2> /dev/null || echo "local_ci: offline, using the origin/main this checkout already has" >&2
fi
# macOS ships bash 3.2, which has no associative arrays: these keep a value per part in variables named N_<part>, W_<part>, P_<part>.
key() { echo "${1//-/_}"; }
setv() { printf -v "$1_$(key "$2")" '%s' "$3"; }  # setv N mac true
getv() { local v="$1_$(key "$2")"; echo "${!v:-}"; }
mode="by the change"
base=""
if [ -n "$parts_arg" ]; then
  mode="named with --parts"
  for p in $ALL_PARTS; do setv N "$p" false; setv W "$p" "not named with --parts"; done
  for p in $SELECTED; do setv N "$p" true; done
elif [ "$want_all" = true ]; then
  mode="every part (--all)"
  for p in $ALL_PARTS; do setv N "$p" true; done
elif git rev-parse --verify -q origin/main > /dev/null && git merge-base --is-ancestor "$SHA" origin/main 2> /dev/null; then
  mode="every part (the commit is on origin/main, like a push to main)"
  for p in $ALL_PARTS; do setv N "$p" true; done
else
  base=$(git merge-base origin/main "$SHA" 2> /dev/null || true)
  if [ -z "$base" ]; then
    mode="every part (no merge base with origin/main)"
    for p in $ALL_PARTS; do setv N "$p" true; done
  else
    tmp=$(mktemp -d)
    # The rules and path filters of the commit itself, so they cannot drift from this runner. A file the commit lacks is empty.
    for f in ci_changes.sh windows.yml linux-desktop.yml; do
      case "$f" in *.sh) src="scripts/$f" ;; *) src=".github/workflows/$f" ;; esac
      git show "$SHA:$src" > "$tmp/$f" 2> /dev/null || : > "$tmp/$f"
    done
    [ -s "$tmp/ci_changes.sh" ] || cp "$SCRIPT_DIR/ci_changes.sh" "$tmp/ci_changes.sh"
    sel=$(git diff --name-only --diff-filter=ACDMR "$base...$SHA" | lc_select "$tmp/ci_changes.sh" "$tmp/windows.yml" "$tmp/linux-desktop.yml")
    rm -rf "$tmp"
    for kv in $sel; do setv N "${kv%%=*}" "${kv#*=}"; done
    mode="by the change since ${base:0:8}: $sel"
  fi
fi
for p in $ALL_PARTS; do [ -n "$(getv W "$p")" ] || setv W "$p" "not needed by this change"; done
# The scripts job only checks syntax, which the Mac job's "Check scripts" step covers, as in ci.yml (scripts=false when mac=true).
if [ -z "$parts_arg" ] && [ "$(getv N scripts)" = true ] && [ "$(getv N mac)" = true ]; then
  setv N scripts false
  setv W scripts "covered by the mac part, whose Check scripts step runs the same checks"
fi

echo "local_ci: $SHA ($mode)"
if [ "$plan_only" = true ]; then
  for p in $ALL_PARTS; do echo "$p: $([ "$(getv N "$p")" = true ] && echo needed || echo "skipped ($(getv W "$p"))")"; done
  exit 0
fi

# A run folder is new every time: a second run of the same commit in the same second waits for the next one, because a result.json
# left by an earlier run would make a part that crashed look like it passed.
mkdir -p "$STATE/runs" "$CACHE" || die "cannot create $STATE/runs"
while :; do
  STAMP=$(date -u +%Y%m%dT%H%M%SZ)
  RUN_DIR="$STATE/runs/$STAMP-$SHA8"
  mkdir "$RUN_DIR" 2> /dev/null && break
  [ -d "$RUN_DIR" ] || die "cannot create $RUN_DIR"
  sleep 1
done
# The parts run from a copy, so editing the scripts while a run is going cannot break it.
cp -R "$PARTS_DIR" "$RUN_DIR/runner" || die "cannot copy the part scripts"
PARTS_DIR="$RUN_DIR/runner"
LC_RUN_ID="$(date +%H%M%S)$$"
export LC_RUN_ID LOCAL_CI_CACHE="$CACHE" LOCAL_CI_TOOLS="$CACHE/tools" CI=true GITHUB_ACTIONS=true

# One run per Mac at a time.
LOCK="$CACHE/run.lock"
HAVE_LOCK=false
DOCKER_USED=""
PIDS=()
cleanup() {
  local pid
  for pid in "${PIDS[@]+"${PIDS[@]}"}"; do kill -TERM -- "-$pid" 2> /dev/null || kill -TERM "$pid" 2> /dev/null; done
  if [ -n "$DOCKER_USED" ] && command -v docker > /dev/null 2>&1; then
    docker ps -aq --filter "name=ironpet-local-ci-$LC_RUN_ID-" 2> /dev/null | xargs docker rm -f > /dev/null 2>&1
  fi
  if [ "$HAVE_LOCK" = true ]; then rm -rf "$LOCK"; HAVE_LOCK=false; fi
}
trap 'cleanup' EXIT
trap 'echo "local_ci: interrupted, stopping every part" >&2; cleanup; PIDS=(); exit 130' INT TERM HUP

# Renaming is atomic, so of two waiters that find the same stale lock only one removes it, and a lock another waiter just took
# is never removed by mistake: the loser's mv fails because the folder it saw is gone or is a different one.
take_over_lock() {
  local stale="$LOCK.stale.$$"
  mv "$LOCK" "$stale" 2> /dev/null && rm -rf "$stale"
}

waited=0
while ! mkdir "$LOCK" 2> /dev/null; do
  holder=$(cat "$LOCK/pid" 2> /dev/null || true)
  if [ -n "$holder" ] && ! kill -0 "$holder" 2> /dev/null; then
    echo "local_ci: taking over the lock of a dead run (pid $holder)" >&2
    take_over_lock
    continue
  fi
  if [ -z "$holder" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +1 2> /dev/null)" ]; then take_over_lock; continue; fi
  if [ $((waited % 60)) -eq 0 ]; then echo "local_ci: waiting for the run of pid ${holder:-?}: $(cat "$LOCK/info" 2> /dev/null)" >&2; fi
  sleep 5; waited=$((waited + 5))
done
HAVE_LOCK=true
echo $$ > "$LOCK/pid"
echo "commit $SHA8 since $(date -u +%H:%M:%SZ), reports in $RUN_DIR" > "$LOCK/info"

# Tools CI installs: XcodeGen 2.43.0 (same URL and checksum as ci.yml) and Bun 1.4.4 (checksum from the release).
ensure_tools() {
  local tmp rc
  tmp=$(mktemp -d)
  install_tools "$tmp"
  rc=$?
  rm -rf "$tmp"
  return "$rc"
}
install_tools() { # install_tools <scratch folder>
  local t="$CACHE/tools" tmp=$1
  mkdir -p "$t/bin"
  if [ ! -x "$t/bin/xcodegen" ]; then
    curl -fsSL -o "$tmp/xcodegen.zip" https://github.com/yonaskolb/XcodeGen/releases/download/2.43.0/xcodegen.zip || return 1
    echo "a4847ed77d3341a4d24049bc4424a3babca4c94ff1dcaaee923eaca2b32c678f  $tmp/xcodegen.zip" | shasum -a 256 -c - > /dev/null || return 1
    mkdir -p "$t/xcodegen-2.43.0"
    unzip -qo "$tmp/xcodegen.zip" -d "$t/xcodegen-2.43.0" || return 1
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$t/xcodegen-2.43.0/xcodegen/bin/xcodegen" > "$t/bin/xcodegen"
    chmod +x "$t/bin/xcodegen"
  fi
  if [ ! -x "$t/bin/bun" ]; then
    local base=https://github.com/oven-sh/bun/releases/download/bun-v1.4.4 want
    curl -fsSL -o "$tmp/bun.zip" "$base/bun-darwin-aarch64.zip" || return 1
    curl -fsSL -o "$tmp/SHASUMS256.txt" "$base/SHASUMS256.txt" || return 1
    want=$(awk '$2 == "bun-darwin-aarch64.zip" { print $1 }' "$tmp/SHASUMS256.txt")
    if [ -z "$want" ] || [ "$(shasum -a 256 "$tmp/bun.zip" | cut -d' ' -f1)" != "$want" ]; then echo "local_ci: bun checksum mismatch" >&2; return 1; fi
    mkdir -p "$t/bun-1.4.4"
    unzip -qo "$tmp/bun.zip" -d "$t/bun-1.4.4" || return 1
    ln -sf "$t/bun-1.4.4/bun-darwin-aarch64/bun" "$t/bin/bun"
  fi
}

# prepare_checkout <part>: the part's own checkout of the commit, kept between runs so builds are incremental. The Mac .build
# folder stays; everything else that is not tracked goes.
prepare_checkout() {
  local d="$CACHE/work/$1/src" gitdir
  gitdir=$(cd "$REPO" && cd "$(git rev-parse --git-common-dir)" && pwd)
  mkdir -p "$d"
  [ -d "$d/.git" ] || git init -q "$d" || return 1
  git -C "$d" fetch -q --no-tags --upload-pack='git -c uploadpack.allowAnySHA1InWant=true upload-pack' "$gitdir" "$SHA" || return 1
  git -C "$d" checkout -q --detach -f "$SHA" || return 1
  git -C "$d" clean -ffdxq -e .build || return 1
}

part_log() { echo "$RUN_DIR/$1"; }
write_result() { # <part> <status> <reason>
  mkdir -p "$(part_log "$1")"
  jq -n --arg part "$1" --arg status "$2" --arg reason "$3" '{part: $part, status: $status, reason: $reason, seconds: 0, steps: [], failing_tests: [], info: {}}' > "$(part_log "$1")/result.json"
}

RUN_START=$(date +%s)
RAN=""
for p in $ALL_PARTS; do
  if [ "$(getv N "$p")" != true ]; then
    write_result "$p" skipped "$(getv W "$p")"
    continue
  fi
  case "$p" in linux-*) DOCKER_USED=1 ;; esac
  logdir=$(part_log "$p")
  mkdir -p "$logdir"
  if [ "${LOCAL_CI_FAKE:-}" = 1 ]; then
    checkout="$CACHE"
  else
    case "$p" in
      mac|ios) ensure_tools > "$logdir/tools.log" 2>&1 || { write_result "$p" failed "cannot install the tools CI installs, see $p/tools.log"; continue; } ;;
    esac
    if [ "$p" != windows ]; then
      prepare_checkout "$p" > "$logdir/checkout.log" 2>&1 || { write_result "$p" failed "cannot prepare the checkout, see $p/checkout.log"; continue; }
    fi
    checkout="$CACHE/work/$p/src"
  fi
  echo "local_ci: starting $p"
  set -m
  bash "$PARTS_DIR/$(part_script "$p")" "$checkout" "$logdir" "$SHA" < /dev/null > "$logdir/driver.log" 2>&1 &
  PIDS+=("$!")
  setv P "$p" "$!"
  RAN="$RAN $p"
  set +m
done

for p in $RAN; do
  wait "$(getv P "$p")"
  echo "local_ci: $p ended with exit code $?"
done
RUN_SECONDS=$(($(date +%s) - RUN_START))
PIDS=()

# ---- The report. A part with no usable result.json counts as failed.
parts_json="[]"
for p in $ALL_PARTS; do
  rj="$(part_log "$p")/result.json"
  if [ -s "$rj" ] && jq -e --arg p "$p" '.part == $p and (.status | IN("passed","failed","not run","skipped"))' "$rj" > /dev/null 2>&1; then
    one=$(jq -c '{steps: [], failing_tests: [], info: {}, reason: "", seconds: 0} + .' "$rj")
  else
    one=$(jq -nc --arg p "$p" '{part: $p, status: "failed", reason: "the part crashed or was killed: no result.json", seconds: 0, steps: [], failing_tests: [], info: {}}')
  fi
  parts_json=$(jq -c --argjson one "$one" '. + [$one]' <<< "$parts_json")
done

# The workflow files this runner mirrors, and the version at the commit: a difference means the workflow changed since.
workflows_json="[]"
for w in ci.yml linux-desktop.yml windows.yml; do
  target=$(git rev-parse -q --verify "$SHA:.github/workflows/$w" 2> /dev/null || echo "")
  mirrored=$(awk -v w="$w" '$1 == w { print $2 }' "$SCRIPT_DIR/local_ci/workflows.sha" 2> /dev/null)
  workflows_json=$(jq -c --arg w "$w" --arg t "$target" --arg m "${mirrored:-}" '. + [{file: $w, at_commit: $t, mirrored: $m, same: ($t == $m)}]' <<< "$workflows_json")
done

tool_line() { "$@" 2> /dev/null | head -1; }
dev_for() { local v=${1}_DEVELOPER_DIR; echo "${!v:-${DEVELOPER_DIR:-}}"; }
xcode_of() { DEVELOPER_DIR=$(dev_for "$1") tool_line xcodebuild -version; }
swift_of() { DEVELOPER_DIR=$(dev_for "$1") tool_line xcrun swift --version; }
images_json="{}"
if [ -n "$DOCKER_USED" ]; then
  for img in swift:6.1-noble ubuntu:24.04 ironpet-local-ci/swift:6.1-noble ironpet-local-ci/desktop:ubuntu-24.04; do
    id=$(docker image inspect --format '{{.Id}}{{range .RepoDigests}} {{.}}{{end}}' "$img" 2> /dev/null || true)
    [ -z "$id" ] || images_json=$(jq -c --arg i "$img" --arg d "$id" '. + {($i): $d}' <<< "$images_json")
  done
fi

failed=$(jq '[.[] | select(.status == "failed")] | length' <<< "$parts_json")
notrun=$(jq '[.[] | select(.status == "not run")] | length' <<< "$parts_json")
exit_code=0
if [ "$failed" -gt 0 ]; then exit_code=1; elif [ "$notrun" -gt 0 ]; then exit_code=2; fi
complete=true
[ -z "$parts_arg" ] || complete=false

jq -n --arg commit "$SHA" --arg subject "$(git log -1 --format=%s "$SHA")" --arg mode "$mode" --arg stamp "$STAMP" \
  --argjson parts "$parts_json" --argjson workflows "$workflows_json" --argjson images "$images_json" \
  --argjson green "$([ "$exit_code" -eq 0 ] && echo true || echo false)" --argjson exit_code "$exit_code" \
  --argjson complete "$complete" --argjson seconds "$RUN_SECONDS" \
  --arg macos "$(sw_vers -productVersion 2> /dev/null) ($(sw_vers -buildVersion 2> /dev/null))" \
  --arg xcode_mac "$(xcode_of MAC)" --arg swift_mac "$(swift_of MAC)" \
  --arg xcode_ios "$(xcode_of IOS)" --arg swift_ios "$(swift_of IOS)" \
  --arg xcodegen "$("$CACHE/tools/bin/xcodegen" --version 2> /dev/null | head -1)" --arg bun "$("$CACHE/tools/bin/bun" --version 2> /dev/null | head -1)" \
  --arg node "$(node --version 2> /dev/null)" --arg python "$(python3 --version 2> /dev/null)" \
  '{commit: $commit, subject: $subject, mode: $mode, started: $stamp, green: $green, exit_code: $exit_code, complete: $complete, seconds: $seconds,
    header: {macos: $macos, xcode_for_mac_part: $xcode_mac, swift_for_mac_part: $swift_mac, xcode_for_ios_part: $xcode_ios,
             swift_for_ios_part: $swift_ios, rustc: (([$parts[] | select(.part == "linux-desktop") | .info.rustc] | first) // "not known, linux-desktop did not run"), xcodegen: $xcodegen, bun: $bun, node: $node, python: $python, docker_images: $images},
    workflows: $workflows, parts: $parts}' > "$RUN_DIR/report.json"

{
  jq -r '(if .green then "green" else "not green" end) + ": commit " + .commit + (if .complete then "" else " (partial run, only the parts named with --parts)" end)' "$RUN_DIR/report.json"
  jq -r '"",
    "\(.subject)",
    "Started \(.started), \(.seconds) s wall time, exit code \(.exit_code). Parts chosen: \(.mode).",
    "",
    "## Parts",
    "",
    "| part | status | time | reason |",
    "|---|---|---|---|",
    (.parts[] | "| \(.part) | \(.status) | \(if .status == "skipped" then "-" else "\(.seconds) s" end) | \(.reason) |"),
    "",
    (.parts[] | select(.steps | length > 0) | "### \(.part)", "", (.steps[] | "- \(.name): \(.status), \(.seconds) s"), (.info | to_entries[] | "- \(.key): \(.value)"), ""),
    "## Failing tests",
    "",
    (if ([.parts[].failing_tests | length] | add) == 0 then "None named." else (.parts[] | select(.failing_tests | length > 0) | "\(.part):", (.failing_tests[] | "- \(.)"), "") end),
    "## Toolchain on this Mac",
    "",
    "- macOS: \(.header.macos)",
    "- Xcode, mac part: \(.header.xcode_for_mac_part); \(.header.swift_for_mac_part)",
    "- Xcode, ios part: \(.header.xcode_for_ios_part); \(.header.swift_for_ios_part)",
    "- rustc, in the linux-desktop container: \(.header.rustc)",
    "- XcodeGen: \(.header.xcodegen), Bun: \(.header.bun), Node: \(.header.node), \(.header.python)",
    (.header.docker_images | to_entries[] | "- image \(.key): \(.value)"),
    "",
    "## Workflow files",
    "",
    "The runner mirrors the steps of these files. A difference means the workflow changed after the runner was written.",
    "",
    (.workflows[] | "- \(.file): at the commit \(.at_commit), mirrored \(.mirrored), \(if .same then "same" else "DIFFERENT" end)")' "$RUN_DIR/report.json"
} > "$RUN_DIR/report.md"

echo
cat "$RUN_DIR/report.md"
echo
echo "Report: $RUN_DIR/report.md"
exit "$exit_code"
