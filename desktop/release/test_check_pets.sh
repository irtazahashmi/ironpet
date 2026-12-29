#!/usr/bin/env bash
# Checks the pet sheet checks of the desktop packages with fake files: check_pets_dir.sh names each missing, empty or non-PNG sheet,
# and every script that lists the six pets lists the ones of PetLibrary.builtInNames, in its order.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

NAMES="ghost mochi hamster panda bunny cat"
png() { printf '\x89PNG\r\n\x1a\nfake' > "$1"; }
fresh() { rm -rf pets; mkdir pets; for n in $NAMES; do png "pets/$n.png"; done; }

fresh
"$here/check_pets_dir.sh" pets 2> log
[ ! -s log ] || { echo "FAIL: a complete folder printed: $(cat log)" >&2; exit 1; }
echo "ok   check_pets_dir.sh accepts six PNG sheets"

for n in $NAMES; do
  for broken in missing empty text; do
    fresh
    case $broken in
      missing) rm "pets/$n.png" ;;
      empty) : > "pets/$n.png" ;;
      text) echo "not a png" > "pets/$n.png" ;;
    esac
    if "$here/check_pets_dir.sh" pets 2> log; then echo "FAIL: $broken $n.png passed" >&2; exit 1; fi
    grep -q "pets/$n.png" log || { echo "FAIL: $broken $n.png: the message does not name it: $(cat log)" >&2; exit 1; }
    [ "$(grep -c . log)" = 1 ] || { echo "FAIL: $broken $n.png: more than one line: $(cat log)" >&2; exit 1; }
  done
done
echo "ok   check_pets_dir.sh fails and names pets/<name>.png for each of the six missing, empty and not a PNG"

rm -rf pets
if "$here/check_pets_dir.sh" pets 2> log; then echo "FAIL: a missing folder passed" >&2; exit 1; fi
[ "$(grep -c 'is missing' log)" = 6 ] || { echo "FAIL: a missing folder did not name all six: $(cat log)" >&2; exit 1; }
echo "ok   check_pets_dir.sh names all six when the folder is missing"

# The six names live in five places. They have to be PetLibrary's, in its order.
want=$(sed -n 's/.*builtInNames = \[\(.*\)\].*/\1/p' "$repo/Sources/IronPetCore/Pet/PetLibrary.swift" | tr -d '" ' | tr ',' ' ')
[ "$want" = "$(echo $NAMES)" ] || { echo "FAIL: PetLibrary.builtInNames is [$want], this test expects [$NAMES]" >&2; exit 1; }
check_list() { # check_list <file> <regexp before the names>
  local got
  got=$(sed -n "s/.*$2\"\{0,1\}\(ghost mochi hamster panda bunny cat\).*/\1/p" "$1" | head -n 1)
  [ "$got" = "$want" ] || { echo "FAIL: $1 lists [$got], want [$want]" >&2; exit 1; }
}
check_list "$here/check_pets_dir.sh" 'PETS='
check_list "$here/check_pets.sh" 'PETS='
check_list "$repo/scripts/draw_pets.sh" 'for pet in '
check_list "$repo/.github/workflows/release-windows.yml" 'for pet in '
want_titles="Ghost Mochi Hamster Panda Bunny Cat"
grep -q "WANT_NAMES=\"$want_titles\"" "$here/check_pets.sh" || { echo "FAIL: check_pets.sh WANT_NAMES is not [$want_titles]" >&2; exit 1; }
echo "ok   the scripts list the pets of PetLibrary.builtInNames in order"

# The packaging scripts stop at once, before any other work, when a sheet is missing, empty or not a PNG. Both check the folder before
# they read their arguments or any binary, so fake adapters are all they need and no dpkg or codesign tool runs.
mkdir acp
for a in claude codex pi; do echo "export {}" > "acp/$a.mjs"; done
for script in "$here/macos/package_mac.sh" "$here/linux/package_deb.sh"; do
  short=$(basename "$script")
  for n in $NAMES; do
    for broken in missing empty text; do
      fresh
      case $broken in
        missing) rm "pets/$n.png" ;;
        empty) : > "pets/$n.png" ;;
        text) echo "not a png" > "pets/$n.png" ;;
      esac
      if ACP_DIR=acp PETS_DIR=pets bash "$script" 2> log; then echo "FAIL: $short passed with $broken $n.png" >&2; exit 1; fi
      grep -q "pets/$n.png" log || { echo "FAIL: $short, $broken $n.png: the message does not name it: $(cat log)" >&2; exit 1; }
      [ "$(grep -c . log)" = 1 ] || { echo "FAIL: $short, $broken $n.png: more than the one error line: $(cat log)" >&2; exit 1; }
    done
  done
  if ACP_DIR=acp bash "$script" 2> log; then echo "FAIL: $short passed without PETS_DIR" >&2; exit 1; fi
  grep -q PETS_DIR log || { echo "FAIL: $short without PETS_DIR does not say so: $(cat log)" >&2; exit 1; }
done
echo "ok   package_mac.sh and package_deb.sh stop first, naming pets/<name>.png, for each of the six missing, empty and not a PNG, and without PETS_DIR"
