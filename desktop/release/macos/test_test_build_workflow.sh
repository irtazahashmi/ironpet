#!/bin/bash
# Static checks of .github/workflows/test-build-mac-desktop.yml, which holds the signing secrets and must not be able to publish,
# and that release.yml refuses a test version. Nothing runs: the files are read with grep.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
wf="$root/.github/workflows/test-build-mac-desktop.yml"
release="$root/.github/workflows/release.yml"
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# Comment-only lines are dropped, so the header's words (release, tag, appcast) are not matched.

[ -f "$wf" ] || fail "no $wf"
body=$(grep -v '^[[:space:]]*#' "$wf" || true)

# Triggers: workflow_dispatch only, with no inputs.
triggers=$(sed -n '/^on:/,/^[a-z]/p' "$wf" | grep -v '^on:' | grep -E '^  [a-z_]+:' | sed 's/[: ]//g' | tr '\n' ' ')
[ "$triggers" = "workflow_dispatch " ] || fail "triggers are '$triggers', want only workflow_dispatch"
if grep -q 'inputs:' <<< "$body"; then fail "the workflow takes inputs"; fi
ok "only workflow_dispatch starts it, with no inputs"

grep -q 'GITHUB_REF" != "refs/heads/main"' "$wf" || fail "no check for refs/heads/main"
ok "it fails unless started on refs/heads/main"

# Permissions: contents: read at the top and in every job, nothing else.
if grep -q 'contents: write' <<< "$body"; then fail "contents: write appears"; fi
top=$(sed -n '/^permissions:/{n;p;}' "$wf")
[ "$top" = "  contents: read" ] || fail "the top-level permissions are not contents: read"
# The job names are the keys under jobs: (two-space indent, ending in a colon) after the `jobs:` line.
names=$(sed -n '/^jobs:/,$p' "$wf" | grep -cE '^  [a-z-]+:$')
perms=$(sed -n '/^jobs:/,$p' "$wf" | grep -c '^    permissions:$')
[ "$names" = "$perms" ] || fail "$names jobs but $perms job permissions blocks"
[ "$(sed -n '/^jobs:/,$p' "$wf" | grep -A1 '^    permissions:$' | grep -c '^      contents: read$')" = "$perms" ] || fail "a job has permissions other than contents: read"
ok "contents: read at the top and in each of the $names jobs, no contents: write"

# Nothing that publishes.
for word in 'gh release' 'gh api' 'git tag' 'git push' 'make_appcast' 'softprops' 'action-gh-release'; do
  if grep -q -- "$word" <<< "$body"; then fail "the workflow contains '$word'"; fi
done
ok "no gh release, git tag, git push or make_appcast"

# The release environment only in the signing job.
[ "$(grep -c 'environment:' <<< "$body")" = 1 ] || fail "the release environment is not used exactly once"
sign=$(sed -n '/^  sign:/,$p' "$wf")
grep -q '^    environment: release$' <<< "$sign" || fail "the release environment is not in the sign job"
ok "the release environment is used only in the signing job"

# Every action is pinned to a commit.
unpinned=$(grep -E '^\s*-?\s*uses:' <<< "$body" | grep -vE 'uses: \./' | grep -vE '@[0-9a-f]{40}( |$)' || true)
[ -z "$unpinned" ] || fail "an action is not pinned to a commit: $unpinned"
ok "every action is pinned to a commit"

# Only the DMG and its checksum are uploaded.
uploads=$(sed -n '/upload-artifact/,/retention-days/p' "$wf" | grep -E '^\s+dist-desktop/' | sed 's/^ *//' | tr '\n' ' ')
[ "$uploads" = "dist-desktop/*.dmg dist-desktop/*.dmg.sha256 " ] || fail "the upload is '$uploads'"
[ "$(grep -c 'upload-artifact@' <<< "$body")" = 1 ] || fail "more than one upload"
ok "only the DMG and its .sha256 are uploaded"

grep -q 'IRONPET_TEST_BUILD=1' "$wf" || fail "the sign step does not set IRONPET_TEST_BUILD=1"
grep -q 'IRONPET_REQUIRE_NOTARIZED=1' "$wf" || fail "the sign step does not require notarization"
ok "the sign step makes a test build and requires notarization"

# release.yml refuses a test version in the job that works out the version.
grep -q '== \*-test\.\*' "$release" || fail "release.yml does not refuse a -test. version"
grep -q 'is a test build version; test builds come from test-build-mac-desktop.yml' "$release" || fail "release.yml does not refuse a -test. version"
ok "release.yml refuses a version with -test."
