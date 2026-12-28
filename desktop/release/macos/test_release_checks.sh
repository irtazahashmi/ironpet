#!/bin/bash
# Tests release_checks.sh, the guard sign_mac.sh runs for a bundle with the server, against fixture files: open rows, every row
# passed, malformed rows, an unknown status and an empty file. It also checks the real docs/release-checks/1289.md.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

header='| Check | Status | Build | Date | Evidence |
|---|---|---|---|---|'
# check <name> <want status> <file>: runs the guard and compares the exit status. Output goes to $work/<name>.out.
check() {
  set +e
  "$here/release_checks.sh" "$3" > "$work/$1.out" 2>&1
  status=$?
  set -e
  [ "$status" = "$2" ] || { cat "$work/$1.out"; fail "$1: exit $status, want $2"; }
}

printf '%s\n| 1. one | passed | 0.9.0 (5) | 2026-12-30 | note |\n| 2. two | passed | 0.9.0 (5) | 2026-12-30 | note |\n' "$header" > "$work/passed.md"
check passed 0 "$work/passed.md"
ok "every row passed: the guard lets the signing go on"

printf '%s\n| 1. one | passed | 0.9.0 (5) | 2026-12-30 | note |\n| 2. two | open | | | |\n| 3. three | open | | | |\n' "$header" > "$work/open.md"
check open 1 "$work/open.md"
[ "$(grep -c '^open: ' "$work/open.out")" = 2 ] || { cat "$work/open.out"; fail "open: the two open rows are not both printed"; }
grep -q '^open: 2. two' "$work/open.out" && grep -q '^open: 3. three' "$work/open.out" || fail "open: the rows are not named"
if grep -q '1. one' "$work/open.out"; then fail "open: a passed row is printed"; fi
ok "open rows: exit 1 and each open row is printed, a passed row is not"

printf '%s\n| 1. one | passed | only | three cells |\n' "$header" > "$work/short.md"
check short 1 "$work/short.md"
grep -q malformed "$work/short.out" || fail "short: the error does not say malformed"
printf '%s\n| 1. one | passed | a | b | c | d | e |\n' "$header" > "$work/long.md"
check long 1 "$work/long.md"
ok "a row with too few or too many cells is malformed and fails"

printf '%s\n| 1. one | done | | | |\n' "$header" > "$work/unknown.md"
check unknown 1 "$work/unknown.md"
grep -q "unknown status 'done'" "$work/unknown.out" || fail "unknown: the error does not name the status"
printf '%s\n| 1. one | Passed | | | |\n' "$header" > "$work/case.md"
check case 1 "$work/case.md"
ok "any status other than open or passed fails, spelled exactly"

printf '# Checks\n\nNo table here.\n' > "$work/empty.md"
check empty 1 "$work/empty.md"
check missing 1 "$work/does-not-exist.md"
printf '%s\n' "$header" > "$work/headeronly.md"
check headeronly 1 "$work/headeronly.md"
ok "a file with no rows, or no file, fails"

# The real file: eight rows in the statuses the guard knows. Their status changes when a check runs on a signed build.
[ "$(grep -c '^| [1-8]\. ' "$root/docs/release-checks/1289.md")" = 8 ] || fail "real: want eight rows, numbered 1 to 8"
set +e; "$here/release_checks.sh" "$root/docs/release-checks/1289.md" > "$work/real.out" 2>&1; set -e
if grep -qE 'malformed|unknown status|holds no check rows' "$work/real.out"; then cat "$work/real.out"; fail "real: the file is not in the format the guard reads"; fi
ok "docs/release-checks/1289.md holds eight rows the guard can read"
