#!/usr/bin/env bash
# Stops with one line naming the adapter when claude.mjs, codex.mjs or pi.mjs is missing or empty in <dir>.
# Usage: check_acp_dir.sh <dir>
# The packages of macOS and Linux call it before any other work, as package.sh does for Windows.
set -euo pipefail
dir="${1:?usage: check_acp_dir.sh <dir>}"
for adapter in claude codex pi; do
  if [ ! -s "$dir/$adapter.mjs" ]; then
    echo "error: $dir/$adapter.mjs is missing or empty; build the adapters first (scripts/build_adapters.sh <out-dir>)" >&2
    exit 1
  fi
done
