#!/usr/bin/env bash
# Draws the six bundled pet sheets into a folder. Usage: scripts/draw_pets.sh <out-dir>
# The desktop packages carry them (PETS_DIR of package_mac.sh, package_deb.sh and package.sh). tools/make_pet.swift needs AppKit, so
# this runs on a Mac only. The result is checked with desktop/release/check_pets_dir.sh before the script returns.
set -euo pipefail

[ "$(uname -s)" = Darwin ] || { echo "error: draw_pets.sh needs macOS (tools/make_pet.swift uses AppKit)" >&2; exit 1; }
out="${1:?usage: draw_pets.sh <out-dir>}"
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$out"
for pet in ghost mochi hamster panda bunny cat; do
  swift "$root/tools/make_pet.swift" "$pet" "$out/$pet.png" >/dev/null
done
"$root/desktop/release/check_pets_dir.sh" "$out"
