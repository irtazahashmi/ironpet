#!/usr/bin/env bash
# Checks the app's own update on Linux, the way a user meets it. Usage: check_update.sh <old.deb> <new.deb> <new.deb.sig>
#
# <old.deb> is an e2e-hooks build of version A, built with the public key of a throwaway key pair and IRONPET_VERSION=A. <new.deb> is
# version B (higher) and <new.deb.sig> its signature, made with the private half (openssl, as the workflow does it). Nothing here is
# published: a fake release list and the new package are served on 127.0.0.1 inside a fresh ubuntu:24.04 container (docker is needed),
# and IRONPET_UPDATE_FEED points the old app at them. IRONPET_E2E_ELEVATE is empty, so the old app runs apt-get directly as root, because
# the container has no polkit. In the container it:
#   1. installs A, writes a desktop-settings.json, starts the app under Xvfb with a script (check-updates, wait-update-ready,
#      restart-to-update), and records the pairing file and the settings
#   2. waits for the app to finish the update: dpkg must show B, a new ironpet process must run (not the one that started), IronPetHost
#      must answer /v1/server with version B, and the pairing file and the settings must be as before
set -euo pipefail

if [ "${1:-}" = "--inside" ]; then
  shift
  old_version="$1"; new_version="$2"
  fail=0
  note() { printf '\n== %s\n' "$*"; }
  bad() { echo "FAIL: $*" >&2; fail=1; }
  export DEBIAN_FRONTEND=noninteractive

  note "install version $old_version and the tools"
  apt-get update -qq
  apt-get install -y -qq /pkg/old.deb > /dev/null
  apt-get install -y -qq --no-install-recommends xvfb xauth x11-utils psmisc procps curl ca-certificates python3 jq > /dev/null
  [ "$(dpkg-query -W -f='${Version}' ironpet)" = "$old_version" ] || { bad "dpkg does not show $old_version"; exit 1; }

  export HOME=/tmp/home XDG_CONFIG_HOME=/tmp/home/.config XDG_DATA_HOME=/tmp/home/.local/share
  rm -rf "$HOME" /tmp/out && mkdir -p "$XDG_CONFIG_HOME/IronPet" /tmp/out
  config="$XDG_CONFIG_HOME/IronPet"
  # The first start is past onboarding, and the file holds values that the update must not change.
  printf '{"onboarding_done":true,"auto_hide":true}\n' > "$config/desktop-settings.json"

  note "serve the fake release list on 127.0.0.1:8123"
  mkdir -p /feed/v"$new_version"
  cp /pkg/new.deb "/feed/v$new_version/IronPet-$new_version-linux-amd64.deb"
  cp /pkg/new.deb.sig "/feed/v$new_version/IronPet-$new_version-linux-amd64.deb.sig"
  base="http://127.0.0.1:8123/v$new_version/IronPet-$new_version-linux-amd64.deb"
  jq -n --arg v "$new_version" --arg base "$base" '[{tag_name: ("v" + $v), html_url: ("https://github.com/irtazahashmi/ironpet/releases/tag/v" + $v), draft: false, prerelease: false,
    assets: [{name: ("IronPet-" + $v + "-linux-amd64.deb"), browser_download_url: $base}, {name: ("IronPet-" + $v + "-linux-amd64.deb.sig"), browser_download_url: ($base + ".sig")}]}]' > /feed/releases
  (cd /feed && python3 -m http.server 8123 --bind 127.0.0.1 > /tmp/feed.log 2>&1 &)
  for _ in $(seq 1 20); do curl -fs http://127.0.0.1:8123/releases > /dev/null && break; sleep 0.5; done

  cat > /tmp/update.script <<SCRIPT
open settings.general
check-updates
wait-update-ready 180
dump-updates
restart-to-update
SCRIPT

  note "start version $old_version under Xvfb, with the update script"
  xvfb-run -a -s "-screen 0 1280x800x24" sh -c '
    IRONPET_E2E_SCRIPT=/tmp/update.script IRONPET_E2E_OUT=/tmp/out IRONPET_UPDATE_FEED=http://127.0.0.1:8123/releases IRONPET_E2E_ELEVATE= \
      ironpet 2> /tmp/old-app.err &
    old_pid=$!
    echo "$old_pid" > /tmp/old.pid
    # A process that ended but was not reaped yet still answers kill -0.
    alive() { state="$(ps -o stat= -p "$1" 2> /dev/null || true)"; [ -n "$state" ] && [ "${state#Z}" = "$state" ]; }
    # The pairing file appears when the app has started its server.
    for _ in $(seq 1 120); do [ -s "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json" ] && break; sleep 1; done
    cp "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json" /tmp/pairing.before
    jq -S "{onboarding_done, auto_hide}" "$XDG_CONFIG_HOME/IronPet/desktop-settings.json" > /tmp/settings.before
    # The old app updates, stops its server, starts the new version and quits. Wait for the old process to go and a new one to come.
    for _ in $(seq 1 240); do
      new_pid="$(pgrep -x ironpet | grep -vx "$old_pid" | head -1 || true)"
      if [ -n "$new_pid" ] && ! alive "$old_pid"; then break; fi
      sleep 1
    done
    echo "${new_pid:-}" > /tmp/new.pid
    # The new server needs a moment to listen.
    for _ in $(seq 1 120); do pgrep -x IronPetHost > /dev/null && [ -s "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json" ] && break; sleep 1; done
    sleep 10
    base_url="$(jq -r .base_url "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json")"
    token="$(jq -r .token "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json")"
    for _ in $(seq 1 60); do
      curl -fs -H "Authorization: Bearer $token" "$base_url/v1/server" > /tmp/server.json 2> /dev/null && break; sleep 1
    done
    cp "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json" /tmp/pairing.after
    jq -S "{onboarding_done, auto_hide}" "$XDG_CONFIG_HOME/IronPet/desktop-settings.json" > /tmp/settings.after
    ls -l /proc/"$(cat /tmp/new.pid)"/exe > /tmp/new.exe 2>&1 || true
    killall IronPetHost ironpet-front 2> /dev/null; sleep 1; killall ironpet 2> /dev/null; true
  '
  echo "--- old app stderr"; grep -v '^\[' /tmp/old-app.err | head -40; echo "---"
  echo "--- updates.json"; cat /tmp/out/updates.json 2> /dev/null || echo "(none)"

  note "what the update did"
  if [ "$(jq -r '.button.enabled' /tmp/out/updates.json 2> /dev/null)" = true ] && [ "$(jq -r '.line' /tmp/out/updates.json)" = "IronPet $new_version is ready" ]; then
    echo "ok: Settings showed \"IronPet $new_version is ready\" with Restart to update"
  else bad "Settings did not show \"IronPet $new_version is ready\" with an enabled button"; fi
  [ "$(dpkg-query -W -f='${Version}' ironpet)" = "$new_version" ] && echo "ok: dpkg shows $new_version" || bad "dpkg does not show $new_version"
  [ "$(/usr/bin/ironpet --version)" = "$new_version" ] && echo "ok: /usr/bin/ironpet is $new_version" || bad "/usr/bin/ironpet is not $new_version"
  new_pid="$(cat /tmp/new.pid)"
  if [ -n "$new_pid" ] && [ "$new_pid" != "$(cat /tmp/old.pid)" ]; then echo "ok: a new ironpet process ran ($new_pid)"; else bad "no new ironpet process"; fi
  if [ "$(jq -r .version /tmp/server.json 2> /dev/null)" = "$new_version" ]; then echo "ok: IronPetHost reports $new_version"; else bad "IronPetHost does not report $new_version: $(cat /tmp/server.json 2> /dev/null)"; fi
  cmp -s /tmp/pairing.before /tmp/pairing.after && echo "ok: the pairing file is unchanged" || bad "the pairing file changed"
  cmp -s /tmp/settings.before /tmp/settings.after && echo "ok: the settings are unchanged" || bad "desktop-settings.json changed"
  if [ -e "$XDG_CONFIG_HOME/IronPet/updates"/*.part ] 2> /dev/null; then bad "a .part file is left"; fi

  if [ "$fail" = 0 ]; then echo; echo "check_update: all checks passed"; else echo; echo "check_update: FAILED" >&2; fi
  exit "$fail"
fi

old="${1:?usage: check_update.sh <old.deb> <new.deb> <new.deb.sig>}"
new="${2:?usage: check_update.sh <old.deb> <new.deb> <new.deb.sig>}"
sig="${3:?usage: check_update.sh <old.deb> <new.deb> <new.deb.sig>}"
for f in "$old" "$new" "$sig"; do test -f "$f" || { echo "error: $f is not a file" >&2; exit 1; }; done
here="$(cd "$(dirname "$0")" && pwd)"
abs() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
# The versions come from the packages. OLD_VERSION and NEW_VERSION name them where dpkg-deb is not installed (a Mac).
old_version="${OLD_VERSION:-$(dpkg-deb -f "$old" Version | sed 's/~/-/g')}"
new_version="${NEW_VERSION:-$(dpkg-deb -f "$new" Version | sed 's/~/-/g')}"
docker run --rm -v "$(abs "$old")":/pkg/old.deb:ro -v "$(abs "$new")":/pkg/new.deb:ro -v "$(abs "$sig")":/pkg/new.deb.sig:ro \
  -v "$here/check_update.sh":/pkg/check_update.sh:ro ubuntu:24.04 bash /pkg/check_update.sh --inside "$old_version" "$new_version"
