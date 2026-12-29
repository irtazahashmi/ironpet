#!/usr/bin/env bash
# Checks that the chat adapters of a package can be loaded. Usage: check_acp.sh <acp-dir>
# Each of claude.mjs, codex.mjs and pi.mjs has to exist, be non-empty and pass `node --check`. The claude and pi adapters also have to
# answer `initialize` with their CLIs stubbed by /usr/bin/true, as scripts/check_adapters.sh does. Codex is not started: its adapter
# launches `codex app-server`, which has nothing to say without the real binary. Needs Node 22.
# Never run it where a secret is present: it starts the adapters.
set -uo pipefail
dir="${1:?usage: check_acp.sh <acp-dir>}"
here="$(cd "$(dirname "$0")" && pwd)"
"$here/check_acp_dir.sh" "$dir" || exit 1
command -v node >/dev/null 2>&1 || { echo "error: node is not on PATH" >&2; exit 1; }
true_bin="$(command -v true)"
[ -x /usr/bin/true ] && true_bin=/usr/bin/true
init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}'
status=0
for adapter in claude codex pi; do
  if node --check "$dir/$adapter.mjs" 2>/dev/null; then echo "ok   $adapter.mjs parses"; else echo "FAIL: $dir/$adapter.mjs does not parse" >&2; status=1; fi
done
[ "$status" = 0 ] || exit 1
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
answer() { # <adapter> <env assignment>
  (printf '%s\n' "$init"; sleep 3) | env "$2" node "$dir/$1.mjs" > "$tmp" 2>/dev/null || true
  if grep -q '"protocolVersion"' "$tmp"; then echo "ok   $1 answers initialize"; else echo "FAIL: $1 did not answer initialize" >&2; status=1; fi
}
answer claude "CLAUDE_CODE_EXECUTABLE=$true_bin"
answer pi "PI_ACP_PI_COMMAND=$true_bin"
exit "$status"
