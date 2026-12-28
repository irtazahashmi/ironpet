#!/usr/bin/env bash
# Checks that a desktop app was built for the release version a package carries.
# Usage: check_version.sh <app-binary> <version-line>
# The app prints `<version>`, or `<version>+<build>` when its package has a build number (IRONPET_VERSION and IRONPET_BUILD at build
# time), for `--version`. A build with no IRONPET_VERSION prints "dev". The version line is what the package records:
# CFBundleShortVersionString[+CFBundleVersion] in the Info.plist, or the line of IronPetHost.version.
set -euo pipefail
app="${1:?usage: check_version.sh <app-binary> <version-line>}"
want="${2:?usage: check_version.sh <app-binary> <version-line>}"
case "$app" in */*) ;; *) app="./$app" ;; esac
got="$("$app" --version)"
if [ "$got" != "$want" ]; then
  echo "error: $app was built as '$got' but the package is '$want'. Build the app with IRONPET_VERSION=${want%%+*} set." >&2
  exit 1
fi
