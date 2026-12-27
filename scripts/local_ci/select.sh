#!/usr/bin/env bash
# Which parts of CI a change needs. Source it, do not run it. scripts/test_local_ci.sh checks it on sample file lists.

# lc_workflow_paths <workflow file>: the `pull_request: paths:` patterns of a workflow, one per line. Nothing when the file is
# missing or has no path filter.
lc_workflow_paths() {
  [ -f "$1" ] || return 0
  awk '
    /^  pull_request:/ { inpr = 1; next }
    inpr && /^  [A-Za-z_]+:/ { inpr = 0; inpaths = 0 }
    inpr && /^    paths:/ { inpaths = 1; next }
    inpr && inpaths && /^      - / { sub(/^      - /, ""); gsub(/[\047"]/, ""); sub(/[ \t]*#.*$/, ""); print; next }
    inpr && inpaths && /^      #/ { next }
    inpr && inpaths && !/^      / { inpaths = 0 }
  ' "$1"
}

# lc_matches_paths <paths file>: reads changed files on stdin, succeeds when one matches a pattern of the file. A pattern ending
# in /** matches the folder and everything below it, any other pattern is a shell glob.
lc_matches_paths() {
  local pats f p
  pats=()
  while IFS= read -r p; do [ -n "$p" ] && pats+=("$p"); done < "$1"
  [ "${#pats[@]}" -gt 0 ] || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    for p in "${pats[@]}"; do
      # shellcheck disable=SC2254
      case "$f" in ${p//\*\*/\*}) return 0 ;; esac
    done
  done
  return 1
}

# lc_select <ci_changes.sh> <windows.yml> <linux-desktop.yml>: reads changed files on stdin and prints one line,
# "mac=<bool> linux-core=<bool> ios=<bool> scripts=<bool> linux-desktop=<bool> windows=<bool>".
#   ci.yml: mac, ios and scripts come from the commit's own scripts/ci_changes.sh (stdout only, its note goes to stderr), and
#   the linux job runs when mac does. linux-desktop.yml and windows.yml run when a changed file matches their path filter.
lc_select() {
  local ci_changes=$1 windows_yml=$2 desktop_yml=$3 files tmp out mac ios scripts ld win
  files=$(cat)
  tmp=$(mktemp -d)
  out=$(printf '%s\n' "$files" | bash "$ci_changes" 2>/dev/null) || out="mac=true ios=true scripts=true"
  mac=$(sed -n 's/.*mac=\([a-z]*\).*/\1/p' <<< "$out")
  ios=$(sed -n 's/.*ios=\([a-z]*\).*/\1/p' <<< "$out")
  scripts=$(sed -n 's/.*scripts=\([a-z]*\).*/\1/p' <<< "$out")
  lc_workflow_paths "$desktop_yml" > "$tmp/ld"
  lc_workflow_paths "$windows_yml" > "$tmp/win"
  ld=false; win=false
  if printf '%s\n' "$files" | lc_matches_paths "$tmp/ld"; then ld=true; fi
  if printf '%s\n' "$files" | lc_matches_paths "$tmp/win"; then win=true; fi
  rm -rf "$tmp"
  echo "mac=${mac:-true} linux-core=${mac:-true} ios=${ios:-true} scripts=${scripts:-true} linux-desktop=$ld windows=$win"
}
