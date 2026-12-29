#!/usr/bin/env bash
# Sends one chat message to a packaged IronPetHost and checks that the chat's agent (Claude Code) answers it.
# Usage: check_chat.sh <IronPetHost> [--real]
#
# The host runs from the package, in a temporary data folder (IRONPET_ROOT) and a temporary working folder, so the checkout's
# sidecar/out cannot stand in for a missing adapter (ACPRuntime.adapterFile falls back to ./sidecar/out of the working folder).
# It pairs like the desktop app does, selects Claude Code and sends a message.
#
# Stub mode (default): a stub `claude` is first on PATH, so the host gets past its check for the agent's CLI and goes looking for
# the adapter. The check fails when the reply says "adapter is missing" and when no reply arrives in 60 seconds. The stub is not a
# real agent, so the turn may end in any other error, or in the notice that the machine needs a runtime (no Node 22), which is fine here.
# --real: the user's own PATH and the installed `claude`. The check fails unless an assistant message arrives in 180 seconds.
#
# Uses only bash, curl, sed and grep (and uname and cygpath on Windows). It stops the host by the PID it started.
# It runs on a Mac, on Linux and on Windows under Git Bash (release-windows.yml). On Windows the stub is also a claude.cmd and a copy of
# a system .exe, because the host there runs only a file with a PATHEXT extension that FileManager accepts as executable. IRONPET_ROOT
# and the host's PATH (IRONPET_LOGIN_PATH) are passed as Windows paths.
set -uo pipefail
host="${1:?usage: check_chat.sh <IronPetHost> [--real]}"
mode="${2:-stub}"
case "$mode" in stub | --real) ;; *) echo "usage: check_chat.sh <IronPetHost> [--real]" >&2; exit 2 ;; esac
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) windows=1 ;; *) windows="" ;; esac
# Git Bash reports no execute bit for some .exe files, so on Windows a regular file is enough.
if [ -n "$windows" ]; then [ -f "$host" ] || { echo "error: $host is not a file" >&2; exit 1; }
else [ -x "$host" ] || { echo "error: $host is not an executable file" >&2; exit 1; }; fi
host="$(cd "$(dirname "$host")" && pwd)/$(basename "$host")"
command -v curl >/dev/null 2>&1 || { echo "error: curl is not on PATH" >&2; exit 1; }

work="$(mktemp -d)"
pid=""
cleanup() {
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  fi
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; [ -s "$work/host.err" ] && { echo "--- host stderr" >&2; tail -20 "$work/host.err" >&2; }; exit 1; }

mkdir -p "$work/data" "$work/cwd" "$work/bin"
if [ "$mode" = stub ]; then
  printf '#!/bin/sh\necho "claude stub"\nexit 1\n' > "$work/bin/claude"
  chmod +x "$work/bin/claude"
  if [ -n "$windows" ]; then
    # The host lists an agent whose program it finds on its PATH and that FileManager.isExecutableFile accepts. A .cmd file may not pass
    # that test on Windows, so the stub is also a copy of a system .exe (never run: the host looks for the adapter before it starts the agent).
    printf '@echo claude stub\r\n@exit /b 1\r\n' > "$work/bin/claude.cmd"
    cp "$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32/hostname.exe" "$work/bin/claude.exe" || fail "cannot copy hostname.exe as the stub claude.exe"
  fi
  export PATH="$work/bin:$PATH"
else
  command -v claude >/dev/null 2>&1 || fail "--real needs the claude CLI on PATH"
fi

# A free port: the first of a random range that nothing accepts connections on.
port=""
for _ in $(seq 1 30); do
  candidate=$((20000 + RANDOM % 30000))
  if ! (exec 3<>"/dev/tcp/127.0.0.1/$candidate") 2>/dev/null; then port="$candidate"; break; fi
done
[ -n "$port" ] || fail "no free port found"

cd "$work/cwd" || exit 1
data_root="$work/data"
login_path=""
# An empty IRONPET_LOGIN_PATH would give the host an empty PATH, so the variable is set on Windows only.
if [ -n "$windows" ]; then
  data_root="$(cygpath -w "$work/data")"
  # Pass the PATH to the host in Windows form, as the host's own variable for it (LoginShell.resolve), so the lookup of claude
  # does not depend on how Git Bash converts PATH for a native program.
  login_path="$(cygpath -wp "$PATH")"
  export IRONPET_LOGIN_PATH="$login_path"
fi
IRONPET_ROOT="$data_root" "$host" --port "$port" --auto-allow > "$work/host.out" 2> "$work/host.err" &
pid=$!

for _ in $(seq 1 240); do
  grep -q 'pairing loopback' "$work/host.out" 2>/dev/null && break
  kill -0 "$pid" 2>/dev/null || fail "the host exited before it printed its pairing line"
  sleep 0.25
done
grep -q 'pairing loopback' "$work/host.out" || fail "the host did not print its pairing line in 60 seconds"
link="$(sed -n 's/.*pairing loopback \([^ ]*\).*/\1/p' "$work/host.out" | sed -n 1p)"
code="$(printf '%s' "$link" | sed -n 's/.*[?&]c=\([^&]*\).*/\1/p')"
[ -n "$code" ] || fail "no pairing code in: $link"
# The code is percent-encoded in the link. Decode the few characters it can hold.
code="$(printf '%s' "$code" | sed 's/%2B/+/g; s/%2F/\//g; s/%3D/=/g; s/%2b/+/g; s/%2f/\//g; s/%3d/=/g')"
base="http://127.0.0.1:$port"
echo "host $pid on port $port"

json_field() { sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p" | sed -n 1p; }

accepted="$(curl -sS --max-time 20 -X POST "$base/v1/pair" -H 'Content-Type: application/json' \
  -d "{\"code\":\"$code\",\"device_name\":\"release-check\",\"device_kind\":\"mac\"}")" || fail "POST /v1/pair failed"
pairing="$(printf '%s' "$accepted" | json_field pairing_id)"
secret="$(printf '%s' "$accepted" | json_field secret)"
[ -n "$pairing" ] && [ -n "$secret" ] || fail "pairing was not accepted: $accepted"
token=""
for _ in $(seq 1 40); do
  answer="$(curl -sS --max-time 20 "$base/v1/pair/$pairing" -H "X-Pairing-Secret: $secret")" || fail "GET /v1/pair/$pairing failed"
  token="$(printf '%s' "$answer" | json_field token)"
  [ -n "$token" ] && break
  case "$answer" in *pending*) sleep 0.25 ;; *) fail "pairing ended as: $answer" ;; esac
done
[ -n "$token" ] || fail "the host did not allow the pairing"
auth="Authorization: Bearer $token"

# The chat's agent may not be Claude Code (the first agent of the catalog is the default). Choose it the way the desktop app does.
selected="$(curl -sS --max-time 20 -o "$work/options.out" -w '%{http_code}' -X PATCH "$base/v1/chat/options" -H "$auth" -H 'Content-Type: application/json' -d '{"agent":"claude"}')" || fail "PATCH /v1/chat/options failed"
case "$selected" in 2??) echo "agent: claude" ;; *) fail "choosing Claude Code answered $selected: $(cat "$work/options.out") (stub folder: $(find "$work/bin" -type f | tr '\n' ' '), host PATH: ${login_path:-$PATH})" ;; esac

text='Reply with OK'
if [ "$mode" = stub ]; then wait_seconds=60; else wait_seconds=180; fi
# The client id has to be a UUID. Built from $RANDOM, because uuidgen is not on every machine this runs on.
client_id="$(printf '%04x%04x-%04x-4%03x-a%03x-%04x%04x%04x' $((RANDOM)) $((RANDOM)) $((RANDOM)) $((RANDOM % 4096)) $((RANDOM % 4096)) $((RANDOM)) $((RANDOM)) $((RANDOM)))"
sent="$(curl -sS --max-time 20 -o "$work/send.out" -w '%{http_code}' -X POST "$base/v1/chat/current/messages" -H "$auth" -H 'Content-Type: application/json' \
  -d "{\"text\":\"$text\",\"client_id\":\"$client_id\"}")" || fail "POST /v1/chat/current/messages failed"
case "$sent" in 2??) ;; *) fail "sending the message answered $sent: $(cat "$work/send.out")" ;; esac

reply=""
kind=""
for _ in $(seq 1 $((wait_seconds * 2))); do
  curl -sS --max-time 20 "$base/v1/chat/current" -H "$auth" > "$work/chat.out" || fail "GET /v1/chat/current failed"
  if grep -q '"kind" *: *"assistant"' "$work/chat.out"; then kind=assistant; break; fi
  if grep -q '"kind" *: *"error"' "$work/chat.out"; then kind=error; break; fi
  # A machine with no Node 22 (the ubuntu:24.04 of check_deb.sh has apt's Node 18) offers to download a runtime. The host looks for the
  # adapter before it looks for the runtime, so that notice means the adapter was found.
  if [ "$mode" = stub ] && grep -q '"notice" *: *"[^"]*needs a runtime' "$work/chat.out"; then kind=notice; break; fi
  sleep 0.5
done
reply="$(cat "$work/chat.out" 2>/dev/null)"
echo "chat after $kind: $reply" | cut -c1-"${CHECK_CHAT_WIDTH:-600}"
[ -n "$kind" ] || fail "no assistant or error item in $wait_seconds seconds"
if grep -q 'adapter is missing' "$work/chat.out"; then
  missing="$(sed -n 's/.*The \([A-Za-z0-9_.-]*\) adapter is missing.*/\1/p' "$work/chat.out" | sed -n 1p)"
  fail "the package has no ${missing:+$missing }chat adapter: the reply says the adapter is missing"
fi
if [ "$mode" = --real ] && [ "$kind" != assistant ]; then fail "the agent did not answer, the chat ended in an error"; fi
echo "ok   chat with $host ($mode): $kind item, no missing adapter"
