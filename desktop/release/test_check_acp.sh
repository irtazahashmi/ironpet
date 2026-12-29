#!/usr/bin/env bash
# Tests that the macOS and Linux packaging scripts stop, before any other work, when a chat adapter is missing or empty, and that the
# message names the adapter. Fake files only: no node, no build. Usage: desktop/release/test_check_acp.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

good="$work/good"
mkdir -p "$good"
for adapter in claude codex pi; do echo "export default 1" > "$good/$adapter.mjs"; done
"$here/check_acp_dir.sh" "$good" || fail "check_acp_dir.sh refused a complete folder"
ok "check_acp_dir.sh accepts a folder with all three adapters"

# The arguments name files that do not exist: a script that did other work first would fail on those, not on the adapter.
# Each entry is the script and its arguments, split on spaces when it runs.
scripts=("$here/macos/package_mac.sh /nope/app /nope/host /nope/front 1.2.3 7 $work/out" "$here/linux/package_deb.sh /nope/app 1.2.3 $work/out")
for adapter in claude codex pi; do
  for state in missing empty; do
    dir="$work/$adapter-$state"
    rm -rf "$dir"; cp -R "$good" "$dir"
    if [ "$state" = missing ]; then rm "$dir/$adapter.mjs"; else : > "$dir/$adapter.mjs"; fi
    for script in "${scripts[@]}"; do
      name="$(basename "${script%% *}")"
      err="$work/err"
      # shellcheck disable=SC2086
      ACP_DIR="$dir" bash $script > /dev/null 2> "$err"
      status=$?
      [ "$status" -ne 0 ] || fail "$name exited 0 with $adapter.mjs $state"
      [ "$(wc -l < "$err" | tr -d ' ')" = 1 ] || { cat "$err"; fail "$name with $adapter.mjs $state: want one line on stderr"; }
      grep -q "$adapter\.mjs" "$err" || { cat "$err"; fail "$name with $adapter.mjs $state: stderr does not name $adapter.mjs"; }
      for other in claude codex pi; do
        [ "$other" = "$adapter" ] || ! grep -q "$other\.mjs" "$err" || fail "$name with $adapter.mjs $state: stderr names $other.mjs too"
      done
    done
  done
done
ok "package_mac.sh and package_deb.sh stop and name the adapter when claude, codex or pi is missing or empty"

for script in "${scripts[@]}"; do
  name="$(basename "${script%% *}")"
  # shellcheck disable=SC2086
  if (unset ACP_DIR; bash $script > /dev/null 2> "$work/err"); then fail "$name ran without ACP_DIR"; fi
  grep -q ACP_DIR "$work/err" || fail "$name without ACP_DIR does not name ACP_DIR"
done
ok "package_mac.sh and package_deb.sh need ACP_DIR"

# A good folder gets past the adapter check: the next error is about the binary.
# The pet sheets come next, so the folder has the six (a PNG signature is all check_pets_dir.sh asks for).
pets="$work/pets"; mkdir -p "$pets"
for pet in ghost mochi hamster panda bunny cat; do printf '\x89PNG\r\n\x1a\nfake' > "$pets/$pet.png"; done
# IRONPET_SPARKLE_FRAMEWORK is set so package_mac.sh does not search .build/artifacts, which a clean checkout lacks (find would fail there).
ACP_DIR="$good" PETS_DIR="$pets" IRONPET_SPARKLE_FRAMEWORK="$work/Sparkle.framework" bash "$here/macos/package_mac.sh" /nope/app /nope/host /nope/front 1.2.3 7 "$work/out" > /dev/null 2> "$work/err"
grep -q "no binary at /nope/app" "$work/err" || { cat "$work/err"; fail "package_mac.sh did not go on past a complete adapter folder"; }
ok "package_mac.sh goes on when all adapters are there"

# build_adapters.sh says what is missing in one line. /usr/bin:/bin holds neither npm nor bun on a runner or a developer machine.
if PATH=/usr/bin:/bin command -v npm >/dev/null 2>&1; then
  echo "skip build_adapters.sh without npm: npm is in /usr/bin or /bin here"
else
  if PATH=/usr/bin:/bin bash "$root/scripts/build_adapters.sh" "$work/built" > /dev/null 2> "$work/err"; then fail "build_adapters.sh worked without npm"; fi
  if [ "$(wc -l < "$work/err" | tr -d ' ')" != 1 ] || ! grep -q "npm is not on PATH" "$work/err"; then cat "$work/err"; fail "build_adapters.sh without npm: want one line naming npm"; fi
  ok "build_adapters.sh names the tool that is missing"
fi
