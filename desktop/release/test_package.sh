#!/usr/bin/env bash
# Checks package.sh's DLL walk with a fake objdump and fake files, because the real one needs a Windows build.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir swift vcpkg sys pets acp
printf '#!/usr/bin/env bash\necho 7\n' > IronPetHost.exe; chmod +x IronPetHost.exe
echo app > ironpet.exe; echo front > ironpet-front.exe; echo speech > ironpet-speech.exe; echo hook > ironpet-hook.exe
for f in swift/swiftCore.dll swift/Foundation.dll swift/BlocksRuntime.dll vcpkg/sqlite3.dll sys/KERNEL32.dll sys/VCRUNTIME140.dll sys/msvcp140.dll sys/ucrtbase.dll; do echo x > "$f"; done
echo png > pets/ghost.png
for a in claude codex pi; do echo "export {}" > "acp/$a.mjs"; done

# What the fake `objdump -p <file>` prints, by file name.
cat > objdump <<'SH'
#!/usr/bin/env bash
case "$(basename "$2")" in
  IronPetHost.exe) printf '\tDLL Name: Foundation.dll\r\n\tDLL Name: sqlite3.dll\r\n\tDLL Name: KERNEL32.dll\r\n\tDLL Name: api-ms-win-crt-runtime-l1-1-0.dll\r\n' ;;
  ironpet-front.exe) printf '\tDLL Name: KERNEL32.dll\n' ;;
  ironpet-hook.exe) printf '\tDLL Name: KERNEL32.dll\n' ;;
  ironpet-speech.exe) printf '\tDLL Name: KERNEL32.dll\n\tDLL Name: VCRUNTIME140.dll\n' ;;
  ironpet.exe) printf '\tDLL Name: VCRUNTIME140.dll\n\tDLL Name: ucrtbase.dll\n\tDLL Name: KERNEL32.dll\n' ;;
  Foundation.dll) printf '\tDLL Name: swiftCore.dll\n\tDLL Name: BlocksRuntime.dll\n\tDLL Name: msvcp140.dll\n' ;;
  swiftCore.dll) printf '\tDLL Name: VCRUNTIME140.dll\n\tDLL Name: Foundation.dll\n' ;;
  *) ;;
esac
SH
chmod +x objdump

run() { IRONPET_SCHEMA="${IRONPET_SCHEMA-7}" HOST_EXE=IronPetHost.exe DESKTOP_EXE=ironpet.exe FRONT_EXE="${FRONT_EXE-ironpet-front.exe}" SPEECH_EXE="${SPEECH_EXE-ironpet-speech.exe}" HOOK_EXE="${HOOK_EXE-ironpet-hook.exe}" PETS_DIR=pets ACP_DIR="${ACP_DIR_FOR_TEST:-acp}" DLL_DIRS="$work/swift:$work/vcpkg" SYSTEM_DIR="$work/sys" OBJDUMP="$work/objdump" bash "$here/package.sh" stage; }
run 2> log
want="BlocksRuntime.dll Foundation.dll IronPet.cmd IronPet.ps1 IronPetHost.exe LICENSE-lucide.txt README.txt VCRUNTIME140.dll acp/claude.mjs acp/codex.mjs acp/pi.mjs ironpet-front.exe ironpet-hook.exe ironpet-speech.exe ironpet.exe msvcp140.dll pets/ghost.png sqlite3.dll swiftCore.dll"
got=$(cd stage && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
if [ "$got" != "$want" ]; then echo "FAIL: staged [$got], want [$want]" >&2; exit 1; fi
echo "ok   stages the executables, their DLL tree, the C++ runtime, the pets, the launcher and the Lucide licence"
head -1 stage/LICENSE-lucide.txt | grep -q '^lucide-static [0-9]' || { echo "FAIL: LICENSE-lucide.txt does not start with the Lucide version" >&2; exit 1; }
grep -q 'ISC License' stage/LICENSE-lucide.txt || { echo "FAIL: LICENSE-lucide.txt has no licence text" >&2; exit 1; }
# Windows' own DLLs stay out.
if ls stage | grep -qi 'kernel32\|ucrtbase\|api-ms'; then echo "FAIL: a system DLL was copied" >&2; exit 1; fi
echo "ok   leaves Windows' own DLLs out"

# A DLL nobody has stops the script.
rm swift/swiftCore.dll
if run 2> log; then echo "FAIL: a missing DLL did not fail" >&2; exit 1; fi
grep -q 'swiftCore.dll' log
echo "ok   fails on a DLL it cannot find"

# A missing or empty adapter stops the script, so a zip without chat cannot ship.
echo x > swift/swiftCore.dll
: > acp/codex.mjs
if run 2> log; then echo "FAIL: an empty adapter did not fail" >&2; exit 1; fi
grep -q 'codex.mjs' log
rm acp/pi.mjs; echo "export {}" > acp/codex.mjs
if run 2> log; then echo "FAIL: a missing adapter did not fail" >&2; exit 1; fi
grep -q 'pi.mjs' log
echo "ok   fails when an adapter is missing or empty"

# A desktop build with the e2e-hooks feature (its script driver names IRONPET_E2E_SCRIPT) never ships.
echo "export {}" > acp/pi.mjs
echo "app IRONPET_E2E_SCRIPT" > ironpet.exe
if run 2> log; then echo "FAIL: an e2e-hooks build was staged" >&2; exit 1; fi
grep -q 'e2e-hooks' log
(export ALLOW_E2E_HOOKS=1; run 2> log) || { cat log >&2; echo "FAIL: ALLOW_E2E_HOOKS=1 did not stage an e2e-hooks build" >&2; exit 1; }
echo app > ironpet.exe
run 2> log
echo "ok   refuses a build with the e2e-hooks feature unless the update check allows it"

# The schema rule: the zip is not staged when IRONPET_SCHEMA is set and is not a number or not what the host prints, or when the host
# prints no number. An unset IRONPET_SCHEMA is the host's number.
for bad in abc 0 6; do
  if IRONPET_SCHEMA="$bad" run 2> log; then echo "FAIL: IRONPET_SCHEMA='$bad' did not fail" >&2; exit 1; fi
  grep -q 'IRONPET_SCHEMA' log
done
printf '#!/usr/bin/env bash\necho dev\n' > IronPetHost.exe
if IRONPET_SCHEMA= run 2> log; then echo "FAIL: a host with no schema number did not fail" >&2; exit 1; fi
grep -q 'not a positive integer' log
printf '#!/usr/bin/env bash\necho 7\n' > IronPetHost.exe
IRONPET_SCHEMA= run 2> log
echo "ok   fails when IRONPET_SCHEMA is non-numeric or not the host's, or the host has no number; unset is the host's"

# The phone front is part of the zip, so a run without it stops. The launcher only starts the app.
if (FRONT_EXE= run) 2> log; then echo "FAIL: a zip without ironpet-front.exe was staged" >&2; exit 1; fi
run 2> log
test -f stage/ironpet-front.exe
echo "ok   stages ironpet-front.exe and needs it"
# The speech helper is part of the zip too: without it a Windows server has no speech of its own.
if (SPEECH_EXE= run) 2> log; then echo "FAIL: a zip without ironpet-speech.exe was staged" >&2; exit 1; fi
run 2> log
test -f stage/ironpet-speech.exe
echo "ok   stages ironpet-speech.exe and needs it"
# The status hook is part of the zip too: without it the host installs no agent hooks.
if (HOOK_EXE= run) 2> log; then echo "FAIL: a zip without ironpet-hook.exe was staged" >&2; exit 1; fi
run 2> log
test -f stage/ironpet-hook.exe
echo "ok   stages ironpet-hook.exe and needs it"
if grep -v '^#' stage/IronPet.ps1 | grep -q 'IronPetHost\|Get-Process'; then echo "FAIL: the launcher starts the host" >&2; exit 1; fi
echo "ok   the launcher only starts the app"

# The release version: the zip carries IronPetHost.version, and ironpet.exe has to have been built with that version.
printf '#!/usr/bin/env bash\n[ "$1" = --version ] && echo "${FAKE_APP_VERSION-dev}"\n' > ironpet.exe; chmod +x ironpet.exe
FAKE_APP_VERSION=0.1.16 IRONPET_VERSION=0.1.16 run 2> log || { cat log >&2; exit 1; }
[ "$(cat stage/IronPetHost.version)" = 0.1.16 ] || { echo "FAIL: IronPetHost.version is '$(cat stage/IronPetHost.version)'" >&2; exit 1; }
echo "ok   writes the release version to IronPetHost.version"
if FAKE_APP_VERSION=0.1.15 IRONPET_VERSION=0.1.16 run 2> log; then echo "FAIL: an app of another version was staged" >&2; exit 1; fi
grep -q "built as '0.1.15' but the package is '0.1.16'" log
if FAKE_APP_VERSION=dev IRONPET_VERSION=0.1.16 run 2> log; then echo "FAIL: a dev app was staged for a release" >&2; exit 1; fi
echo "ok   fails when ironpet.exe --version is not the package version"
FAKE_APP_VERSION=dev run 2> log
[ ! -e stage/IronPetHost.version ] || { echo "FAIL: a build with no IRONPET_VERSION has a version file" >&2; exit 1; }
echo "ok   a build with no IRONPET_VERSION has no version file"
