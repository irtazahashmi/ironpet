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

# Triggers: workflow_dispatch only, with one input, update_test_key.
triggers=$(sed -n '/^on:/,/^[a-z]/p' "$wf" | grep -v '^on:' | grep -E '^  [a-z_]+:' | sed 's/[: ]//g' | tr '\n' ' ')
[ "$triggers" = "workflow_dispatch " ] || fail "triggers are '$triggers', want only workflow_dispatch"
input_names=$(sed -n '/^on:/,/^[a-z]/p' "$wf" | sed -n '/^    inputs:/,$p' | grep -E '^      [a-z_]+:$' | sed 's/[: ]//g' | tr '\n' ' ')
[ "$input_names" = "update_test_key " ] || fail "the inputs are '$input_names', want only update_test_key"
sed -n '/^    inputs:/,/^[a-z]/p' "$wf" | grep -q 'required: false' || fail "update_test_key is required"
ok "only workflow_dispatch starts it, with one optional input, update_test_key"

# The key is checked as base64 of 32 bytes, one line on failure, and reaches every script through env:, never ${{ }} inside run:.
grep -qF '^[0-9A-Za-z+/]{43}=$' "$wf" || fail "update_test_key is not checked as 43 base64 characters and ="
grep -q 'update_test_key is not the base64 of a 32-byte public key' "$wf" || fail "no one-line error for a bad update_test_key"
# Every line that reads the input is an env: entry (NAME: ${{ ... }}), so none sits in a run: script.
stray=$(grep -F 'inputs.update_test_key' <<< "$body" | grep -vE '^\s+[A-Z_]+: \$\{\{ ' || true)
[ -z "$stray" ] || fail "update_test_key is used outside an env: entry: $stray"
ok "update_test_key is validated as base64 of 32 bytes and passed through env:, not inside run:"

# With the input the key replaces the release key in the sign step and the DMG check, the archive is made and uploaded.
[ "$(grep -c "IRONPET_SPARKLE_PUBLIC_KEY: \${{ inputs.update_test_key != '' && inputs.update_test_key || vars.SPARKLE_PUBLIC_ED_KEY }}" "$wf")" = 2 ] || fail "the sign step and the DMG check do not both take the test key over the release key"
grep -q "IRONPET_UPDATE_TEST_KEY: \${{ inputs.update_test_key != '' && '1' || '' }}" "$wf" || fail "the sign step does not set IRONPET_UPDATE_TEST_KEY from the input"
grep -q 'dist-desktop/IronPet-Desktop-\*.zip' "$wf" || fail "the zip is not uploaded"
grep -q 'Update archive with test key: ' "$wf" || fail "the summary does not say whether the update archive was made"
ok "the test key replaces the release key in the sign step and the DMG check, sets IRONPET_UPDATE_TEST_KEY, and the zip is uploaded"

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

# Only the DMG, its checksum and the update archive (made only with update_test_key) are uploaded.
uploads=$(sed -n '/upload-artifact/,/retention-days/p' "$wf" | grep -E '^\s+dist-desktop/' | sed 's/^ *//' | tr '\n' ' ')
[ "$uploads" = "dist-desktop/*.dmg dist-desktop/*.dmg.sha256 dist-desktop/IronPet-Desktop-*.zip " ] || fail "the upload is '$uploads'"
[ "$(grep -c 'upload-artifact@' <<< "$body")" = 1 ] || fail "more than one upload"
ok "only the DMG, its .sha256 and the update archive are uploaded"

grep -q 'IRONPET_TEST_BUILD=1' "$wf" || fail "the sign step does not set IRONPET_TEST_BUILD=1"
grep -q 'IRONPET_REQUIRE_NOTARIZED=1' "$wf" || fail "the sign step does not require notarization"
ok "the sign step makes a test build and requires notarization"

# release.yml refuses a test version in the job that works out the version.
grep -q '== \*-test\.\*' "$release" || fail "release.yml does not refuse a -test. version"
grep -q 'is a test build version; test builds come from test-build-mac-desktop.yml' "$release" || fail "release.yml does not refuse a -test. version"
ok "release.yml refuses a version with -test."
