#!/usr/bin/env bash
# Checks the Linux package the way a user's machine meets it. Usage: check_deb.sh <deb>
#
# It starts a fresh ubuntu:24.04 container (docker is needed on the machine that runs this), so no package of the build machine can
# hide a library that the package's Depends line lacks. In the container it:
#   1. installs the .deb with apt-get install -y ./<deb>, and checks the files, `ldd` (no "not found"), the desktop entry and the icons
#   2. on x86_64, checks that the binary has no zmm register (an AVX-512 build crashes on a CPU without it)
#   3. starts the app under Xvfb with the lavapipe Vulkan driver and checks that it still runs 15 seconds later with no "panicked"
#      and that a window with WM_CLASS ai.ironpet.desktop exists (an app with no display backend runs on with no window)
#      the same start must also run the server: IronPetHost is a running process and the app wrote its pairing file
#   4. sends a chat message to /usr/lib/ironpet/IronPetHost (check_chat.sh, stub mode): the reply must not say that the adapter is missing
#      and starts it again with check_pets.sh: the gallery lists the six pets from /usr/lib/ironpet/pets, and a picked Bunny stays
#   5. does the same under weston --backend=headless (the window is the app_id in the Wayland trace), when weston can start there. If it cannot, the script says why and goes on.
# The app has no pairing in the container, so it starts the server it bundles, pairs with it and opens its window.
# This container has no Node 22 (apt's nodejs is 18), so the chat check proves that the server finds the adapter, and the turn then ends
# in an error of the stub agent. Loading the adapters with Node is check_acp.sh's job, which the workflow runs on the runner.
# The package check also covers /usr/lib/ironpet/IronPetHost and ironpet-front: both run (--help), `ldd` lists only libraries of a
# clean ubuntu:24.04 or of the Depends line, the package is at most 80 MB, Installed-Size at most 250 MB and IronPetHost at most 130 MB (all sizes are printed).
set -euo pipefail

if [ "${1:-}" = "--inside" ]; then
  shift
  deb="${1:?}"
  fail=0
  note() { printf '\n== %s\n' "$*"; }
  bad() { echo "FAIL: $*" >&2; fail=1; }

  export DEBIAN_FRONTEND=noninteractive
  note "install the package"
  # The ubuntu:24.04 container image drops /usr/share/doc/* (except copyright) on install. A normal Ubuntu install keeps it, and the Lucide
  # licence lives there, so the container has to as well.
  rm -f /etc/dpkg/dpkg.cfg.d/excludes
  apt-get update -qq
  apt-get install -y ./"$deb" || { bad "apt-get install failed"; exit 1; }
  dpkg-deb --info "$deb"
  dpkg-deb --contents "$deb"

  note "files"
  for f in /usr/bin/ironpet /usr/lib/ironpet/IronPetHost /usr/lib/ironpet/IronPetHost.version /usr/lib/ironpet/ironpet-front /usr/lib/ironpet/ironpet-speech /usr/lib/ironpet/install-update \
    /usr/lib/ironpet/acp/claude.mjs /usr/lib/ironpet/acp/codex.mjs /usr/lib/ironpet/acp/pi.mjs /usr/lib/ironpet/pets/{ghost,mochi,hamster,panda,bunny,cat}.png /usr/share/applications/ai.ironpet.desktop.desktop /usr/share/doc/ironpet/copyright /usr/share/doc/ironpet/LICENSE-lucide.txt \
    /usr/share/icons/hicolor/{48x48,128x128,256x256,512x512}/apps/ai.ironpet.desktop.png; do
    if [ -f "$f" ]; then echo "ok $f"; else bad "$f is missing"; fi
  done
  for f in /usr/lib/ironpet/acp/{claude,codex,pi}.mjs; do
    [ -s "$f" ] || bad "$f is empty"
  done
  # A missing sheet is already reported above, so only a sheet that exists can be empty here.
  for f in /usr/lib/ironpet/pets/{ghost,mochi,hamster,panda,bunny,cat}.png; do
    if [ -f "$f" ] && [ ! -s "$f" ]; then bad "$f is empty"; fi
  done

  # The update helper runs as root through pkexec, so it must be root's and nobody else's to write.
  note "update helper"
  helper_stat="$(stat -c '%U:%G %a' /usr/lib/ironpet/install-update)"
  if [ "$helper_stat" = "root:root 755" ]; then echo "ok install-update is $helper_stat"; else bad "install-update is '$helper_stat', not 'root:root 755'"; fi
  if [ "$(head -1 /usr/lib/ironpet/install-update)" = "#!/bin/sh" ]; then echo "ok install-update starts with #!/bin/sh"; else bad "install-update does not start with #!/bin/sh"; fi
  # Wrong arguments exit 2 without installing anything.
  set +e; /usr/lib/ironpet/install-update > /dev/null 2>&1; helper_code=$?; set -e
  if [ "$helper_code" = 2 ]; then echo "ok install-update with no arguments exits 2"; else bad "install-update with no arguments exited $helper_code, not 2"; fi

  # The app and the server report one release version: the one in the package, which IronPetHost.version holds.
  note "version"
  pkg_version="$(dpkg-query -W -f='${Version}' ironpet | sed 's/~/-/g')"
  file_version="$(cat /usr/lib/ironpet/IronPetHost.version)"
  app_version="$(/usr/bin/ironpet --version)"
  echo "package $pkg_version, IronPetHost.version $file_version, ironpet --version $app_version"
  if [ "$file_version" != "$pkg_version" ]; then bad "IronPetHost.version is '$file_version', the package is '$pkg_version'"; fi
  if [ "$app_version" != "$file_version" ]; then bad "ironpet --version is '$app_version', IronPetHost.version is '$file_version'"; fi

  note "ldd /usr/bin/ironpet"
  ldd /usr/bin/ironpet
  if grep -q "not found" <<< "$(ldd /usr/bin/ironpet)"; then bad "ldd reports a library that is not found"; fi

  # The limits are on the download and on the disk. The size of the server alone only guards against a sudden jump.
  note "sizes"
  deb_bytes="$(stat -c %s "$deb")"
  installed_kib="$(dpkg-query -W -f='${Installed-Size}' ironpet)"
  echo "package: $deb_bytes bytes"
  echo "Installed-Size: $installed_kib KiB"
  for f in /usr/bin/ironpet /usr/lib/ironpet/IronPetHost /usr/lib/ironpet/ironpet-front /usr/lib/ironpet/ironpet-speech; do echo "$f: $(stat -c %s "$f") bytes"; done
  echo "the six pet sheets: $(cat /usr/lib/ironpet/pets/{ghost,mochi,hamster,panda,bunny,cat}.png | wc -c) bytes"

  if [ "$deb_bytes" -gt 83886080 ]; then bad "the package is over 80 MB"; fi
  if [ "$installed_kib" -gt 256000 ]; then bad "Installed-Size is over 250 MB"; fi
  if [ "$(stat -c %s /usr/lib/ironpet/IronPetHost)" -gt 136314880 ]; then bad "IronPetHost is over 130 MB"; fi

  # A library of ldd is fine when its package is on a clean ubuntu:24.04 (libc6, libgcc-s1, libstdc++6, zlib1g) or in the Depends line.
  note "ldd of the server and the front"
  # Depends and what those packages need in turn (libcurl4t64 brings libnghttp2, libssl and more). apt installs all of them.
  declared="$(dpkg-query -W -f='${Depends}' ironpet | sed 's/([^)]*)//g; s/|/,/g' | tr ',' '\n' | awk 'NF {print $1}')"
  depends="$( { echo "$declared"; apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances $declared 2>/dev/null | grep -E '^[a-z0-9]' ; } | sort -u | tr '\n' ',' | sed 's/,/, /g')"
  for exe in /usr/lib/ironpet/IronPetHost /usr/lib/ironpet/ironpet-front /usr/lib/ironpet/ironpet-speech; do
    echo "-- $exe"
    ldd "$exe"
    if grep -q "not found" <<< "$(ldd "$exe")"; then bad "$exe: ldd reports a library that is not found"; fi
    while read -r path; do
      [ -n "$path" ] || continue
      pkg="$(dpkg -S "$(readlink -f "$path")" 2>/dev/null | head -1 | cut -d: -f1)"
      case "$pkg" in
        libc6|libgcc-s1|libstdc++6|zlib1g) ;;
        "") bad "$exe: no package owns $path" ;;
        *) if ! grep -qE "(^|, )$pkg(,|\$)" <<< "$depends"; then bad "$exe: $path is from $pkg, which is neither on a clean ubuntu:24.04 nor in Depends or what Depends needs"; fi ;;
      esac
    done < <(ldd "$exe" | awk '$2 == "=>" && $3 ~ /^\// {print $3}')
  done

  # --help is not a flag of either program, so each prints its usage and exits 2. What counts is that it starts: a loader error is
  # 127, a crash is 128 or more, and the usage line has to be there.
  note "the server and the front start"
  for exe in /usr/lib/ironpet/IronPetHost /usr/lib/ironpet/ironpet-front; do
    set +e; "$exe" --help > /tmp/help.out 2>&1; code=$?; set -e
    echo "$exe --help: exit $code"; head -3 /tmp/help.out
    if [ "$code" -ge 126 ] || ! grep -qi usage /tmp/help.out; then bad "$exe --help did not print its usage"; fi
  done

  # The speech helper answers one request with no network and no model. It exits when its stdin closes.
  note "the speech helper starts"
  helper_answer="$(echo '{"id":1,"op":"status"}' | IRONPET_ROOT=/tmp/speech-check /usr/lib/ironpet/ironpet-speech)" || bad "ironpet-speech did not answer"
  echo "$helper_answer"
  if ! grep -q '"supported":true' <<< "$helper_answer" || ! grep -q '"id":"whisper-small"' <<< "$helper_answer"; then bad "ironpet-speech did not list its models"; fi

  # The tools come after the package install and the ldd check. They are installed without recommended packages.
  apt-get install -y -qq --no-install-recommends desktop-file-utils binutils xvfb xauth x11-utils weston psmisc procps curl ca-certificates >/dev/null

  note "desktop-file-validate"
  if desktop-file-validate /usr/share/applications/ai.ironpet.desktop.desktop; then echo ok; else bad "desktop-file-validate failed"; fi

  note "AVX-512"
  if [ "$(uname -m)" = x86_64 ]; then
    # A zmm register is allowed only inside the two Rust functions that pick it at run time, after a CPU feature check:
    #   aes::backends::x86_vaes512 (the RustCrypto `aes` crate, reached through oo7's CBC decrypt): lib.rs tests the cpufeatures token
    #   features_vaes512 ("avx512f", "vaes") before it calls the backend.
    #   crc32fast ...::pclmulqdq::calculate_avx512: chosen only when is_x86_feature_detected!("avx512f") and "vpclmulqdq" hold.
    # Anything else with a zmm register (ggml built for the build machine, a dependency compiled with target-cpu) fails, and the
    # offending symbols are listed. An AVX-512 build would crash on a CPU without it.
    objdump -d /usr/bin/ironpet | awk '
      /^[0-9a-f]+ <.*>:$/ { sym = $2 }
      /zmm/ { if (sym ~ /x86_vaes512/ || sym ~ /pclmulqdq.*calculate_avx512/) gated++; else { other++; bad[sym]++ } }
      END {
        printf "zmm lines in runtime-gated functions: %d\n", gated
        printf "zmm lines elsewhere: %d\n", other
        n = 0; for (k in bad) { if (n++ < 20) printf "  %d %s\n", bad[k], substr(k, 1, 160) }
        exit (other > 0)
      }' | tee /tmp/zmm.out || bad "the binary uses zmm registers (AVX-512) outside the functions that check the CPU first"
    # The speech helper links whisper.cpp (ggml), which GGML_NATIVE=OFF keeps off AVX-512, and ONNX Runtime, which picks its AVX-512
    # kernels at run time from the CPU's own report. A zmm register in a ggml function is a build for the build machine and fails.
    # The count elsewhere is printed and not judged, because ONNX Runtime's gated kernels are not named after a rule this script knows.
    objdump -d /usr/lib/ironpet/ironpet-speech | awk '
      /^[0-9a-f]+ <.*>:$/ { sym = $2 }
      /zmm/ { if (tolower(sym) ~ /ggml/) { ggml++; bad[sym]++ } else other++ }
      END {
        printf "ironpet-speech zmm lines in ggml functions: %d\n", ggml
        printf "ironpet-speech zmm lines elsewhere (not judged): %d\n", other
        n = 0; for (k in bad) { if (n++ < 20) printf "  %d %s\n", bad[k], substr(k, 1, 160) }
        exit (ggml > 0)
      }' | tee /tmp/zmm-speech.out || bad "ironpet-speech uses zmm registers (AVX-512) in whisper.cpp, which a CPU without AVX-512 cannot run"
  else
    echo "skipped: $(uname -m) has no zmm registers"
  fi

  # Chat needs an agent's adapter. The chat check starts the installed server in a data folder of its own and asks the stub agent.
  note "chat with the installed server"
  bash /pkg/check_chat.sh /usr/lib/ironpet/IronPetHost || bad "check_chat.sh failed: chat with the installed server does not find its adapter"

  # The gallery of the installed server holds the six pets, from /usr/lib/ironpet/pets, and a pet the user picked survives a restart.
  note "pets of the installed server"
  bash /pkg/check_pets.sh /usr/lib/ironpet/IronPetHost --folder /usr/lib/ironpet/pets --restart || bad "check_pets.sh failed: the installed server's gallery is not the six pets of the package"

  # Starts the app and checks that it is still running after 15 seconds, printed no "panicked" and opened its window. A process
  # that idles with no window passes the first two checks, so the third is the one that counts.
  # $1 is a label, $2 is "x11" or "wayland", the rest is the command that runs the app's command line (the display server wraps it
  # or is already up). The app's stderr goes to a file, because xvfb-run does not pass it on.
  start_app() {
    label="$1"; kind="$2"; shift 2
    log="/tmp/ironpet-$label.err"
    rm -rf /tmp/home && mkdir -p /tmp/home
    export HOME=/tmp/home XDG_CONFIG_HOME=/tmp/home/.config XDG_DATA_HOME=/tmp/home/.local/share
    # A clean start asks "Where IronPet runs" and starts no server until the person chooses. The check makes that choice the way the
    # screen saves it (server_choice local), so the app starts its server and pairs as before. Both checks below still count.
    if [ "$kind" = x11 ]; then
      mkdir -p "$XDG_CONFIG_HOME/IronPet"
      printf '{"server_choice":"local"}\n' > "$XDG_CONFIG_HOME/IronPet/desktop-settings.json"
    fi
    if [ "$kind" = x11 ]; then
      # The window check runs in the same display, before the app is stopped.
      "$@" sh -c 'ironpet 2> "$0" & pid=$!; sleep 15
        if kill -0 "$pid" 2>/dev/null; then echo "still running after 15 s"; else echo "EXITED"; fi
        xwininfo -root -tree > /tmp/tree.txt
        if pgrep -x IronPetHost > /dev/null; then echo "server running"; else echo "SERVER NOT RUNNING"; fi
        if [ -s "$XDG_CONFIG_HOME/IronPet/desktop-pairing.json" ]; then echo "pairing written"; else echo "NO PAIRING"; fi
        killall IronPetHost ironpet-front 2>/dev/null; sleep 1
        killall ironpet 2>/dev/null; wait "$pid" 2>/dev/null; true' "$log" > /tmp/run.out
    else
      "$@" sh -c 'WAYLAND_DEBUG=1 ironpet 2> "$0" & pid=$!; sleep 15
        if kill -0 "$pid" 2>/dev/null; then echo "still running after 15 s"; else echo "EXITED"; fi
        killall ironpet 2>/dev/null; wait "$pid" 2>/dev/null; true' "$log" > /tmp/run.out
    fi
    ok=0
    cat /tmp/run.out
    # weston's headless backend has no input device, so it offers no wl_seat, and GPUI stops at start with "does not provide wl_seat".
    # That is the compositor's limit and not the package's, so the check says so and goes on. Any other failure still fails.
    if [ "$kind" = wayland ] && grep -q "does not provide wl_seat" "$log"; then
      echo "SKIPPED the Wayland start: weston --backend=headless has no wl_seat (no input device), which GPUI needs, so no app can start there."
      echo "The Wayland session is covered by the run on a real desktop in a virtual machine."
      return 0
    fi
    if grep -q EXITED /tmp/run.out; then bad "$label: the app exited before 15 s"; ok=1; fi
    if grep -q panicked "$log"; then bad "$label: stderr has \"panicked\""; ok=1; fi
    if [ "$kind" = x11 ]; then
      if grep -q "SERVER NOT RUNNING" /tmp/run.out; then bad "$label: the app did not start IronPetHost"; ok=1; fi
      if grep -q "NO PAIRING" /tmp/run.out; then bad "$label: the app did not pair with its server (no desktop-pairing.json)"; ok=1; fi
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

  note "start under weston --backend=headless"
  export XDG_RUNTIME_DIR=/tmp/runtime
  rm -rf "$XDG_RUNTIME_DIR" && mkdir -m 0700 "$XDG_RUNTIME_DIR"
  weston --backend=headless --socket=wl-check --width=1280 --height=800 > /tmp/weston.log 2>&1 &
  weston_pid=$!
  for _ in $(seq 1 20); do [ -S "$XDG_RUNTIME_DIR/wl-check" ] && break; sleep 0.5; done
  if [ -S "$XDG_RUNTIME_DIR/wl-check" ]; then
    start_app weston wayland env WAYLAND_DISPLAY=wl-check XDG_SESSION_TYPE=wayland || true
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
docker run --rm -v "$deb":/pkg/"$(basename "$deb")":ro -v "$here/check_deb.sh":/pkg/check_deb.sh:ro -v "$here/../check_chat.sh":/pkg/check_chat.sh:ro -v "$here/../check_pets.sh":/pkg/check_pets.sh:ro ubuntu:24.04 \
  bash /pkg/check_deb.sh --inside /pkg/"$(basename "$deb")"
