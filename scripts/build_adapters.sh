#!/usr/bin/env bash
# Builds the chat adapters claude.mjs, codex.mjs and pi.mjs into <out-dir>, the same steps as scripts/bundle.sh and the Windows
# release: no optional dependencies (the agents' own platform binaries stay out), then one Bun bundle per adapter for Node.
# Usage: scripts/build_adapters.sh <out-dir>
# Needs npm and bun on PATH. The desktop packages for macOS and Linux and the Windows zip copy the result.
set -euo pipefail
out="${1:?usage: build_adapters.sh <out-dir>}"
root="$(cd "$(dirname "$0")/.." && pwd)"
for tool in npm bun; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool is not on PATH; the chat adapters cannot be built without npm and bun" >&2; exit 1; }
done
mkdir -p "$out"
out="$(cd "$out" && pwd)"
cd "$root/sidecar"
npm ci --omit=optional --ignore-scripts --no-audit --no-fund >/dev/null
for adapter in claude codex pi; do
  rm -f "$out/$adapter.mjs"
  bun build --minify --target=node --format=esm "$adapter.mjs" --outfile "$out/$adapter.mjs" >/dev/null
done
ls -l "$out"
