#!/usr/bin/env bash
# Decides whether a release needs a Windows build. Usage: windows_changed.sh <version> [head-ref]
#
# The previous release is the highest v* tag that is an ancestor of the head (HEAD by default), leaving out v<version> itself.
# The release builds for Windows when a Windows app path changed between that tag and the head, or when there is no earlier tag.
# Prints "build=true" or "build=false" and then "previous=<tag or empty>" on stdout, and the reason on stderr.
# desktop/release/test_windows_changed.sh checks it on sample repositories.
#
# Keep the paths in sync with is_windows_only in scripts/ci_changes.sh and the app paths in .github/workflows/windows.yml.
set -euo pipefail

version="${1:?usage: windows_changed.sh <version> [head-ref]}"
head="${2:-HEAD}"

is_windows_app_path() {
  case "$1" in
    Sources/IronPetHost/*|Tests/IronPetHostTests/*|desktop/*|.github/workflows/windows.yml) return 0 ;;
    *) return 1 ;;
  esac
}

previous=""
while IFS= read -r tag; do
  if [ "$tag" != "v$version" ]; then previous="$tag"; break; fi
done < <(git tag --merged "$head" --list 'v*' --sort=-version:refname)

if [ -z "$previous" ]; then
  echo "no earlier release tag: building for Windows" >&2
  echo "build=true"
  echo "previous="
  exit 0
fi

build=false
while IFS= read -r path; do
  [ -n "$path" ] || continue
  if is_windows_app_path "$path"; then
    echo "$path changed since $previous: building for Windows" >&2
    build=true
    break
  fi
done < <(git diff --name-only "$previous" "$head" --)

if [ "$build" = false ]; then echo "no Windows app path changed since $previous: skipping the Windows build" >&2; fi
echo "build=$build"
echo "previous=$previous"
