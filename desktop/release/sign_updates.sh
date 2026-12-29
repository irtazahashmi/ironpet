#!/usr/bin/env bash
# Writes <file>.sig for each update file the desktop app installs by itself (the Linux .deb, the Windows .zip).
# Usage: sign_updates.sh <file>...
#
# The signature is Sparkle's: base64 of a 64-byte Ed25519 signature over the raw bytes of the file, made with `sign_update` from the
# Sparkle package, the way scripts/make_appcast.sh signs the Mac archive. The desktop app checks it with the public key it was built with
# (IRONPET_UPDATE_PUBLIC_KEY, from SPARKLE_PUBLIC_ED_KEY) before it installs anything.
#
# SPARKLE_ED_PRIVATE_KEY is the private key (the base64 text `generate_keys -x` writes). It goes to sign_update on standard input, so it
# never appears in a process list, and nothing here prints it. Without it the script prints a notice and exits 0 without writing a file:
# the release is as it was, and the apps fall back to the notice. SPARKLE_PUBLIC_ED_KEY is the public key. Each signature is checked
# before the script succeeds, and the script fails when the private key is not the pair of that public key, so a release never ships a
# signature the apps would reject.
#
# SPARKLE_SIGN_UPDATE names the sign_update program (default: the one `swift package resolve` puts in .build/artifacts).
# SPARKLE_PUBLIC_KEY_TOOL is the command that reads a private key on standard input and prints its public key (default: swift
# tools/sparkle_public_key.swift). Both are replaced by the test.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ $# -eq 0 ]; then echo "usage: sign_updates.sh <file>..." >&2; exit 2; fi
if [ -z "${SPARKLE_ED_PRIVATE_KEY:-}" ]; then
  echo "::notice::SPARKLE_ED_PRIVATE_KEY is not set, so the update files have no .sig. Installed desktop apps will only show the notice for this release."
  exit 0
fi
public="${SPARKLE_PUBLIC_ED_KEY:-}"
if [ -z "$public" ]; then echo "error: SPARKLE_PUBLIC_ED_KEY is not set, so the signatures cannot be checked" >&2; exit 1; fi

sign_update="${SPARKLE_SIGN_UPDATE:-$(find .build/artifacts -path '*/bin/sign_update' -type f 2>/dev/null | sed -n 1p)}"
if [ -z "$sign_update" ] || [ ! -x "$sign_update" ]; then
  echo "error: sign_update was not found in .build/artifacts; run swift package resolve first" >&2
  exit 1
fi

derived="$(printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | ${SPARKLE_PUBLIC_KEY_TOOL:-swift tools/sparkle_public_key.swift})" || {
  echo "error: SPARKLE_ED_PRIVATE_KEY is not the base64 of a 32-byte seed (generate_keys -x writes that format)" >&2
  exit 1
}
if [ "$derived" != "$public" ]; then
  echo "error: SPARKLE_ED_PRIVATE_KEY does not match SPARKLE_PUBLIC_ED_KEY ($public). Apps would reject every update." >&2
  exit 1
fi

for file in "$@"; do
  if [ ! -f "$file" ]; then echo "error: $file does not exist" >&2; exit 1; fi
  signature="$(printf '%s\n' "$SPARKLE_ED_PRIVATE_KEY" | "$sign_update" --ed-key-file - -p "$file")"
  if [ -z "$signature" ]; then echo "error: sign_update printed no signature for $file" >&2; exit 1; fi
  if ! printf '%s\n' "$SPARKLE_ED_PRIVATE_KEY" | "$sign_update" --ed-key-file - --verify "$file" "$signature" > /dev/null 2>&1; then
    echo "error: the signature of $file does not verify" >&2
    exit 1
  fi
  printf '%s\n' "$signature" > "$file.sig"
  echo "signed $file ($(wc -c < "$file.sig" | tr -d ' ') bytes of signature)"
done
