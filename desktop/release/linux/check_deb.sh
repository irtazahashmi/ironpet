#!/usr/bin/env bash
# Checks the Linux package the way a user's machine meets it. Usage: check_deb.sh <deb>
#
# It starts a fresh ubuntu:24.04 container (docker is needed on the machine that runs this), so no package of the build machine can
# hide a library that the package's Depends line lacks. In the container it:
#   1. installs the .deb with apt-get install -y ./<deb>, and checks the files, `ldd` (no "not found"), the desktop entry and the icons
#   2. on x86_64, checks that the binary has no zmm register (an AVX-512 build crashes on a CPU without it)
#   3. starts the app under Xvfb with the lavapipe Vulkan driver and checks that it still runs 15 seconds later with no "panicked"
#      and that a window with WM_CLASS ai.ironpet.desktop exists (an app with no display backend runs on with no window)
#   4. does the same under weston --backend=headless (the window is the app_id in the Wayland trace), when weston can start there. If it cannot, the script says why and goes on.
# The app has no pairing in the container, so it opens the Connect window and stays running.
set -euo pipefail

if [ "${1:-}" = "--inside" ]; then
  shift
  deb="${1:?}"
  fail=0
  note() { printf '\n== %s\n' "$*"; }
  bad() { echo "FAIL: $*" >&2; fail=1; }

  export DEBIAN_FRONTEND=noninteractive
  note "install the package"
  apt-get update -qq
  apt-get install -y ./"$deb" || { bad "apt-get install failed"; exit 1; }
  dpkg-deb --info "$deb"
  dpkg-deb --contents "$deb"

  note "files"
  for f in /usr/bin/ironpet /usr/share/applications/ai.ironpet.desktop.desktop /usr/share/doc/ironpet/copyright \
    /usr/share/icons/hicolor/{48x48,128x128,256x256,512x512}/apps/ai.ironpet.desktop.png; do
    if [ -f "$f" ]; then echo "ok $f"; else bad "$f is missing"; fi
  done

  note "ldd /usr/bin/ironpet"
  ldd /usr/bin/ironpet
  if grep -q "not found" <<< "$(ldd /usr/bin/ironpet)"; then bad "ldd reports a library that is not found"; fi

  # The tools come after the package install and the ldd check. They are installed without recommended packages.
  apt-get install -y -qq --no-install-recommends desktop-file-utils binutils xvfb xauth x11-utils weston psmisc >/dev/null

  note "desktop-file-validate"
  if desktop-file-validate /usr/share/applications/ai.ironpet.desktop.desktop; then echo ok; else bad "desktop-file-validate failed"; fi

  note "AVX-512"
  if [ "$(uname -m)" = x86_64 ]; then
    zmm="$(objdump -d /usr/bin/ironpet | grep -c zmm || true)"
    echo "zmm lines in the disassembly: $zmm"
    if [ "$zmm" != 0 ]; then bad "the binary uses zmm registers (AVX-512)"; fi
  else
    echo "skipped: $(uname -m) has no zmm registers"
  fi

  # Starts the app and checks that it is still running after 15 seconds, printed no "panicked" and opened its window. A process
  # that idles with no window passes the first two checks, so the third is the one that counts.
  # $1 is a label, $2 is "x11" or "wayland", the rest is the command that runs the app's command line (the display server wraps it
  # or is already up). The app's stderr goes to a file, because xvfb-run does not pass it on.
  start_app() {
    label="$1"; kind="$2"; shift 2
    log="/tmp/ironpet-$label.err"
    rm -rf /tmp/home && mkdir -p /tmp/home
    export HOME=/tmp/home XDG_CONFIG_HOME=/tmp/home/.config XDG_DATA_HOME=/tmp/home/.local/share
    if [ "$kind" = x11 ]; then
      # The window check runs in the same display, before the app is stopped.
      "$@" sh -c 'ironpet 2> "$0" & pid=$!; sleep 15
        if kill -0 "$pid" 2>/dev/null; then echo "still running after 15 s"; else echo "EXITED"; fi
        xwininfo -root -tree > /tmp/tree.txt
        killall ironpet 2>/dev/null; wait "$pid" 2>/dev/null; true' "$log" > /tmp/run.out
    else
      "$@" sh -c 'WAYLAND_DEBUG=1 ironpet 2> "$0" & pid=$!; sleep 15
        if kill -0 "$pid" 2>/dev/null; then echo "still running after 15 s"; else echo "EXITED"; fi
        killall ironpet 2>/dev/null; wait "$pid" 2>/dev/null; true' "$log" > /tmp/run.out
    fi
    ok=0
    cat /tmp/run.out
    if grep -q EXITED /tmp/run.out; then bad "$label: the app exited before 15 s"; ok=1; fi
    if grep -q panicked "$log"; then bad "$label: stderr has \"panicked\""; ok=1; fi
    if [ "$kind" = x11 ]; then
      if grep -q '"ai.ironpet.desktop"' /tmp/tree.txt; then echo "$label: a window with WM_CLASS ai.ironpet.desktop is open"; else
        bad "$label: no window with WM_CLASS ai.ironpet.desktop under the X server"; cat /tmp/tree.txt; ok=1
      fi
    else
      if grep -q 'set_app_id("ai.ironpet.desktop")' "$log"; then echo "$label: the app created a window with app_id ai.ironpet.desktop"; else
        bad "$label: the app never set the app_id ai.ironpet.desktop on a Wayland window"; ok=1
      fi
    fi
    echo "--- $label stderr (without the Wayland protocol trace)"; grep -v '^\[' "$log" | head -40; echo "---"
    return $ok
  }

  note "start under Xvfb (lavapipe)"
  start_app xvfb x11 xvfb-run -a -s "-screen 0 1280x800x24" || true
  xvfb_fail=$fail

  note "start under weston --backend=headless"
  export XDG_RUNTIME_DIR=/tmp/runtime
  rm -rf "$XDG_RUNTIME_DIR" && mkdir -m 0700 "$XDG_RUNTIME_DIR"
  weston --backend=headless --socket=wl-check --width=1280 --height=800 > /tmp/weston.log 2>&1 &
  weston_pid=$!
  for _ in $(seq 1 20); do [ -S "$XDG_RUNTIME_DIR/wl-check" ] && break; sleep 0.5; done
  if [ -S "$XDG_RUNTIME_DIR/wl-check" ]; then
    # weston's headless backend has no input device, so it offers no wl_seat, and GPUI stops at start with "does not provide wl_seat".
    # That is the compositor's limit and not the package's, so the check says so and goes on. Any other failure still fails.
    start_app weston wayland env WAYLAND_DISPLAY=wl-check XDG_SESSION_TYPE=wayland || true
    if grep -q "does not provide wl_seat" /tmp/ironpet-weston.err; then
      echo "SKIPPED the Wayland start: weston --backend=headless has no wl_seat (no input device), which GPUI needs, so no app can start there."
      echo "The Wayland session is covered by the run on a real desktop in a virtual machine."
      fail=$xvfb_fail
    fi
  else
    echo "SKIPPED the Wayland start: weston --backend=headless did not open its socket here. Its log:"
    cat /tmp/weston.log
    echo "The Wayland session is covered by the run on a real desktop in a virtual machine."
  fi
  kill "$weston_pid" 2>/dev/null || true

  if [ "$fail" = 0 ]; then echo; echo "check_deb: all checks passed"; else echo; echo "check_deb: FAILED" >&2; fi
  exit "$fail"
fi

deb="${1:?usage: check_deb.sh <deb>}"
test -f "$deb" || { echo "error: $deb is not a file" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
deb="$(cd "$(dirname "$deb")" && pwd)/$(basename "$deb")"
docker run --rm -v "$deb":/pkg/"$(basename "$deb")":ro -v "$here/check_deb.sh":/pkg/check_deb.sh:ro ubuntu:24.04 \
  bash /pkg/check_deb.sh --inside /pkg/"$(basename "$deb")"
