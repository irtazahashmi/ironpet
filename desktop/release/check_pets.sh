#!/usr/bin/env bash
# Starts an IronPetHost from a package and checks that its pet gallery holds the six bundled pets, from the package's sheets.
# Usage: check_pets.sh <IronPetHost> --folder <dir> [--restart]
#   --folder  the folder the sheets must come from: <app>/Contents/Resources/pets on macOS, /usr/lib/ironpet/pets in the .deb.
#   --restart also picks Bunny, stops the host, starts it again on the same data folder and checks that Bunny is still the pet.
# The host runs with a temporary IRONPET_ROOT, a working directory outside the checkout and no IRONPET_PETS_DIR, on a free port, with
# --auto-allow, and is stopped by its own PID when the script ends. It needs bash, curl, sed, grep and shasum or sha256sum, so it runs on
# a macOS runner and in a bare ubuntu:24.04 container. The id of a pet in GET /v1/settings/pets is the first 8 bytes of the SHA-256 of
# its sheet's path, so the folder is checked by hashing the six paths it should have.
set -uo pipefail

PETS="ghost mochi hamster panda bunny cat"
WANT_NAMES="Ghost Mochi Hamster Panda Bunny Cat"
host="" folder="" restart=no
while [ $# -gt 0 ]; do
  case "$1" in
    --folder) folder="${2:?--folder needs a folder}"; shift 2 ;;
    --restart) restart=yes; shift ;;
    -*) echo "usage: check_pets.sh <IronPetHost> --folder <dir> [--restart]" >&2; exit 2 ;;
    *) host="$1"; shift ;;
  esac
done
[ -n "$host" ] && [ -n "$folder" ] || { echo "usage: check_pets.sh <IronPetHost> --folder <dir> [--restart]" >&2; exit 2; }
case "$host" in */*) ;; *) host="./$host" ;; esac
[ -x "$host" ] || { echo "error: $host is not an executable file" >&2; exit 1; }
host="$(cd "$(dirname "$host")" && pwd -P)/$(basename "$host")"

work="$(mktemp -d)"
mkdir "$work/cwd"
pid=""
fail() { echo "FAIL: $*" >&2; [ -f "$work/host.log" ] && { echo "--- host log" >&2; tail -n 20 "$work/host.log" >&2; }; exit 1; }
stop_host() {
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
  pid=""
}
cleanup() { stop_host; rm -rf "$work"; }
trap cleanup EXIT

sha() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }
sha_text() { printf '%s' "$1" | sha | sed 's/ .*//'; }
listening() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
free_port() {
  local p
  for _ in $(seq 1 200); do
    p=$((20000 + RANDOM % 30000))
    # The host also takes the next port for the phone front.
    if ! listening "$p" && ! listening $((p + 1)); then echo "$p"; return; fi
  done
  fail "no free port"
}

# Starts the host on the data folder and sets $port. Waits for the line that says it listens.
start_host() {
  port="$(free_port)" || exit 1 # fail inside $(...) only ends the subshell
  : > "$work/host.log"
  (cd "$work/cwd" && IRONPET_ROOT="$work/root" exec env -u IRONPET_PETS_DIR "$host" --port "$port" --auto-allow > "$work/host.log" 2>&1) &
  pid=$!
  for _ in $(seq 1 240); do
    grep -q "listening port=$port" "$work/host.log" && return 0
    kill -0 "$pid" 2>/dev/null || fail "the host stopped at start"
    sleep 0.25
  done
  fail "the host did not listen on port $port in 60 s"
}

api() { # api <method> <path> [json body]; prints the body, fails on a status of 300 or more
  local out status
  if [ $# -ge 3 ]; then
    out="$(curl -sS -m 20 -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d "$3" "http://127.0.0.1:$port$2")" || fail "$1 $2 did not answer"
  else
    out="$(curl -sS -m 20 -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $token" "http://127.0.0.1:$port$2")" || fail "$1 $2 did not answer"
  fi
  status="${out##*$'\n'}"
  [ "$status" -lt 300 ] || fail "$1 $2 answered $status: ${out%$'\n'*}"
  printf '%s' "${out%$'\n'*}"
}
field() { sed -n "s/.*\"$1\" *: *\"\\([^\"]*\\)\".*/\\1/p" | head -n 1; }
objects() { grep -o '{[^{}]*}'; }

pair() {
  local link code reply id secret poll
  link="$(grep '^pairing loopback ' "$work/host.log" | head -n 1)"
  code="$(printf '%s' "$link" | sed -n 's/.*[?&]c=\([^&]*\).*/\1/p')"
  [ -n "$code" ] || fail "the host printed no pairing line"
  reply="$(curl -sS -m 20 -X POST -H 'Content-Type: application/json' -d "{\"code\":\"$code\",\"device_name\":\"check_pets\"}" "http://127.0.0.1:$port/v1/pair")" || fail "POST /v1/pair did not answer"
  id="$(printf '%s' "$reply" | field pairing_id)"; secret="$(printf '%s' "$reply" | field secret)"
  [ -n "$id" ] && [ -n "$secret" ] || fail "POST /v1/pair answered $reply"
  for _ in $(seq 1 60); do
    poll="$(curl -sS -m 20 -H "X-Pairing-Secret: $secret" "http://127.0.0.1:$port/v1/pair/$id")" || fail "GET /v1/pair/$id did not answer"
    token="$(printf '%s' "$poll" | field token)"
    [ -n "$token" ] && return 0
    sleep 0.25
  done
  fail "pairing did not finish: $poll"
}

# Sets $names (space separated, in gallery order), $ids (the same order) and $selected (name of the selected pet).
read_gallery() {
  local json one
  json="$(api GET /v1/settings/pets)" || exit 1
  names="" ids="" selected=""
  while IFS= read -r one; do
    names="$names $(printf '%s' "$one" | field name)"
    ids="$ids $(printf '%s' "$one" | field id)"
    if printf '%s' "$one" | grep -q '"selected" *: *true'; then selected="$(printf '%s' "$one" | field name)"; fi
  done < <(printf '%s' "$json" | objects)
  names="${names# }"; ids="${ids# }"
}

# The id the host gives the sheet <folder>/<name>.png. Foundation drops a leading /private, so both spellings are tried.
expected_ids() { # expected_ids <name>; prints the candidates, one per line
  local real
  real="$(cd "$folder" && pwd -P)/$1.png"
  sha_text "$real" | cut -c1-16
  sha_text "${real#/private}" | cut -c1-16
}

start_host
pair
read_gallery
if [ "$names" != "$WANT_NAMES" ]; then
  if [ "$names" = "Ghost" ]; then fail "the gallery holds only Ghost (the one compiled into the host), want: $WANT_NAMES. Are the sheets in $folder?"; fi
  fail "the gallery holds '$names', want '$WANT_NAMES'"
fi
i=0
for name in $PETS; do
  i=$((i + 1))
  id="$(printf '%s' "$ids" | cut -d' ' -f"$i")"
  # Into a variable first: grep -q ending the pipe early makes the producer fail under pipefail.
  candidates="$(expected_ids "$name")"
  grep -qx "$id" <<< "$candidates" || fail "the pet $name has id $id, which is not the sheet $folder/$name.png"
done
echo "ok   the gallery lists: $names"
echo "ok   each of the six is the sheet in $folder"

if [ "$restart" = yes ]; then
  bunny="$(printf '%s' "$ids" | cut -d' ' -f5)"
  api POST /v1/settings/pet "{\"id\":\"$bunny\"}" >/dev/null
  read_gallery
  [ "$selected" = Bunny ] || fail "after picking Bunny the gallery has '$selected' selected"
  stop_host
  start_host
  read_gallery
  [ "$selected" = Bunny ] || fail "after the restart the gallery has '$selected' selected, want Bunny"
  pet="$(api GET /v1/pet)" || exit 1
  [ "$(printf '%s' "$pet" | field name)" = Bunny ] || fail "after the restart GET /v1/pet names '$(printf '%s' "$pet" | field name)', want Bunny: $pet"
  want_sha="$(sha "$folder/bunny.png" | sed 's/ .*//')"
  manifest="$(api GET /v1/assets/manifest)" || exit 1
  got_sha="$(printf '%s' "$manifest" | objects | grep '"id" *: *"pet.sprite"' | field sha256)"
  [ "$got_sha" = "$want_sha" ] || fail "after the restart the pet's sheet has hash '$got_sha', want $want_sha (the Bunny sheet)"
  echo "ok   Bunny is still the pet after the host restarts on the same data folder"
fi
