#!/bin/bash
# Checks measure.sh's argument handling with --dry-run. Needs no signing identity: it only reads the printed codesign commands.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
fail=0
check() { if [ "$2" = ok ]; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
has() { printf '%s\n' "$1" | grep -F -q -e "$2" && echo ok || echo no; }
lacks() { printf '%s\n' "$1" | grep -F -q -e "$2" && echo no || echo ok; }

ID="Developer ID Application: Example Name (ABCDE12345)"
QID=$(printf '%q' "$ID")

out=$("$HERE/measure.sh" --dry-run --identity "$ID" 2>&1)
check "identity from --identity is used to sign" "$(has "$out" "--sign $QID")"
check "identity run never signs ad hoc" "$(lacks "$out" "--sign -")"
check "identity run asks for a secure timestamp" "$(lacks "$out" "--timestamp=none")"
check "hardened runtime on every codesign" "$([ "$(printf '%s\n' "$out" | grep -c '^+ codesign')" = "$(printf '%s\n' "$out" | grep '^+ codesign' | grep -c -e '--options runtime')" ] && echo ok || echo no)"
check "the app's entitlements file is used" "$(has "$out" "--entitlements $REPO/Resources/IronPet.entitlements")"
check "the server binary has its own identifier" "$(has "$out" "--identifier dev.ironpet.proto1272.probe.server")"
check "the second server binary has the app's identifier" "$([ "$(printf '%s\n' "$out" | grep -c -e '--identifier dev.ironpet.proto1272.probe ')" -ge 2 ] && echo ok || echo no)"
check "the helper app is signed" "$(has "$out" "--identifier dev.ironpet.proto1272.probe.helper")"
check "the identity is named in the dry run header" "$(has "$out" "Identity: $ID")"

out=$(IDENTITY="$ID" "$HERE/measure.sh" --dry-run 2>&1)
check "identity from IDENTITY is used to sign" "$(has "$out" "--sign $QID")"

out=$("$HERE/measure.sh" --dry-run 2>&1)
check "without an identity everything is signed ad hoc" "$(has "$out" "--sign - ")"
check "ad hoc names itself" "$(has "$out" "Identity: ad hoc")"
check "ad hoc run has no named identity" "$(lacks "$out" "Developer ID")"

out=$(PROBE_ALLOW_ANY_BUNDLE_ID=1 "$HERE/measure.sh" --dry-run --bundle-id com.example.Probe --identity "$ID" 2>&1)
check "--bundle-id sets the app identifier" "$(has "$out" "--identifier com.example.Probe ")"
check "--bundle-id sets the server identifier" "$(has "$out" "--identifier com.example.Probe.server")"

"$HERE/measure.sh" --dry-run --bundle-id com.example.Probe >/dev/null 2>&1; rc=$?
check "a foreign bundle id is refused on a shared Mac (exit 64)" "$([ "$rc" = 64 ] && echo ok || echo no)"
"$HERE/measure.sh" --nonsense >/dev/null 2>&1; rc=$?
check "an unknown option exits 64" "$([ "$rc" = 64 ] && echo ok || echo no)"

IRONPET_ROOT="$HOME/.ironpet" "$HERE/measure.sh" --dry-run >/dev/null 2>&1; rc=$?
check "IRONPET_ROOT inside ~/.ironpet is refused (exit 64)" "$([ "$rc" = 64 ] && echo ok || echo no)"
IRONPET_DESKTOP_CONFIG="$HOME/.ironpet/desktop" "$HERE/measure.sh" --dry-run >/dev/null 2>&1; rc=$?
check "IRONPET_DESKTOP_CONFIG inside ~/.ironpet is refused (exit 64)" "$([ "$rc" = 64 ] && echo ok || echo no)"

out=$("$HERE/measure.sh" --dry-run --probe-1289 2>&1)
check "1289: the app has its own test identifier" "$(has "$out" "--identifier dev.ironpet.test1289.probe ")"
check "1289: the server is signed first with its own identifier" "$(has "$out" "--identifier dev.ironpet.test1289.probe.server")"
check "1289: the server is signed before the app" "$([ "$(printf '%s\n' "$out" | grep -n -e 'identifier dev.ironpet.test1289.probe.server' | head -1 | cut -d: -f1)" -lt "$(printf '%s\n' "$out" | grep -n -e 'identifier dev.ironpet.test1289.probe ' | head -1 | cut -d: -f1)" ] && echo ok || echo no)"
check "1289: the bundle is named IronPet Probe 1289 with MacOS/app and MacOS/IronPetHost" "$([ "$(has "$out" "IronPet\\ Probe\\ 1289.app/Contents/MacOS/app")" = ok ] && has "$out" "Contents/MacOS/IronPetHost" || echo no)"
check "1289: the app is not an agent app (LSUIElement false)" "$(has "$out" "LSUIElement false")"
check "1289: hardened runtime on every codesign" "$([ "$(printf '%s\n' "$out" | grep -c '^+ codesign')" = "$(printf '%s\n' "$out" | grep '^+ codesign' | grep -c -e '--options runtime')" ] && echo ok || echo no)"
check "1289: without an identity it signs ad hoc and says so" "$([ "$(has "$out" "--sign - ")" = ok ] && has "$out" "Identity: ad hoc" || echo no)"
check "1289: the work folder is separate from the 1272 kit" "$(has "$out" "ironpet-test1289-")"
check "1289: nothing in the 1272 bundle ids" "$(lacks "$out" "proto1272")"
"$HERE/measure.sh" --dry-run --probe-1289 --work /private/tmp/elsewhere >/dev/null 2>&1; rc=$?
check "1289: a work folder that is not a test folder is refused (exit 64)" "$([ "$rc" = 64 ] && echo ok || echo no)"

exit $fail
