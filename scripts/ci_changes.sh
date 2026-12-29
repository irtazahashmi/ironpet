#!/usr/bin/env bash
# Classifies a change for ci.yml. Reads the changed file paths on stdin, one per line, and prints
# "mac=<bool> ios=<bool> scripts=<bool>" on stdout, the jobs the change needs. scripts/test_ci_changes.sh checks it.
#
# The Windows app has its own workflow, windows.yml, and the desktop shell on Linux has linux-desktop.yml. Each has its own path
# filter. Their paths are excluded from the Mac, iOS and scripts classes below and are not "unclassified", so a change to them
# starts no Mac or iOS job. Keep the list in sync with the `paths` of windows.yml and linux-desktop.yml. desktop-update.yml tests the desktop app's own update.
set -euo pipefail

files=()
while IFS= read -r line; do
  [ -n "$line" ] && files+=("$line")
done

# The files only the Windows app builds. Shared code the Windows app also compiles (Sources/IronPetCore, Package.swift, ...) is not here.
# The Mac server code sits under Sources/IronPetHost/Mac and Tests/IronPetHostMacTests. Linux and Windows never build it, so it
# belongs to the Mac job.
is_windows_only() {
  case "$1" in
    Sources/IronPetHost/Mac/*|Tests/IronPetHostMacTests/*) return 1 ;;
    Sources/IronPetHost/*|Tests/IronPetHostTests/*|desktop/*|.github/workflows/windows.yml|.github/workflows/linux-desktop.yml|.github/workflows/desktop-update.yml) return 0 ;;
    *) return 1 ;;
  esac
}

# web/ is the website; website.yml builds and deploys it by hand, so it needs no job here.
is_docs() {
  case "$1" in
    *.md|LICENSE|docs|docs/*|.agents|.agents/*|.cursor|.cursor/*|web/*) return 0 ;;
    *) return 1 ;;
  esac
}

is_mac() {
  case "$1" in
    Sources/*|Tests/*|Package.swift|Package.resolved|Resources/*|tools/*|sidecar/*|Vendor/*) return 0 ;;
    scripts/bundle.sh|scripts/bundle_vars.sh|scripts/test_bundle_vars.sh|scripts/check_adapters.sh|scripts/gen_agent_catalog.py|scripts/gen_skills.py|scripts/screenshots.sh|scripts/make_signing_identity.sh) return 0 ;;
    skills|skills/*) return 0 ;; # compiled into the app
    .github/*) return 0 ;;       # workflow changes must re-run Mac gates
    *) return 1 ;;
  esac
}

is_ios() {
  case "$1" in
    iOS/*|Sources/IronPetKit/*|Tests/IronPetKitTests/*) return 0 ;;
    Package.swift|Package.resolved|.github/*) return 0 ;;
    *) return 1 ;;
  esac
}

is_scripts() {
  case "$1" in
    scripts/*|.github/*) return 0 ;;
    *) return 1 ;;
  esac
}

mac=false
ios=false
scripts=false
unknown=false

for f in "${files[@]+"${files[@]}"}"; do
  if is_windows_only "$f"; then continue; fi
  if is_mac "$f"; then mac=true; fi
  if is_ios "$f"; then ios=true; fi
  if is_scripts "$f"; then scripts=true; fi
  if ! is_docs "$f" && ! is_mac "$f" && ! is_ios "$f" && ! is_scripts "$f"; then
    unknown=true
  fi
done

# Unclassified paths (e.g. a new top-level file): run everything rather than skip.
if [ "$unknown" = true ]; then
  mac=true
  ios=true
  scripts=true
  echo "unclassified path present: run every job" >&2
fi

# Mac bundle already runs the script syntax checks.
if [ "$mac" = true ]; then
  scripts=false
fi

echo "mac=$mac ios=$ios scripts=$scripts"
