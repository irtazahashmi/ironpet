#!/usr/bin/env bash
# Checks scripts/ci_changes.sh on sample file lists. Run it from anywhere: ./scripts/test_ci_changes.sh
set -euo pipefail
cd "$(dirname "$0")"

fail=0
# expect "<expected output>" file...
expect() {
  local want="$1"; shift
  local got
  got=$(printf '%s\n' "$@" | ./ci_changes.sh 2>/dev/null)
  if [ "$got" != "$want" ]; then
    echo "FAIL: [$*] gave '$got', want '$want'"
    fail=1
  fi
}

# Windows-only paths start no Mac or iOS job and are not unclassified.
expect "mac=false ios=false scripts=false" desktop/Cargo.toml
expect "mac=false ios=false scripts=false" desktop/src/main.rs Sources/IronPetHost/main.swift
expect "mac=false ios=false scripts=false" Tests/IronPetHostTests/HostTests.swift
expect "mac=false ios=false scripts=false" .github/workflows/windows.yml
expect "mac=false ios=false scripts=false" .github/workflows/linux-desktop.yml desktop/app/src/main.rs
expect "mac=false ios=false scripts=false" .github/workflows/desktop-update.yml
expect "mac=false ios=false scripts=false" .github/workflows/windows.yml desktop/src/lib.rs README.md

# The Mac server code is not Windows-only: it starts the Mac job.
expect "mac=true ios=false scripts=false" Sources/IronPetHost/Mac/MacHost.swift
expect "mac=true ios=false scripts=false" Tests/IronPetHostMacTests/MacHostTests.swift
expect "mac=true ios=false scripts=false" Sources/IronPetHost/Mac/MacHost.swift Tests/IronPetHostTests/HostTests.swift

# Shared core paths still start the Mac jobs, and IronPetKit the iOS job too.
expect "mac=true ios=false scripts=false" Sources/IronPetCore/Foo.swift
expect "mac=true ios=true scripts=false" Sources/IronPetKit/Foo.swift
expect "mac=true ios=true scripts=false" Package.swift
expect "mac=true ios=false scripts=false" Tests/IronPetCoreTests/FooTests.swift desktop/Cargo.toml

# The other workflows and the unclassified paths behave as before.
expect "mac=true ios=true scripts=false" .github/workflows/ci.yml
expect "mac=true ios=true scripts=false" some-new-file.txt
expect "mac=false ios=false scripts=false" README.md web/content/docs/foo.md
expect "mac=false ios=true scripts=false" iOS/IronPetRemote/Foo.swift
expect "mac=false ios=false scripts=true" scripts/e2e.py

# Nothing changed.
expect "mac=false ios=false scripts=false"

if [ "$fail" = 0 ]; then echo "ci_changes: all cases pass"; fi
exit "$fail"
