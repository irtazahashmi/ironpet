#!/bin/bash
# Starts the bundled ACP adapters with the user's `node` and checks that they answer `initialize`.
# The adapters' CLIs are stubbed with /usr/bin/true, so no agent needs to be installed. Codex is not started here:
# its adapter launches `codex app-server` and has nothing to say without a real binary.
# Usage: scripts/check_adapters.sh [build/IronPet.app]
set -uo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build/IronPet.app}"
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}'
status=0
for adapter in claude codex pi; do
  [ -f "$APP/Contents/Resources/acp/$adapter.mjs" ] || { echo "missing: $adapter.mjs"; status=1; }
done
check() {
  local name=$1; shift
  local out; out=$(mktemp)
  (printf '%s\n' "$INIT"; sleep 3) | env "$@" node "$APP/Contents/Resources/acp/$name.mjs" > "$out" 2>/dev/null || true
  if grep -q '"protocolVersion"' "$out"; then echo "ok: $name answers initialize"; else echo "FAIL: $name did not answer initialize"; status=1; fi
  rm -f "$out"
}
check claude CLAUDE_CODE_EXECUTABLE=/usr/bin/true
check pi PI_ACP_PI_COMMAND=/usr/bin/true
# Size guard: the bundle holds three adapters and no agent, runtime or model. The main executable is exempt from the
# 20 MB limit because it links FluidAudio (speaker recognition), whose text-processing library alone is about 57 MB
# before dead-stripping. It has its own, higher limit. The diarization models are downloaded on first use, never bundled.
# The executable grows with features and links FluidAudio, so the limit was raised from 70 MB to 80 MB on 2026-11-26 and from 80 MB to 90 MB on 2026-12-05 (the daily journal).
if [ -n "$(find "$APP" -size +20M ! -path "$APP/Contents/MacOS/IronPet")" ]; then echo "FAIL: a resource over 20 MB is in the app bundle"; status=1; else echo "ok: no resource over 20 MB in the bundle"; fi
size=$(stat -f%z "$APP/Contents/MacOS/IronPet")
if [ -n "$(find "$APP/Contents/MacOS" -size +90M)" ]; then echo "FAIL: the executable is over 90 MB ($size bytes)"; status=1; else echo "ok: the executable is under 90 MB ($size bytes)"; fi
exit $status
