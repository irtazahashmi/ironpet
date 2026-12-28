#!/bin/bash
# The release guard for the desktop app's server. Usage: desktop/release/macos/release_checks.sh <checks.md>
# Reads the table of docs/release-checks/1289.md: a row is a line that starts with "|" and holds five cells, and the second cell is
# the status. Exit 0 when there is at least one row and every status is `passed`. Exit 1, with one line per problem, when a status is
# `open`, when a status is anything else, when a row is malformed, or when the file has no rows. sign_mac.sh calls this with the
# file in the repository and has no way to skip it.
set -euo pipefail
file="${1:?usage: release_checks.sh <checks.md>}"
[ -f "$file" ] || { echo "error: no release checks file at $file" >&2; exit 1; }

rows=0
problems=0
while IFS= read -r line; do
  [[ "$line" == "|"* ]] || continue
  # The header and the separator row are not checks.
  [[ "$line" =~ ^\|[[:space:]]*Check[[:space:]]*\| ]] && continue
  [[ "$line" =~ ^\|[[:space:]:-]+\|[[:space:]:|-]*$ ]] && continue
  # Split on "|" and trim. A line "| a | b | c | d | e |" gives the cells a to e.
  IFS='|' read -r -a cells <<< "${line#|}"
  if [ "${#cells[@]}" -ne 5 ] && ! { [ "${#cells[@]}" -eq 6 ] && [ -z "${cells[5]// /}" ]; }; then
    echo "malformed row (want 5 cells): $line" >&2
    problems=$((problems + 1))
    continue
  fi
  check="${cells[0]#"${cells[0]%%[![:space:]]*}"}"
  status="${cells[1]//[[:space:]]/}"
  rows=$((rows + 1))
  case "$status" in
    passed) ;;
    open) echo "open: $check" >&2; problems=$((problems + 1)) ;;
    *) echo "unknown status '$status': $check" >&2; problems=$((problems + 1)) ;;
  esac
done < "$file"

if [ "$rows" -eq 0 ]; then echo "error: $file holds no check rows" >&2; exit 1; fi
if [ "$problems" -ne 0 ]; then
  echo "error: $problems of $rows signed-build checks in $file are not passed, so the server is not signed" >&2
  exit 1
fi
