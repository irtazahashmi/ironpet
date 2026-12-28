#!/bin/bash
# Measures how the ironpet server behaves as its own process on a Mac, under each way of starting it. See README.md.
#
#   tools/server-split-probe/measure.sh [options]
#
#   --identity NAME     sign every piece with this identity (or set IDENTITY). Without it everything is signed ad hoc.
#   --bundle-id ID      bundle id of the probe app (default dev.ironpet.proto1272.probe)
#   --with-tcc          also run S3 on the Full Disk Access folder (no dialog)
#   --tcc-prompts       with --with-tcc: also Desktop, Documents, Downloads. This raises dialogs that stay on screen. Nobody answers them.
#   --only S1,S4        run only these scenarios (S1 to S6). The cleanup (S7) always runs.
#   --build-only DIR    build and sign the bundles into DIR, then stop (for signing in another account)
#   --bundles DIR       use the signed bundles in DIR instead of building (they were made by --build-only)
#   --register-only     register the launch methods and leave them for a restart, then check with --after-login
#   --after-login       after a restart or a new login: report what came back, then clean up
#   --probe-1289        a different measurement (issue 1289, no S1 to S7): which name macOS shows when the server, started by the app as a
#                       detached child, asks for Microphone, Screen Recording and Accessibility. Builds and signs the test bundle
#                       "IronPet Probe 1289" (ids dev.ironpet.test1289.probe and .server), starts it, collects the tccd log, writes
#                       results/RESULTS-1289.md. Keeps the bundle (a person may click Allow on it). It answers no dialog.
#                       With --build-only DIR it only builds; with --bundles DIR it runs those.
#   --clean-1289        with --probe-1289: quit the test app and remove its work folder (and the bundle in it), nothing else
#   --dry-run           print every build and codesign command, run nothing
#   --work DIR, --out DIR   scratch folder and results folder
#   IRONPET_ROOT, IRONPET_DESKTOP_CONFIG   default to folders in the scratch folder; the run refuses a value inside ~/.ironpet
# No set -e on purpose: most probes are expected to fail (EPERM, a refused connection) and the run records that and goes on.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
ENTITLEMENTS="$REPO/Resources/IronPet.entitlements"
UIDN=$(id -u)

IDENTITY="${IDENTITY:-}"
BUNDLE_ID="dev.ironpet.proto1272.probe"
P1289=0; CLEAN1289=0; WORK_SET=0
WITH_TCC=0; TCC_PROMPTS=0; ONLY=""; DRY=0; BUILD_ONLY=""; BUNDLES_IN=""; REGISTER_ONLY=0; AFTER_LOGIN=0
WORK="/private/tmp/ironpet-proto1272-$UIDN"
OUT="$HERE/results"

while [ $# -gt 0 ]; do
  case "$1" in
    --identity|--bundle-id|--only|--build-only|--bundles|--work|--out)
      [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 64; } ;;
  esac
  case "$1" in
    --identity) IDENTITY="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --with-tcc) WITH_TCC=1; shift ;;
    --tcc-prompts) TCC_PROMPTS=1; shift ;;
    --only) ONLY="$2"; shift 2 ;;
    --build-only) BUILD_ONLY="$2"; shift 2 ;;
    --bundles) BUNDLES_IN="$2"; shift 2 ;;
    --register-only) REGISTER_ONLY=1; shift ;;
    --after-login) AFTER_LOGIN=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --probe-1289) P1289=1; shift ;;
    --clean-1289) CLEAN1289=1; shift ;;
    --work) WORK="$2"; WORK_SET=1; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 64 ;;
  esac
done

# The 1289 measurement has its own ids and folder, and never the real ones.
if [ "$P1289" = 1 ]; then
  BUNDLE_ID="dev.ironpet.test1289.probe"
  [ "$WORK_SET" = 1 ] || WORK="/private/tmp/ironpet-test1289-$UIDN"
  # Only what this Mac already has: ironpet-dev when it is a valid identity (as scripts/bundle_vars.sh picks it), else ad hoc.
  if [ -z "$IDENTITY" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q '"ironpet-dev"'; then IDENTITY="ironpet-dev"; fi
fi

# The cleanup deletes the scratch folder, so it must be a folder this kit names.
case "$WORK" in
  /*proto1272*|/*test1289*) ;;
  *) echo "--work must be an absolute path that contains proto1272 or test1289 (the cleanup deletes it): got '$WORK'" >&2; exit 64 ;;
esac

# On a Mac that runs other things, keep to the test ids. A Mac or VM set aside for the rerun may use the real id.
if [ "${PROBE_ALLOW_ANY_BUNDLE_ID:-0}" != 1 ] && [ "$P1289" = 0 ]; then
  case "$BUNDLE_ID" in dev.ironpet.proto1272.probe*) ;; *) echo "bundle id must start with dev.ironpet.proto1272.probe (set PROBE_ALLOW_ANY_BUNDLE_ID=1 on a Mac set aside for this)" >&2; exit 64 ;; esac
fi

# Every run points IRONPET_ROOT and IRONPET_DESKTOP_CONFIG at a throwaway folder, and refuses to start otherwise.
IRONPET_ROOT="${IRONPET_ROOT:-$WORK/ironpet-root}"
IRONPET_DESKTOP_CONFIG="${IRONPET_DESKTOP_CONFIG:-$WORK/ironpet-desktop-config}"
for v in "$IRONPET_ROOT" "$IRONPET_DESKTOP_CONFIG"; do
  case "$v" in
    ""|"$HOME/.ironpet"|"$HOME/.ironpet/"*|"~/.ironpet"*) echo "refusing to start: IRONPET_ROOT and IRONPET_DESKTOP_CONFIG must name a throwaway folder outside ~/.ironpet (got '$v')" >&2; exit 64 ;;
  esac
done
export IRONPET_ROOT IRONPET_DESKTOP_CONFIG
APP_NAME="IronPet Probe 1272"
[ "$P1289" = 1 ] && APP_NAME="IronPet Probe 1289"
BUILD="$WORK/build"
# The same folder every run. A fresh path for every run made SMAppService answer "Operation not permitted" for every register, while a path it
# had seen before worked. The price: after a rebuild with different code, the first registration is enabled but never starts
# (EX_CONFIG, an old signature is remembered for the path), and start_method fixes that with one unregister and register.
BUNDLES="$WORK/bundles"
APP="$BUNDLES/$APP_NAME.app"
SERVER_ID="$BUNDLE_ID.server"
HELPER_ID="$BUNDLE_ID.helper"
UPD_ID="$BUNDLE_ID.upd"
TOOL="$BUILD/probe-v2"
SIGN_ID="${IDENTITY:--}"
if [ -z "$IDENTITY" ]; then SIGN_NAME="ad hoc"; else SIGN_NAME="$IDENTITY"; fi
ENV_NOTE="$(sw_vers -productName) $(sw_vers -productVersion) ($(uname -m))"

# ---------------------------------------------------------------- small helpers

run() { # print the command, run it unless this is a dry run
  if [ "$DRY" = 1 ]; then printf '+'; printf ' %q' "$@"; printf '\n'; return 0; fi
  "$@"
}
say() { case "$1" in S[0-9]\ *) CURRENT_SCENARIO="${1%% *}" ;; esac; printf '%s\n' "$*" >&2; }
now_ms() { "$TOOL" tool now; }
tmo() { perl -e 'alarm shift; exec @ARGV' "$@"; } # tmo SECONDS cmd...
jget() { printf '%s' "$1" | plutil -extract "$2" raw -o - - 2>/dev/null; } # jget JSON key.path
want() { [ -z "$ONLY" ] && return 0; case ",$ONLY," in *",$1,"*) return 0 ;; esac; return 1; }

port_of() { case "$1" in l0) echo 47960 ;; l1a) echo 47961 ;; l1b) echo 47962 ;; l2) echo 47963 ;; l3) echo 47964 ;; upd) echo 47965 ;; esac; }
label_of() { case "$1" in l3) echo "$HELPER_ID" ;; upd) echo "$UPD_ID.upd" ;; *) echo "$BUNDLE_ID.$1" ;; esac; }
server_exe() { # the file each launch method runs
  case "$1" in
    l0|l2) echo "$APP/Contents/MacOS/probe" ;;
    l1a) echo "$APP/Contents/MacOS/probe-server" ;;
    l1b|upd) echo "$APP/Contents/MacOS/probe-server-app" ;;
    l3) echo "$APP/Contents/Library/LoginItems/ProbeHelper.app/Contents/MacOS/helper" ;;
  esac
}
METHODS="${PROBE_METHODS:-l0 l1a l1b l2 l3}"
method_text() { # the launch method, plus how it was registered the last time (SMAppService or the launchctl fallback)
  local t; t=$(method_name "$1"); local lm; lm=$(cat "$WORK/lastmode-$1" 2>/dev/null)
  case "$lm" in ""|app*) echo "$t" ;; SMAppService*) echo "$t [SMAppService]" ;; *) echo "$t [launchctl fallback]" ;; esac
}
method_name() {
  case "$1" in
    l0) echo "L0 detached child of the app" ;;
    l1a) echo "L1 agent, own binary, own identifier" ;;
    l1b) echo "L1 agent, own binary, app's identifier" ;;
    l2) echo "L2 agent, app's main executable --server" ;;
    l3) echo "L3 login item helper app" ;;
    upd) echo "update test agent (L1, app's identifier)" ;;
    *) echo "$1" ;;
  esac
}

# The signature of what a launch method runs, as one line for the results table.
sig_line() { # file
  local f="$1" t
  [ -e "$f" ] || { echo "$SIGN_NAME (not built)"; return; }
  t=$(codesign -dvvv "$f" 2>&1)
  local id hash team auth
  id=$(printf '%s\n' "$t" | sed -n 's/^Identifier=//p' | head -1)
  hash=$(printf '%s\n' "$t" | sed -n 's/^CDHash=//p' | head -1)
  team=$(printf '%s\n' "$t" | sed -n 's/^TeamIdentifier=//p' | head -1)
  if printf '%s\n' "$t" | grep -q '^Signature=adhoc'; then
    echo "ad hoc, id $id, cdhash ${hash:0:12}"
  else
    auth=$(printf '%s\n' "$t" | sed -n 's/^Authority=//p' | head -1)
    echo "$auth, team $team, id $id, cdhash ${hash:0:12}"
  fi
}
sig_of_method() { sig_line "$(server_exe "$1")"; }

# ---------------------------------------------------------------- results

ROWS="$OUT/rows.tsv"
NOTES="$OUT/notes.tsv"
EVID="$OUT/evidence"
clean_cell() { printf '%s' "$1" | tr '\t\n' '  ' | sed 's/|/\//g'; }
row() { # scenario method case result evidence signature
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(clean_cell "$4")" "$5" "$(clean_cell "$6")" >> "$ROWS"
  say "  [$1] $2 | $3 | $4"
}
kresult() { # status name -> words
  case "$1" in
    errSecSuccess) echo "reads without interaction (errSecSuccess)" ;;
    errSecAuthFailed|errSecInteractionNotAllowed) echo "would prompt ($1)" ;;
    *) echo "$1" ;;
  esac
}
note() { printf '%s\t%s\n' "$1" "$(clean_cell "$2")" >> "$NOTES"; say "  note $1: $2"; }
evidence() { # name content -> prints the relative path
  mkdir -p "$EVID"; printf '%s\n' "$2" > "$EVID/$1"; echo "evidence/$1"
}
ADHOC_NOTE=""
[ -z "$IDENTITY" ] && ADHOC_NOTE=" (ad hoc: not valid for a release)"

# ---------------------------------------------------------------- build and sign

codesign_cmd() { # file identifier [entitlements yes]
  local f="$1" ident="$2"
  local ts="--timestamp"; [ -z "$IDENTITY" ] && ts="--timestamp=none"
  run codesign --force --sign "$SIGN_ID" --options runtime $ts --entitlements "$ENTITLEMENTS" ${ident:+--identifier "$ident"} "$f"
}

write_agent_plist() { # dest label program args...
  local dest="$1" label="$2" prog="$3" owner="$ASSOC"; shift 3
  { cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>BundleProgram</key><string>$prog</string>
  <key>ProgramArguments</key><array><string>$(basename "$prog")</string>
EOF
    for a in "$@"; do echo "    <string>$a</string>"; done
    cat <<EOF
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>AssociatedBundleIdentifiers</key><array><string>$owner</string></array>
  <key>EnvironmentVariables</key><dict><key>IRONPET_ROOT</key><string>$IRONPET_ROOT</string><key>IRONPET_DESKTOP_CONFIG</key><string>$IRONPET_DESKTOP_CONFIG</string></dict>
</dict></plist>
EOF
  } > "$dest"
}

make_bundle() { # dest.app binary full(0|1) bundle-id
  local app="$1" bin="$2" full="$3" c="$1/Contents" id="$4"
  run mkdir -p "$c/MacOS"
  run cp "$bin" "$c/MacOS/probe"
  if [ "$DRY" = 0 ]; then
    cat > "$c/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>probe</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
  fi
  if [ "$full" = 1 ]; then
    run cp "$bin" "$c/MacOS/probe-server"
    run cp "$bin" "$c/MacOS/probe-server-app"
    local h="$c/Library/LoginItems/ProbeHelper.app/Contents"
    run mkdir -p "$h/MacOS" "$c/Library/LaunchAgents"
    run cp "$bin" "$h/MacOS/helper"
    if [ "$DRY" = 0 ]; then
      cat > "$h/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>helper</string>
  <key>CFBundleIdentifier</key><string>$id.helper</string>
  <key>CFBundleName</key><string>Probe Helper 1272</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSBackgroundOnly</key><true/>
  <key>Proto1272Port</key><integer>47964</integer>
  <key>Proto1272Method</key><string>l3</string>
</dict></plist>
EOF
      local w="$WORK"; ASSOC="$id"
      write_agent_plist "$c/Library/LaunchAgents/l1a.plist" "$id.l1a" "Contents/MacOS/probe-server" --server --port 47961 --method l1a --work "$w"
      write_agent_plist "$c/Library/LaunchAgents/l1b.plist" "$id.l1b" "Contents/MacOS/probe-server-app" --server --port 47962 --method l1b --work "$w"
      write_agent_plist "$c/Library/LaunchAgents/l2.plist" "$id.l2" "Contents/MacOS/probe" --server --port 47963 --method l2 --work "$w"
      write_agent_plist "$c/Library/LaunchAgents/upd.plist" "$id.upd" "Contents/MacOS/probe-server-app" --server --port 47965 --method upd --work "$w"
    else
      echo "+ write Info.plists and Contents/Library/LaunchAgents/{l1a,l1b,l2,upd}.plist (BundleProgram, KeepAlive SuccessfulExit false, AssociatedBundleIdentifiers $BUNDLE_ID)"
    fi
    # Inner pieces first, the app last.
    codesign_cmd "$c/MacOS/probe-server" "$id.server"
    codesign_cmd "$c/MacOS/probe-server-app" "$id"
    codesign_cmd "$app/Contents/Library/LoginItems/ProbeHelper.app" "$id.helper"
  fi
  codesign_cmd "$app" "$id"
}

build_all() {
  say "building and signing with: $SIGN_NAME"
  run mkdir -p "$BUILD" "$BUNDLES"
  local t
  for t in "v2:" "v1:-DTAG_V1" "v2b:-DTAG_V2B"; do
    # shellcheck disable=SC2086
    run swiftc -O -suppress-warnings ${t#*:} -o "$BUILD/probe-${t%%:*}" "$HERE/probe.swift" || { say "swiftc failed"; return 1; }
  done
  [ "$DRY" = 0 ] && for t in v1 v2 v2b; do codesign --force --sign - "$BUILD/probe-$t" >/dev/null 2>&1; done
  run rm -rf "$BUNDLES/$APP_NAME.app" "$BUNDLES/upd"
  make_bundle "$BUNDLES/$APP_NAME.app" "$BUILD/probe-v2" 1 "$BUNDLE_ID"
  make_bundle "$BUNDLES/upd/v1/$APP_NAME.app" "$BUILD/probe-v1" 0 "$UPD_ID"
  make_bundle "$BUNDLES/upd/v2/$APP_NAME.app" "$BUILD/probe-v2" 1 "$UPD_ID"
  make_bundle "$BUNDLES/upd/v2b/$APP_NAME.app" "$BUILD/probe-v2b" 1 "$UPD_ID"
  if [ "$DRY" = 0 ]; then
    for b in "$BUNDLES/$APP_NAME.app" "$BUNDLES/upd/v1/$APP_NAME.app" "$BUNDLES/upd/v2/$APP_NAME.app" "$BUNDLES/upd/v2b/$APP_NAME.app"; do
      codesign --verify --deep --strict "$b" 2>&1 || { say "signature check failed for $b"; return 1; }
    done
  fi
}

# ---------------------------------------------------------------- driving the probe

app() { # run an app command through LaunchServices and print its JSON result
  local out="$WORK/out-$$-$RANDOM.json"; rm -f "$out"
  tmo 40 open -n -W --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app "$@" --out "$out" --work "$WORK" >/dev/null 2>&1
  cat "$out" 2>/dev/null || echo '{"error":"app produced no result"}'
  rm -f "$out"
}
req() { "$TOOL" tool req "$1" "$2" "${@:3}"; } # port timeout line...
pid_of_reply() { case "$1" in pong\ *) echo "${1#pong }" ;; esac; }
wait_up() { # port seconds [not-this-pid] -> prints the pid, or nothing
  local port="$1" end=$(( $(date +%s) + $2 )) r p
  while [ "$(date +%s)" -le "$end" ]; do
    r=$(req "$port" 0.3 ping); p=$(pid_of_reply "$r")
    if [ -n "$p" ] && [ "$p" != "${3:-}" ]; then echo "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}
wait_down() { # port seconds
  local port="$1" end=$(( $(date +%s) + $2 )) r
  while [ "$(date +%s)" -le "$end" ]; do
    r=$(req "$port" 0.3 ping); case "$r" in pong*) ;; *) return 0 ;; esac
    sleep 0.1
  done
  return 1
}
lc_print() { launchctl print "gui/$UIDN/$1" 2>&1; }
# Lines naming the probe, without launchd's "disabled services" records (see cleanup).
lc_count() { launchctl print "gui/$UIDN" 2>/dev/null | grep -F "$BUNDLE_ID" | grep -c -v -E '=> (enabled|disabled)'; }
probe_procs() { # processes of the probe, not the shell that runs this script
  ps -axo pid=,command= | grep -F -e "$WORK/" -e "$HOME/Applications/$APP_NAME.app" | grep -v -e 'measure.sh' -e 'ps -axo' -e 'test_measure_args' -e 'grep -F' | awk -v me="$$" '$1 != me'
}

REG_FILE() { echo "$WORK/reg-$1"; }
register_method() { # method -> sets the registration mode in a file, returns 0 when the method can start
  local m="$1" out ok status err kind name
  if [ "$m" = l3 ]; then kind=login; name="$HELPER_ID"; else kind=agent; name="$m.plist"; fi
  out=$(app register "$kind" "$name"); ok=$(jget "$out" ok); status=$(jget "$out" status)
  evidence "register-$m.json" "$out" >/dev/null
  if [ "$ok" = true ] && [ "$status" = enabled ]; then echo "SMAppService" > "$(REG_FILE "$m")"; echo SMAppService > "$WORK/lastmode-$m"; return 0; fi
  err=$(jget "$out" error.message); [ -z "$err" ] && err="status $status"
  note S6 "SMAppService refused $m from $(dirname "$APP"): $err (domain $(jget "$out" error.domain), code $(jget "$out" error.code))"
  [ "$ok" = true ] && app unregister "$kind" "$name" >/dev/null
  if [ "$ok" != true ] && [ ! -e "$WORK/retried-$m" ]; then
    touch "$WORK/retried-$m"; sleep 3
    out=$(app register "$kind" "$name"); ok=$(jget "$out" ok); status=$(jget "$out" status)
    evidence "register-$m-retry-same-path.json" "$out" >/dev/null
    if [ "$ok" = true ] && [ "$status" = enabled ]; then echo "SMAppService (second try)" > "$(REG_FILE "$m")"; echo SMAppService > "$WORK/lastmode-$m"; return 0; fi
  fi
  if [ "$APP" != "$HOME/Applications/$APP_NAME.app" ] && [ ! -e "$HOME/Applications/$APP_NAME.app" ] && [ "$ok" != true ]; then
    mkdir -p "$HOME/Applications" && ditto "$APP" "$HOME/Applications/$APP_NAME.app" && echo "$HOME/Applications/$APP_NAME.app" >> "$WORK/applications"
    APP="$HOME/Applications/$APP_NAME.app"; BUNDLES_APP_MOVED=1
    out=$(app register "$kind" "$name"); ok=$(jget "$out" ok); status=$(jget "$out" status)
    evidence "register-$m-retry-applications.json" "$out" >/dev/null
    if [ "$ok" = true ] && [ "$status" = enabled ]; then echo "SMAppService (from ~/Applications)" > "$(REG_FILE "$m")"; echo SMAppService > "$WORK/lastmode-$m"; return 0; fi
    note S6 "retry from ~/Applications for $m also failed: $(jget "$out" error.message)"
    [ "$ok" = true ] && app unregister "$kind" "$name" >/dev/null
  fi
  # Fallback: launchctl bootstrap of a plist in the scratch folder, with absolute paths. Nothing is approved in System Settings.
  local plist="$WORK/fallback-$m.plist" exe port; exe=$(server_exe "$m"); port=$(port_of "$m")
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$(label_of "$m")</string>
  <key>Program</key><string>$exe</string>
  <key>ProgramArguments</key><array><string>$(basename "$exe")</string><string>--server</string><string>--port</string><string>$port</string><string>--method</string><string>$m</string><string>--work</string><string>$WORK</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>EnvironmentVariables</key><dict><key>IRONPET_ROOT</key><string>$IRONPET_ROOT</string><key>IRONPET_DESKTOP_CONFIG</key><string>$IRONPET_DESKTOP_CONFIG</string></dict>
</dict></plist>
EOF
  if launchctl bootstrap "gui/$UIDN" "$plist" 2>"$WORK/bootstrap-$m.err"; then
    echo "launchctl bootstrap (fallback)" > "$(REG_FILE "$m")"; echo fallback > "$WORK/lastmode-$m"; return 0
  fi
  echo "failed" > "$(REG_FILE "$m")"; note S6 "launchctl bootstrap failed for $m: $(cat "$WORK/bootstrap-$m.err")"; return 1
}
reg_mode() { cat "$(REG_FILE "$1")" 2>/dev/null || echo "none"; }

start_method() { # method -> 0 when the server answers
  local m="$1" port; port=$(port_of "$m")
  case "$m" in
    l0) app spawn "$port" >/dev/null; echo "app (no launchd)" > "$(REG_FILE l0)" ;;
    *) register_method "$m" || return 1 ;;
  esac
  if wait_up "$port" 25 >/dev/null; then return 0; fi
  case "$(reg_mode "$m")" in SMAppService*)
    evidence "start-failed-$m-first-$(date +%s).txt" "$(lc_print "$(label_of "$m")")" >/dev/null
    if [ "$m" = l3 ]; then app unregister login "$HELPER_ID" >/dev/null; sleep 2; app register login "$HELPER_ID" >/dev/null
    else app unregister agent "$m.plist" >/dev/null; sleep 2; app register agent "$m.plist" >/dev/null; fi
    note "${CURRENT_SCENARIO:-S?}" "$m was enabled but did not start; one unregister and register fixed it or not (see start-failed evidence)"
    if wait_up "$port" 25 >/dev/null; then return 0; fi ;;
  esac
  evidence "start-failed-$m-$(date +%s).txt" "mode $(reg_mode "$m"); launchctl print:
$(lc_print "$(label_of "$m")")
server log:
$(cat "$WORK/server-$m.jsonl" 2>&1 | tail -5)" >/dev/null
  return 1
}
stop_method() { # the user's full stop: unregister or bootout, client closed
  local m="$1" port mode; port=$(port_of "$m"); mode=$(reg_mode "$m")
  touch "$WORK/client-$m.stop"
  case "$mode" in
    SMAppService*) if [ "$m" = l3 ]; then app unregister login "$HELPER_ID" >/dev/null; else app unregister agent "$m.plist" >/dev/null; fi ;;
    launchctl*) launchctl bootout "gui/$UIDN/$(label_of "$m")" >/dev/null 2>&1 ;;
    app*) req "$port" 2 quit >/dev/null ;;
  esac
  wait_down "$port" 10 >/dev/null
  echo "none" > "$(REG_FILE "$m")"
}

prepare_keychain() {
  rm -f "$WORK/probe.keychain-db" "$WORK/kc.pw"
  evidence "keychain-create.json" "$(app kcreate)" >/dev/null
  app ksave proto1272.k-default proto-not-a-secret-1 >/dev/null
  app ksave proto1272.k4-app proto-not-a-secret-4 >/dev/null
  local m
  for m in $METHODS; do app ksave "proto1272.k3-$m" "proto-not-a-secret-3" "$(server_exe "$m")" >/dev/null; done
}

# ---------------------------------------------------------------- scenarios

s1_keychain() {
  say "S1 Keychain"
  note S1 "Every read sets kSecUseAuthenticationUIFail and turns user interaction off for the process (SecKeychainSetUserInteractionAllowed(false)). With only the first, a read of another binary's item in the throwaway keychain showed a SecurityAgent dialog in a test run and blocked the server, so the second is needed. With interaction off, an access list refusal comes back as errSecAuthFailed, which here means the read would have prompted."
  prepare_keychain
  local self; self=$(app kread proto1272.k-default)
  row S1 app K1-control "the app reads the item it saved: $(kresult "$(jget "$self" name)")" "$(evidence S1-app-self.json "$self")" "$(sig_line "$APP/Contents/MacOS/probe")"
  local m port r name kcase info cid
  for m in $METHODS; do
    port=$(port_of "$m")
    if ! start_method "$m"; then row S1 "$(method_text $m)" all "server did not start ($(reg_mode $m))" "" "$(sig_of_method $m)"; continue; fi
    info=$(req "$port" 5 info)
    cid=$(evidence "S1-$m-info.json" "$info")
    note S1 "$m started via $(reg_mode $m); server pid $(jget "$info" pid), responsible pid $(jget "$info" responsiblePid) ($(jget "$info" responsibleExe))"
    case "$m" in l0|l2) kcase="K1 same binary" ;; *) kcase="K2 other binary, default access" ;; esac
    r=$(req "$port" 8 kread proto1272.k-default); name=$(kresult "$(jget "$r" name)")
    case "$m" in l0|l2) cid="" ;; *) cid="$ADHOC_NOTE" ;; esac
    row S1 "$(method_text $m)" "$kcase" "$name$cid" "$(evidence "S1-$m-k1k2.json" "$r")" "$(sig_of_method $m)"
    r=$(req "$port" 8 kread "proto1272.k3-$m"); name=$(kresult "$(jget "$r" name)")
    case "$m" in l0|l2) cid="" ;; *) cid="$ADHOC_NOTE" ;; esac
    row S1 "$(method_text $m)" "K3 other binary on the access list" "$name$cid" "$(evidence "S1-$m-k3.json" "$r")" "$(sig_of_method $m)"
    # K4: the app reads, passes the value over the socket, the server saves its own item, restarts itself, reads it back.
    local h oldpid newpid r4
    h=$(app handover "$port"); oldpid=$(pid_of_reply "$(req "$port" 2 ping)")
    req "$port" 3 crash >/dev/null
    wait_down "$port" 5 >/dev/null
    [ "$m" = l0 ] && app spawn "$port" >/dev/null
    newpid=$(wait_up "$port" 20 "$oldpid")
    if [ -n "$newpid" ]; then
      r4=$(req "$port" 8 kread proto1272.k4-server-$m)
      local sv; sv=$(jget "$h" serverSaveReply)
      row S1 "$(method_text $m)" "K4 handover, server saves its own item, restarts, reads it" "$(kresult "$(jget "$r4" name)") (app read $(jget "$h" appRead.name), server save $(jget "$sv" name), pid $oldpid to $newpid)" "$(evidence "S1-$m-k4.json" "$h $r4")" "$(sig_of_method $m)"
    else
      row S1 "$(method_text $m)" "K4 handover" "server did not come back after exit 1 within 20 s (pid $oldpid)" "$(evidence "S1-$m-k4.json" "$h")" "$(sig_of_method $m)"
    fi
    stop_method "$m"
  done
}

s2_update() {
  say "S2 update of the bundle"
  local P="$WORK/upd-run/$APP_NAME.app" sv="$APP" r
  rm -rf "$WORK/upd-run" "$WORK/data"; mkdir -p "$WORK/upd-run"
  prepare_keychain
  ditto "$BUNDLES/upd/v1/$APP_NAME.app" "$P"; APP="$P"
  r=$(app upd-v1)
  row S2 "v1 bundle (one process)" "saves item and data file" "item: $(jget "$r" save.name); data file written" "$(evidence S2-v1-save.json "$r")" "$(sig_line "$P/Contents/MacOS/probe")"
  # The update: the new bundle replaces the old one at the same path with the same bundle id.
  rm -rf "$P"; ditto "$BUNDLES/upd/v2/$APP_NAME.app" "$P"
  r=$(app upd-read)
  row S2 "v2 app after replacing v1" "reads v1's item (other binary)" "$(kresult "$(jget "$r" item.name)")$ADHOC_NOTE" "$(evidence S2-v2-app-read.json "$r")" "$(sig_line "$P/Contents/MacOS/probe")"
  row S2 "v2 app after replacing v1" "reads v1's data file" "$(jget "$r" dataFile)" "S2-v2-app-read.json" "$(sig_line "$P/Contents/MacOS/probe")"
  local rr port=47965 pid1 pid2 pid3 info
  rr=$(app register agent upd.plist); evidence S2-v2-register.json "$rr" >/dev/null
  if [ "$(jget "$rr" status)" != enabled ]; then
    note S2 "SMAppService did not enable the v2 agent: $(jget "$rr" error.message) (status $(jget "$rr" status)); the agent part runs through launchctl bootstrap"
    echo "launchctl bootstrap (fallback)" > "$(REG_FILE upd)"
    cat > "$WORK/fallback-upd.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$UPD_ID.upd</string>
  <key>Program</key><string>$P/Contents/MacOS/probe-server-app</string>
  <key>ProgramArguments</key><array><string>probe-server-app</string><string>--server</string><string>--port</string><string>$port</string><string>--method</string><string>upd</string><string>--work</string><string>$WORK</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>EnvironmentVariables</key><dict><key>IRONPET_ROOT</key><string>$IRONPET_ROOT</string><key>IRONPET_DESKTOP_CONFIG</key><string>$IRONPET_DESKTOP_CONFIG</string></dict>
</dict></plist>
EOF
    launchctl bootstrap "gui/$UIDN" "$WORK/fallback-upd.plist" 2>/dev/null
  else echo "SMAppService" > "$(REG_FILE upd)"; fi
  pid1=$(wait_up $port 20)
  if [ -z "$pid1" ] && [ "$(reg_mode upd)" = SMAppService ]; then
    evidence S2-first-start-failed.txt "$(lc_print "$UPD_ID.upd")" >/dev/null
    note S2 "the v2 agent was enabled but did not start within 20 s after the first register; one unregister and register fixed it (the same happened with a stale registration of an older build of the same bundle id)"
    app unregister agent upd.plist >/dev/null; sleep 2; rr=$(app register agent upd.plist); evidence S2-v2-register-2.json "$rr" >/dev/null
    pid1=$(wait_up $port 20)
  fi
  if [ -z "$pid1" ]; then row S2 "v2 server agent" "start" "agent did not start" "" ""; APP="$sv"; return; fi
  r=$(req $port 8 kread proto1272.upd)
  row S2 "v2 server agent after replacing v1" "reads v1's item (other binary)" "$(kresult "$(jget "$r" name)")$ADHOC_NOTE" "$(evidence S2-v2-server-read.json "$r")" "$(sig_of_method upd)"
  r=$(req $port 5 dfile)
  row S2 "v2 server agent after replacing v1" "reads v1's data file" "$(jget "$r" dataFile)" "S2-v2-server-read.json" "$(sig_of_method upd)"
  # What replacing the bundle does to the running agent.
  rm -rf "$P"; ditto "$BUNDLES/upd/v2b/$APP_NAME.app" "$P"
  sleep 4
  pid2=$(pid_of_reply "$(req $port 1 ping)")
  info=$(req $port 3 info)
  local st; st=$(app status agent upd.plist)
  evidence S2-agent-after-replace.txt "ping pid: ${pid2:-none}; info: $info; status: $st; launchctl: $(lc_print "$UPD_ID.upd" | grep -E 'state|pid|program' | head -6)" >/dev/null
  if [ -z "$pid2" ]; then
    row S2 "running v2 agent, bundle replaced by v2b" "what replacing did" "the agent stopped (no answer 4 s after the replace); SMAppService status $(jget "$st" status)" "evidence/S2-agent-after-replace.txt" "$(sig_of_method upd)"
  else
    row S2 "running v2 agent, bundle replaced by v2b" "what replacing did" "still running: pid $pid1 to $pid2, build tag $(jget "$info" buildTag) (v2 is the old binary, v2b the new); SMAppService status $(jget "$st" status)" "evidence/S2-agent-after-replace.txt" "$(sig_of_method upd)"
    kill -9 "$pid2" 2>/dev/null
    pid3=$(wait_up $port 20 "$pid2")
    info=$(req $port 3 info)
    local txt st2 lcs; st2=$(app status agent upd.plist); lcs=$(lc_print "$UPD_ID.upd" | grep -E '^\s*(state|runs|last exit code|job state|reason|spawn type) =' | tr -s '\t ' ' ' | tr '\n' ';')
    txt="not restarted within 20 s; SMAppService status $(jget "$st2" status); launchd: ${lcs:-job not loaded}"; [ -n "$pid3" ] && txt="restarted as pid $pid3 with build tag $(jget "$info" buildTag)"
    evidence S2-after-kill-launchctl.txt "$(lc_print "$UPD_ID.upd")" >/dev/null
    row S2 "replaced bundle, agent killed with kill -9" "which binary launchd starts" "$txt" "$(evidence S2-agent-after-kill.json "$info")" "$(sig_of_method upd)"
    # What an updater has to do: register again from the new bundle.
    app unregister agent upd.plist >/dev/null; wait_down $port 8 >/dev/null
    rr=$(app register agent upd.plist); evidence S2-reregister.json "$rr" >/dev/null
    pid3=$(wait_up $port 15); info=$(req $port 3 info)
    txt="agent did not start: $(jget "$rr" error.message)"; [ -n "$pid3" ] && txt="pid $pid3, build tag $(jget "$info" buildTag)"
    row S2 "replaced bundle, unregister then register" "which binary runs" "$txt" "S2-reregister.json" "$(sig_of_method upd)"
  fi
  stop_method upd 2>/dev/null
  APP="$sv"
}

wcount() { printf '%s' "$1" | grep -o "\"$2\":[0-9]*" | head -1 | cut -d: -f3 | awk '{print $1+0}'; }

s3_tcc() {
  say "S3 protected folders"
  if [ "$WITH_TCC" != 1 ]; then note S3 "not run: needs --with-tcc, because macOS can show folder-access dialogs on screen"; return; fi
  local fda="" f
  for f in "$HOME/Library/Safari" "$HOME/Library/Mail" "$HOME/Library/Messages"; do [ -d "$f" ] && { fda="$f"; break; }; done
  [ -z "$fda" ] && note S3 "no Full Disk Access folder (Safari, Mail, Messages) exists on this Mac"
  prepare_keychain >/dev/null
  local prompts_ok=$TCC_PROMPTS
  [ "$TCC_PROMPTS" = 1 ] || note S3 "Desktop, Documents and Downloads are not run by default: one attempt raises a dialog that stays on screen after the reader exits (seen on macOS 27.3). Add --tcc-prompts to run them."
  local m dir mode port spid cpid chk sresp cresp res t0 before after gone tlog en shown dlg
  for m in $METHODS; do
    port=$(port_of "$m")
    if [ "$m" = l0 ]; then
      # The app stays running, so the server's responsible process is a live app.
      open -n --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app client --name l0 --port "$port" --spawn --work "$WORK"
      echo "app client (no launchd)" > "$(REG_FILE l0)"
      wait_up "$port" 15 >/dev/null
    else start_method "$m" || { row S3 "$(method_text $m)" all "server did not start" "" "$(sig_of_method $m)"; continue; }; fi
    spid=$(pid_of_reply "$(req "$port" 2 ping)")
    chk=$(mkchild "$port" process); cpid=$(jget "$chk" childPid)
    sresp=$("$TOOL" tool resp "$spid"); cresp=$("$TOOL" tool resp "$cpid")
    note S3 "$m: server pid $spid, responsible $(jget "$sresp" responsiblePid) ($(jget "$sresp" responsibleExe)); its /bin/sleep child $cpid, responsible $(jget "$cresp" responsiblePid) ($(jget "$cresp" responsibleExe))"
    for dir in ${fda:+"$fda"} "$HOME/Desktop" "$HOME/Documents" "$HOME/Downloads"; do
      for mode in direct child; do
        # The folders that prompt run only while no earlier dialog is left standing.
        if [ "$dir" != "$fda" ] && [ "$prompts_ok" != 1 ]; then
          [ "$dir" = "$HOME/Desktop" ] && [ "$mode" = direct ] && row S3 "$(method_text $m)" "Desktop, Documents, Downloads" "not run, see notes (a dialog stays on screen)" "" "$(sig_of_method $m)"
          continue
        fi
        t0=$(date '+%Y-%m-%d %H:%M:%S')
        before=$("$TOOL" tool windows)
        if [ "$mode" = direct ]; then res=$(req "$port" 10 list "$dir"); else res=$(req "$port" 10 list "$dir" child); fi
        sleep 1
        after=$("$TOOL" tool windows)
        tlog=$(log show --start "$t0" --predicate 'subsystem == "com.apple.TCC"' --style compact 2>/dev/null | grep -E "$BUNDLE_ID|ironpet-proto1272-" | grep -E 'AUTHREQ_PROMPTING|AUTHREQ_ATTRIBUTION' | cut -c1-600 | head -12)
        en="S3-$m-$(basename "$dir")-$mode"
        case "$res" in
          TIMEOUT|REFUSED) shown="no answer in 10 s (blocked on the dialog)" ;;
          *) if [ -n "$(jget "$res" count)" ]; then shown="$(jget "$res" count) entries"; else shown="$(jget "$res" errno | sed 's/^./errno &/') $(jget "$res" error)"; fi ;;
        esac
        local svc subj
        svc=$(printf '%s\n' "$tlog" | sed -n 's/.*AUTHREQ_PROMPTING.*service=\([^,]*\),.*/\1/p' | head -1)
        subj=$(printf '%s\n' "$tlog" | sed -n 's/.*AUTHREQ_PROMPTING.*subject=Sub:{\([^}]*\)}.*/\1/p' | head -1)
        if [ -n "$svc" ]; then dlg="prompt: yes, $svc, names $subj"; else dlg="prompt: none in the tccd log"; fi
        local ucn_b ucn_a; ucn_b=$(wcount "$before" UserNotificationCenter:8); ucn_a=$(wcount "$after" UserNotificationCenter:8)
        evidence "$en.txt" "reply: $res
windows before: $before
windows after: $after
tccd log (probe lines, attribution and prompting):
$tlog" >/dev/null
        row S3 "$(method_text $m)" "$(basename "$dir") $mode" "$shown; $dlg; responsible pid $(jget "$sresp" responsiblePid) (server), $(jget "$cresp" responsiblePid) (child)" "evidence/$en.txt" "$(sig_of_method $m)"
        if [ "${shown#no answer}" != "$shown" ]; then
          # The reader is stuck on a dialog. End it, then look whether the dialog went away with it.
          pkill -P "$spid" 2>/dev/null; kill -9 "$spid" 2>/dev/null
          sleep 3
          gone=$("$TOOL" tool windows)
          evidence "$en-after-kill.txt" "UserNotificationCenter windows: $ucn_b before the attempt, $(wcount "$gone" UserNotificationCenter:8) three seconds after the reader was killed. All windows: $gone" >/dev/null
          if [ "$(wcount "$gone" UserNotificationCenter:8)" -gt "$ucn_b" ]; then
            note S3 "STOP: after the reader of $(basename "$dir") ($mode, $m) was killed, the dialog stayed (UserNotificationCenter windows $ucn_b before, $(wcount "$gone" UserNotificationCenter:8) after). The folders that prompt are not run again. Nobody answered it."
            prompts_ok=0
          else note S3 "after killing the blocked reader ($m $(basename "$dir") $mode) the dialog went away"; fi
          if [ "$m" = l0 ]; then app spawn "$port" >/dev/null; fi
          spid=$(wait_up "$port" 25 "$spid")
          [ -z "$spid" ] && { note S3 "$m server did not come back after the kill"; break 2; }
          chk=$(mkchild "$port" process); cpid=$(jget "$chk" childPid); cresp=$("$TOOL" tool resp "$cpid"); sresp=$("$TOOL" tool resp "$spid")
        fi
      done
    done
    touch "$WORK/client-l0.stop"
    stop_method "$m"
    [ "$m" = l0 ] && pkill -f "$WORK/.*--method l0|--method l0 --work $WORK" 2>/dev/null
  done
  evidence S3-tccd-all.txt "$(log show --last 30m --predicate 'subsystem == "com.apple.TCC"' --style compact 2>/dev/null | grep -E "$BUNDLE_ID|ironpet-proto1272-" | cut -c1-700 | head -120)" >/dev/null
  [ "$prompts_ok" = 1 ] || echo "S3 prompt folders stopped early" > "$WORK/s3-stopped"
}

s4_restart() {
  say "S4 restart after kill -9"
  prepare_keychain >/dev/null
  local m port p0 p1 t0 t1 down up reconnect
  for m in $METHODS; do
    port=$(port_of "$m")
    rm -f "$WORK/client-$m.jsonl"
    if [ "$m" = l0 ]; then
      open -n --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app client --name l0 --port "$port" --spawn --work "$WORK"; echo "app client (no launchd)" > "$(REG_FILE l0)"
    else
      start_method "$m" || { row S4 "$(method_text $m)" "kill -9" "server did not start" "" "$(sig_of_method $m)"; continue; }
      open -n --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app client --name "$m" --port "$port" --work "$WORK"
    fi
    p0=$(wait_up "$port" 15); sleep 1
    if [ -z "$p0" ]; then row S4 "$(method_text $m)" "kill -9" "server did not start" "" "$(sig_of_method $m)"; stop_method "$m"; continue; fi
    t0=$(now_ms); kill -9 "$p0"
    p1=$(wait_up "$port" 25 "$p0"); t1=$(now_ms)
    sleep 1
    if [ -n "$p1" ]; then
      reconnect=$(awk -v t0="$t0" '/"ev":"down"/ { match($0, /"ts":[0-9]+/); ts=substr($0, RSTART+5, RLENGTH-5); if (ts+0 >= t0-200 && !d) d=ts } /"ev":"up"/ { match($0, /"ts":[0-9]+/); ts=substr($0, RSTART+5, RLENGTH-5); if (d && ts+0 > d && !u) u=ts } END { if (d && u) printf "%.1f", (u-d)/1000 }' "$WORK/client-$m.jsonl" 2>/dev/null)
      row S4 "$(method_text $m)" "kill -9" "started again as pid $p1 after $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", (b-a)/1000}') s; client log: down to up ${reconnect:-n/a} s" "$(evidence "S4-$m-client.jsonl" "$(cat "$WORK/client-$m.jsonl" 2>/dev/null)")" "$(sig_of_method $m)"
    else
      row S4 "$(method_text $m)" "kill -9" "not started again within 25 s" "$(evidence "S4-$m-client.jsonl" "$(cat "$WORK/client-$m.jsonl" 2>/dev/null)")" "$(sig_of_method $m)"
      [ "$m" = l0 ] && :
    fi
    # A clean exit 0 must not restart the server (KeepAlive SuccessfulExit false).
    p0=$(pid_of_reply "$(req "$port" 2 ping)")
    if [ -n "$p0" ]; then
      req "$port" 3 quit >/dev/null; sleep 6
      p1=$(pid_of_reply "$(req "$port" 1 ping)")
      if [ -z "$p1" ]; then row S4 "$(method_text $m)" "exit 0 (clean)" "stayed stopped for 6 s" "S4-$m-client.jsonl" "$(sig_of_method $m)"
      else row S4 "$(method_text $m)" "exit 0 (clean)" "RESTARTED as pid $p1 (not wanted)" "S4-$m-client.jsonl" "$(sig_of_method $m)"; fi
    fi
    touch "$WORK/client-$m.stop"; sleep 0.5
    stop_method "$m"
    [ "$m" = l0 ] && pkill -f "$WORK/.*--method l0|--method l0 --work $WORK" 2>/dev/null
  done
}

mkchild() { # port kind -> the reply JSON; the pid is remembered so the cleanup can end it
  local r; r=$(req "$1" 3 child "${2:-process}")
  [ -n "$(jget "$r" childPid)" ] && echo "$(jget "$r" childPid)" >> "$WORK/child-pids"
  echo "$r"
}
# alive: true for a running process, false for a zombie or a missing one.
alive() { local s; s=$(ps -o stat= -p "$1" 2>/dev/null); [ -n "$s" ] && [ "${s:0:1}" != Z ]; }

s5_stop() {
  say "S5 full stop and children"
  prepare_keychain >/dev/null
  local m port pid chk cpid left kind cl
  for m in $METHODS; do
    port=$(port_of "$m")
    for kind in process spawn; do
      local label="child by $([ "$kind" = process ] && echo Foundation.Process || echo posix_spawn)"
      # A: the user's full stop
      start_method "$m" || { row S5 "$(method_text $m)" "full stop, $label" "server did not start" "" "$(sig_of_method $m)"; continue; }
      pid=$(pid_of_reply "$(req "$port" 2 ping)"); chk=$(mkchild "$port" "$kind"); cpid=$(jget "$chk" childPid)
      stop_method "$m"; sleep 2
      left=$(probe_procs | grep -c .); cl="gone"; alive "$cpid" && cl="STILL RUNNING"
      row S5 "$(method_text $m)" "full stop (unregister or bootout, client closed), $label" "server pid $pid: $(alive "$pid" && echo STILL RUNNING || echo gone); child /bin/sleep $cpid: $cl; probe processes left: $left; child pgid $(jget "$chk" childPgid) vs server pgid $(jget "$chk" serverPgid)" "$(evidence "S5-$m-$kind-stop.json" "$chk")" "$(sig_of_method $m)"
      alive "$cpid" && kill "$cpid" 2>/dev/null
      # B: kill -9 of the server alone
      start_method "$m" || continue
      pid=$(pid_of_reply "$(req "$port" 2 ping)"); chk=$(mkchild "$port" "$kind"); cpid=$(jget "$chk" childPid)
      kill -9 "$pid"; sleep 3
      cl="gone"; alive "$cpid" && cl="STILL RUNNING (orphan, parent $(ps -o ppid= -p "$cpid" | tr -d ' '))"
      row S5 "$(method_text $m)" "kill -9 of the server alone, $label" "server pid $pid killed; child /bin/sleep $cpid: $cl; child pgid $(jget "$chk" childPgid) vs server pgid $(jget "$chk" serverPgid), sid $(jget "$chk" childSid) vs $(jget "$chk" serverSid)" "S5-$m-$kind-stop.json" "$(sig_of_method $m)"
      alive "$cpid" && kill "$cpid" 2>/dev/null
      stop_method "$m"; sleep 1
      [ "$m" = l0 ] && pkill -f "$WORK/.*--method l0|--method l0 --work $WORK" 2>/dev/null
    done
  done
}

s6_registered() {
  say "S6 registered items"
  local m out ev
  for m in l1a l2 l3; do
    if ! start_method "$m"; then row S6 "$(method_text $m)" registered "could not register or start" "" "$(sig_of_method $m)"; continue; fi
    local name; if [ "$m" = l3 ]; then name="$HELPER_ID"; out=$(app status login "$name"); else out=$(app status agent "$m.plist"); fi
    ev=$(lc_print "$(label_of "$m")")
    evidence "S6-$m-launchctl-print.txt" "$ev" >/dev/null
    local keep runat
    keep=$(printf '%s\n' "$ev" | grep -E 'successful exit =>' | head -2 | tr -d '\t' | tr '\n' ';')
    runat=$(printf '%s\n' "$ev" | grep -E '^\s(type|state|managed_by|program identifier|parent bundle identifier|minimum runtime|runs|last exit code) =' | tr -d '\t' | tr '\n' ';')
    row S6 "$(method_text $m)" "registered, no restart" "SMAppService status $(jget "$out" status); mode $(reg_mode "$m"); launchctl print: ${runat:-nothing found} semaphores ${keep:-none}. RunAtLoad has no line in launchctl print, the job was running right after register" "evidence/S6-$m-launchctl-print.txt" "$(sig_of_method $m)"
    stop_method "$m"
  done
  local logout; logout=$(tmo 20 log show --last 10m --style compact --predicate 'eventMessage CONTAINS[c] "proto1272" AND (process == "backgroundtaskmanagementd" OR process == "usernoted" OR process == "NotificationCenter")' 2>&1 | grep -i -E 'background|notification|proto1272' | head -10)
  evidence S6-notification-log.txt "${logout:-no matching line}" >/dev/null
  note S6 "Background Items Added text: not readable. The notification text is not in the unified log, and reading the notification center needs Accessibility or Screen Recording, which the kit never asks for. The log only shows backgroundtaskmanagementd evaluating each item (evidence/S6-notification-log.txt, $(printf '%s\n' "$logout" | grep -c backgroundtaskmanagementd) lines)."
  local btm; btm=$(sfltool dumpbtm 2>&1 | head -3)
  note S6 "sfltool dumpbtm without sudo: $(printf '%s' "$btm" | tr '\n' ' ' | head -c 160)"
  note S6 "NOT MEASURED: a real restart or a new login. This Mac is shared with other running work, and the kit never uses sudo, reboots or logs out. Use --register-only, restart, then --after-login on a Mac where that is allowed."
}

register_only() {
  say "registering l1a, l2 and l3 and leaving them for a restart"
  prepare_keychain >/dev/null
  local m; for m in l1a l2 l3; do start_method "$m" && row S6 "$(method_text $m)" "registered before restart" "$(reg_mode "$m"), answers on $(port_of "$m")" "" "$(sig_of_method $m)"; done
  mkdir -p "$OUT"; cp -R "$WORK"/reg-* "$OUT"/ 2>/dev/null
  printf '%s\n' "$APP" > "$OUT/registered-app-path"
  say "Now restart or log out and in, then run: measure.sh --after-login --bundles <the same bundles>"
  KEEP_REGISTERED=1
}

after_login() {
  say "after a restart or login"
  local m port pid st name boot
  boot=$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\),.*/\1/')
  for m in l1a l2 l3; do
    port=$(port_of "$m")
    if [ "$m" = l3 ]; then name="$HELPER_ID"; st=$(app status login "$name"); else st=$(app status agent "$m.plist"); fi
    pid=$(pid_of_reply "$(req "$port" 2 ping)")
    if [ -n "$pid" ]; then
      local started; started=$(ps -o lstart= -p "$pid")
      row S6 "$(method_text $m)" "after restart or login" "came back: pid $pid, started $started (boot at $(date -r "$boot" '+%F %T')); SMAppService status $(jget "$st" status)" "" "$(sig_of_method $m)"
    else
      row S6 "$(method_text $m)" "after restart or login" "NOT running; SMAppService status $(jget "$st" status)" "" "$(sig_of_method $m)"
    fi
  done
}

# ---------------------------------------------------------------- cleanup (S7)

KEEP_REGISTERED=0
cleanup() {
  [ "$DRY" = 1 ] && return 0
  [ -x "$TOOL" ] || TOOL=$(ls "$BUILD"/probe-v2 2>/dev/null)
  say "cleanup"
  local f m
  for f in "$WORK"/client-*.jsonl; do [ -e "$f" ] && touch "${f%.jsonl}.stop"; done
  for m in l1a l1b l2 upd; do [ -d "$APP" ] && tmo 20 open -n -W --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app unregister agent "$m.plist" --out /dev/null --work "$WORK" >/dev/null 2>&1; done
  [ -d "$APP" ] && tmo 20 open -n -W --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" -a "$APP" --args app unregister login "$HELPER_ID" --out /dev/null --work "$WORK" >/dev/null 2>&1
  local l
  for l in $(launchctl print "gui/$UIDN" 2>/dev/null | grep -v -E '=> (enabled|disabled)' | grep -o "$BUNDLE_ID"'[A-Za-z0-9._-]*' | sort -u); do
    launchctl bootout "gui/$UIDN/$l" >/dev/null 2>&1
  done
  sleep 1
  local pids; pids=$(probe_procs | awk '{print $1}')
  [ -n "$pids" ] && kill $pids 2>/dev/null; sleep 1
  pids=$(probe_procs | awk '{print $1}'); [ -n "$pids" ] && kill -9 $pids 2>/dev/null
  if [ -e "$WORK/child-pids" ]; then
    while read -r p; do case "$(ps -o command= -p "$p" 2>/dev/null | tr -s ' ')" in "/bin/sleep 600"|"sleep 600") kill "$p" 2>/dev/null ;; esac; done < "$WORK/child-pids"
  fi
  for id in "$BUNDLE_ID" "$SERVER_ID" "$HELPER_ID" "$UPD_ID" "$UPD_ID.server" "$UPD_ID.helper"; do case "$id" in dev.ironpet.proto1272.*) ;; *) continue ;; esac; tccutil reset All "$id" >/dev/null 2>&1; done
  if [ -e "$WORK/applications" ]; then while read -r a; do case "$a" in "$HOME/Applications/$APP_NAME.app") rm -rf "$a" ;; esac; done < "$WORK/applications"; fi
  sleep 1
  local jobs procs apps kc
  jobs=$(lc_count); records=$(launchctl print "gui/$UIDN" 2>/dev/null | grep -F "\"$BUNDLE_ID" | grep -c -E '=> (enabled|disabled)'); procs=$(probe_procs | grep -c .)
  apps=$(ls -d "$HOME/Applications/$APP_NAME.app" 2>/dev/null | grep -c .)
  rm -rf "$WORK"
  kc=$(find "$WORK" -name '*.keychain-db' 2>/dev/null | grep -c .)
  [ -e "$WORK" ] && kc=$((kc + 1))
  CLEAN_REPORT="launchctl print gui/$UIDN lines naming proto1272, jobs and endpoints: $jobs (plus $records override records in launchd's disabled-services map, which SMAppService writes and which only root can remove); probe processes: $procs; bundles in ~/Applications: $apps; throwaway keychain files: $kc; scratch folder removed"
  if [ "$jobs" = 0 ] && [ "$procs" = 0 ] && [ "$apps" = 0 ] && [ "$kc" = 0 ]; then CLEAN_OK="clean"; else CLEAN_OK="LEFTOVERS"; fi
}

render() {
  mkdir -p "$OUT"
  [ -f "$ROWS" ] || return 0
  {
    echo "# Server split probe results"
    echo
    echo "Run: $(date '+%Y-%m-%d %H:%M') on $ENV_NOTE. Signature: **$SIGN_NAME**."
    if [ -z "$IDENTITY" ]; then
      echo
      echo "Everything here is signed ad hoc. An ad hoc designated requirement is the cdhash of that one binary. Rows that compare two different binaries, or a build with its update, fail for that reason and are marked \"ad hoc: not valid for a release\". Rows that compare a process with itself are valid."
    fi
    echo
    echo "| Scenario | Launch method | Case | Result | Evidence | Signature |"
    echo "|---|---|---|---|---|---|"
    awk -F'\t' '{ printf "| %s | %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, ($5 == "" ? "" : "`" $5 "`"), $6 }' "$ROWS"
    echo
    echo "## Notes"
    echo
    if [ -f "$NOTES" ]; then awk -F'\t' '{ printf "- %s: %s\n", $1, $2 }' "$NOTES"; fi
    echo
    echo "## Cleanup (S7)"
    echo
    echo "${CLEAN_REPORT:-cleanup did not run}. Result: ${CLEAN_OK:-unknown}."
  } > "$OUT/RESULTS.md"
  # The same rows as JSON, without needing jq.
  awk -F'\t' 'function e(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
    BEGIN { printf "[" } { printf "%s{\"scenario\":\"%s\",\"method\":\"%s\",\"case\":\"%s\",\"result\":\"%s\",\"evidence\":\"%s\",\"signature\":\"%s\"}", (NR > 1 ? "," : ""), e($1), e($2), e($3), e($4), e($5), e($6) } END { print "]" }' "$ROWS" > "$OUT/results.json"
}

finish() {
  trap - EXIT INT TERM
  [ "$DRY" = 1 ] && exit 0
  if [ "$KEEP_REGISTERED" = 1 ]; then
    say "left registered for the restart; nothing was cleaned up. Run measure.sh --after-login afterwards."
    render; exit 0
  fi
  cleanup
  row S7 "all" "nothing left behind" "${CLEAN_OK:-unknown}: ${CLEAN_REPORT:-}" "" "$SIGN_NAME"
  render
  say "$CLEAN_REPORT"
  say "results: $OUT/RESULTS.md"
  [ "${CLEAN_OK:-}" = clean ]
  exit $?
}


# ---------------------------------------------------------------- 1289: which name does macOS show for the server's permission requests

# The bundle is laid out like the final one: Contents/MacOS/app (the AppKit app) and Contents/MacOS/IronPetHost (the server).
# The server is signed first, with its own identifier, then the app. Both carry the hardened runtime and the app's entitlements.
make_bundle_1289() { # dest.app binary
  local app="$1" bin="$2" c="$1/Contents"
  run mkdir -p "$c/MacOS"
  run cp "$bin" "$c/MacOS/app"
  run cp "$bin" "$c/MacOS/IronPetHost"
  if [ "$DRY" = 0 ]; then
    cat > "$c/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>app</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><false/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSMicrophoneUsageDescription</key><string>Test app 1289: asks for the microphone to see which name macOS shows.</string>
</dict></plist>
EOF
  else
    echo "+ write $c/Info.plist (CFBundleName $APP_NAME, LSUIElement false)"
  fi
  codesign_cmd "$c/MacOS/IronPetHost" "$SERVER_ID"
  codesign_cmd "$app" "$BUNDLE_ID"
}

build_1289() {
  say "building and signing with: $SIGN_NAME"
  run mkdir -p "$BUILD" "$BUNDLES"
  run swiftc -O -suppress-warnings -o "$BUILD/probe-1289" "$HERE/probe.swift" || { say "swiftc failed"; return 1; }
  [ "$DRY" = 0 ] && codesign --force --sign - "$BUILD/probe-1289" >/dev/null 2>&1
  [ -d "$APP" ] && run rm -r "$APP"
  make_bundle_1289 "$APP" "$BUILD/probe-1289"
  if [ "$DRY" = 0 ]; then
    codesign --verify --deep --strict "$APP" 2>&1 || { say "signature check failed for $APP"; return 1; }
  fi
}

# Lines of the tccd log between two epoch seconds. `log show` needs no permission.
tcc_log() { # from-epoch to-epoch
  log show --style compact --start "$(date -r "$1" '+%Y-%m-%d %H:%M:%S')" --end "$(date -r "$2" '+%Y-%m-%d %H:%M:%S')" \
    --predicate 'subsystem == "com.apple.TCC"' 2>/dev/null
}

event_of() { # file who step ev key -> value of key in the matching event
  python3 -I - "$@" <<'PY'
import json, sys
f, who, step, ev, key = sys.argv[1:6]
for line in open(f):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if e.get("who") == who and e.get("step") == step and e.get("ev") == ev:
        v = e.get(key, "")
        print(json.dumps(v) if isinstance(v, (dict, list)) else v)
        break
PY
}

run_1289() {
  local EV="$OUT/evidence-1289" R="$OUT/RESULTS-1289.md"
  mkdir -p "$EV" "$WORK"
  find "$EV" -type f -delete
  find "$WORK" -maxdepth 1 -name 'perm1289-*' -type f -delete
  local t0; t0=$(date +%s)
  say "starting $APP_NAME with open; signing: $SIGN_NAME"
  open -n --env IRONPET_ROOT="$IRONPET_ROOT" --env IRONPET_DESKTOP_CONFIG="$IRONPET_DESKTOP_CONFIG" "$APP" --args --work "$WORK"
  # Poll the on-screen windows above layer 0 (dialogs) by owner name: it needs no permission. Log when the set changes.
  local last="" now end=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -le "$end" ]; do
    now=$("$BUILD/probe-1289" tool windows)
    if [ "$now" != "$last" ]; then echo "$(date +%H:%M:%S) $now" >> "$EV/windows.log"; last="$now"; fi
    grep -q '"ev":"done".*"who":"app"' "$WORK/perm1289-app.jsonl" 2>/dev/null && break
    sleep 1
  done
  sleep 3
  now=$("$BUILD/probe-1289" tool windows); echo "$(date +%H:%M:%S) $now (end)" >> "$EV/windows.log"
  cp "$WORK/perm1289-server.jsonl" "$WORK/perm1289-app.jsonl" "$EV/" 2>/dev/null
  codesign -dvvv "$APP" > "$EV/codesign-app.txt" 2>&1
  codesign -dvvv "$APP/Contents/MacOS/IronPetHost" > "$EV/codesign-server.txt" 2>&1
  tcc_log "$t0" "$(( $(date +%s) + 1 ))" > "$EV/tccd-whole-run.log"
  {
    echo "# Probe 1289: permission requests of the server and of the app"
    echo
    echo "- Mac: $ENV_NOTE"
    echo "- Signing: $SIGN_NAME"
    echo "- Server signature: $(sig_line "$APP/Contents/MacOS/IronPetHost")"
    echo "- App signature: $(sig_line "$APP/Contents/MacOS/app")"
    echo "- Windows above layer 0 at the end, by owner (a dialog shows as its owner): $now"
    echo
    echo "| Requested by | Service | pid | Responsible process (responsibility_get_pid_responsible_for_pid) | Answer to the call |"
    echo "|---|---|---|---|---|"
  } > "$R"
  local who step b a pid resp ans from to f
  for who in server app; do
    f="$WORK/perm1289-$who.jsonl"
    for step in microphone screen accessibility; do
      pid=$(event_of "$f" "$who" "$step" before pid); resp=$(event_of "$f" "$who" "$step" before responsibleExe)
      ans=$(event_of "$f" "$who" "$step" after answer); [ -z "$ans" ] && ans=$(event_of "$f" "$who" "$step" after shareableContent)
      [ -z "$ans" ] && ans="promptReturned=$(event_of "$f" "$who" "$step" after promptReturned)"
      echo "| $who | $step | ${pid:-?} | ${resp:-?} | $(clean_cell "$ans") |" >> "$R"
      b=$(event_of "$f" "$who" "$step" before ts); a=$(event_of "$f" "$who" "$step" after ts)
      if [ -n "$b" ] && [ -n "$a" ]; then
        from=$(( b / 1000 - 1 )); to=$(( a / 1000 + 3 ))
        tcc_log "$from" "$to" > "$EV/tccd-$who-$step.log"
      fi
    done
  done
  {
    echo
    echo "## tccd lines per request (AUTHREQ and prompt lines; the full slices are in evidence-1289/tccd-*.log)"
    for who in server app; do
      for step in microphone screen accessibility; do
        echo
        echo "### $who, $step"
        echo '```'
        grep -E 'AUTHREQ|rompt' "$EV/tccd-$who-$step.log" 2>/dev/null | cut -c1-900
        echo '```'
      done
    done
  } >> "$R"
  say "results: $R"
}

clean_1289() {
  pkill -f -- '--perm1289-server' 2>/dev/null
  osascript -e 'if application id "dev.ironpet.test1289.probe" is running then tell application id "dev.ironpet.test1289.probe" to quit' >/dev/null 2>&1
  find "$WORK" -mindepth 1 -delete
  rmdir "$WORK"
  say "removed $WORK (the test bundle was in it)"
}

main_1289() {
  if [ "$CLEAN1289" = 1 ]; then clean_1289; return 0; fi
  if [ "$DRY" = 1 ]; then
    say "dry run: nothing is built or signed, the commands are only printed. Identity: $SIGN_NAME. Bundle id: $BUNDLE_ID."
    build_1289; return 0
  fi
  if [ -n "$BUILD_ONLY" ]; then
    BUILD="$BUILD_ONLY/.build"; BUNDLES="$BUILD_ONLY"; APP="$BUNDLES/$APP_NAME.app"
    build_1289; return $?
  fi
  mkdir -p "$OUT" "$WORK" "$BUILD"
  if [ -n "$BUNDLES_IN" ]; then
    mkdir -p "$BUNDLES"; [ -d "$APP" ] && rm -r "$APP"; ditto "$BUNDLES_IN/$APP_NAME.app" "$APP"
    cp "$APP/Contents/MacOS/app" "$BUILD/probe-1289"
  else
    build_1289 || return 1
  fi
  run_1289
}

if [ "$P1289" = 1 ]; then main_1289; exit $?; fi

# ---------------------------------------------------------------- main

if [ "$DRY" = 1 ]; then
  say "dry run: nothing is built or signed, the commands are only printed. Identity: $SIGN_NAME. Bundle id: $BUNDLE_ID."
  build_all
  exit 0
fi

if [ -n "$BUILD_ONLY" ]; then
  BUILD="$BUILD_ONLY/.build"; BUNDLES="$BUILD_ONLY"; APP="$BUNDLES/$APP_NAME.app"; TOOL="$BUILD/probe-v2"
  build_all; rc=$?
  [ $rc = 0 ] && say "signed bundles are in $BUILD_ONLY ($SIGN_NAME). Copy $APP_NAME.app and upd/, not the identity."
  rm -rf "$BUILD"
  exit $rc
fi

mkdir -p "$OUT" "$WORK"
if [ "$AFTER_LOGIN" = 0 ]; then rm -rf "$EVID"; rm -f "$ROWS" "$NOTES"; fi
trap finish EXIT
trap 'exit 130' INT TERM

if [ "$AFTER_LOGIN" = 1 ]; then
  APP=$(cat "$OUT/registered-app-path"); BUNDLES=$(dirname "$APP"); mkdir -p "$BUILD"; cp "$APP/Contents/MacOS/probe" "$TOOL"
  say "using the bundle registered before the restart: $APP"
elif [ -n "$BUNDLES_IN" ]; then
  mkdir -p "$BUNDLES"; ditto "$BUNDLES_IN/$APP_NAME.app" "$APP"; ditto "$BUNDLES_IN/upd" "$BUNDLES/upd"
  mkdir -p "$BUILD"; cp "$APP/Contents/MacOS/probe" "$TOOL"
  say "using the signed bundles from $BUNDLES_IN"
else
  build_all || exit 1
fi

if [ "$AFTER_LOGIN" = 1 ]; then after_login; exit 0; fi
if [ "$REGISTER_ONLY" = 1 ]; then register_only; exit 0; fi

want S1 && s1_keychain
want S2 && s2_update
want S3 && s3_tcc
want S4 && s4_restart
want S5 && s5_stop
want S6 && s6_registered
exit 0
