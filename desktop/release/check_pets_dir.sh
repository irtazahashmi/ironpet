#!/usr/bin/env bash
# Checks a folder of pet sheets before a package takes it. Usage: check_pets_dir.sh <dir>
# The six bundled pets (PetLibrary.builtInNames) must each be <dir>/<name>.png, non-empty and starting with the PNG signature.
# Prints one error line per sheet that is not, naming the file, and exits 1. Needs only bash, head and od, so a Mac runner and a bare
# Linux container both have it.
set -uo pipefail

PETS="ghost mochi hamster panda bunny cat"
dir="${1:?usage: check_pets_dir.sh <dir>}"
bad=0
for name in $PETS; do
  file="$dir/$name.png"
  if [ ! -f "$file" ]; then
    echo "error: $file is missing" >&2; bad=1
  elif [ ! -s "$file" ]; then
    echo "error: $file is empty" >&2; bad=1
  elif [ "$(head -c 8 "$file" | od -An -tx1 | tr -d ' \n')" != "89504e470d0a1a0a" ]; then
    echo "error: $file is not a PNG" >&2; bad=1
  fi
done
exit "$bad"
