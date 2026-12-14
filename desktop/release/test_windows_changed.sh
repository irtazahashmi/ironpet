#!/usr/bin/env bash
# Checks windows_changed.sh on a throwaway repository with release tags. Run it from anywhere.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/windows_changed.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q -b main .
git config user.email t@example.com
git config user.name test
git config commit.gpgsign false

commit() { # commit <file>...: writes each file with new content and commits
  for f in "$@"; do mkdir -p "$(dirname "$f")"; echo "$RANDOM$RANDOM" > "$f"; done
  git add -A && git commit -q -m "change $*"
}
failures=0
expect() { # expect <name> <want-build> <want-previous> <version> [head]
  local out
  out=$(bash "$script" "${@:4}" 2>/dev/null)
  if [ "$out" != $'build='"$2"$'\nprevious='"$3" ]; then
    echo "FAIL $1: got $(echo "$out" | tr '\n' ' ')" >&2
    failures=$((failures + 1))
  else
    echo "ok   $1"
  fi
}

commit Sources/IronPetCore/a.swift
expect "no tag at all builds" true "" 0.1.0
git tag v0.1.0

commit Sources/IronPetCore/b.swift README.md
expect "Mac-only change skips" false v0.1.0 0.1.1
commit web/content/docs/x.md scripts/release_mac.sh .github/workflows/release.yml
expect "docs, scripts and release.yml skip" false v0.1.0 0.1.1
git tag v0.1.1

commit desktop/app/src/main.rs
expect "desktop change builds" true v0.1.1 0.1.2
git tag v0.1.2
expect "the version being built is never its own previous" false v0.1.2 0.1.3

commit Sources/IronPetHost/Kit/HostApp.swift
expect "host change builds" true v0.1.2 0.1.3
git tag v0.1.3
commit Tests/IronPetHostTests/X.swift
expect "host test change builds" true v0.1.3 0.1.4
git tag v0.1.4
commit .github/workflows/windows.yml
expect "windows.yml change builds" true v0.1.4 0.1.5
git tag v0.1.5

commit Sources/IronPetHostExtras/x.swift desktopish/y.rs
expect "a path that only starts like a Windows path skips" false v0.1.5 0.1.6

# A change in the middle of the range counts, even when a later commit leaves other files alone.
commit desktop/shell-core/src/lib.rs
commit README.md
expect "a Windows change anywhere in the range builds" true v0.1.5 0.1.6

# 0.1.10 sorts after 0.1.9 by version, not by text. A tag on another branch is not a previous release.
git tag v0.1.9
commit README.md
git tag v0.1.10
git checkout -q -b side v0.1.5
commit desktop/app/src/other.rs
git tag v0.1.99
git checkout -q main
commit README.md
expect "versions sort as versions, other branches are ignored" false v0.1.10 0.1.11

# The head can be a ref other than HEAD.
expect "an explicit head" true v0.1.5 0.1.9 v0.1.9

[ "$failures" -eq 0 ] || { echo "$failures failed" >&2; exit 1; }
echo "all passed"
