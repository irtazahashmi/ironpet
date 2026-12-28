#!/usr/bin/env bash
# Checks package.sh's DLL walk with a fake objdump and fake files, because the real one needs a Windows build.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir swift vcpkg sys pets acp
echo host > IronPetHost.exe; echo app > ironpet.exe
for f in swift/swiftCore.dll swift/Foundation.dll swift/BlocksRuntime.dll vcpkg/sqlite3.dll sys/KERNEL32.dll sys/VCRUNTIME140.dll sys/msvcp140.dll sys/ucrtbase.dll; do echo x > "$f"; done
echo png > pets/ghost.png
for a in claude codex pi; do echo "export {}" > "acp/$a.mjs"; done

# What the fake `objdump -p <file>` prints, by file name.
cat > objdump <<'SH'
#!/usr/bin/env bash
case "$(basename "$2")" in
  IronPetHost.exe) printf '\tDLL Name: Foundation.dll\r\n\tDLL Name: sqlite3.dll\r\n\tDLL Name: KERNEL32.dll\r\n\tDLL Name: api-ms-win-crt-runtime-l1-1-0.dll\r\n' ;;
  ironpet.exe) printf '\tDLL Name: VCRUNTIME140.dll\n\tDLL Name: ucrtbase.dll\n\tDLL Name: KERNEL32.dll\n' ;;
  Foundation.dll) printf '\tDLL Name: swiftCore.dll\n\tDLL Name: BlocksRuntime.dll\n\tDLL Name: msvcp140.dll\n' ;;
  swiftCore.dll) printf '\tDLL Name: VCRUNTIME140.dll\n\tDLL Name: Foundation.dll\n' ;;
  *) ;;
esac
SH
chmod +x objdump

run() { HOST_EXE=IronPetHost.exe DESKTOP_EXE=ironpet.exe PETS_DIR=pets ACP_DIR="${ACP_DIR_FOR_TEST:-acp}" DLL_DIRS="$work/swift:$work/vcpkg" SYSTEM_DIR="$work/sys" OBJDUMP="$work/objdump" bash "$here/package.sh" stage; }
run 2> log
want="BlocksRuntime.dll Foundation.dll IronPet.cmd IronPet.ps1 IronPetHost.exe README.txt VCRUNTIME140.dll acp/claude.mjs acp/codex.mjs acp/pi.mjs ironpet.exe msvcp140.dll pets/ghost.png sqlite3.dll swiftCore.dll"
got=$(cd stage && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
if [ "$got" != "$want" ]; then echo "FAIL: staged [$got], want [$want]" >&2; exit 1; fi
echo "ok   stages the executables, their DLL tree, the C++ runtime, the pets and the launcher"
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
echo app > ironpet.exe
run 2> log
echo "ok   refuses a build with the e2e-hooks feature"

# With the phone front given, it is staged next to the app. The launcher only starts the app.
echo front > ironpet-front.exe
FRONT_EXE=ironpet-front.exe run 2> log
test -f stage/ironpet-front.exe
echo "ok   stages ironpet-front.exe when it is given"
if grep -v '^#' stage/IronPet.ps1 | grep -q 'IronPetHost\|Get-Process'; then echo "FAIL: the launcher starts the host" >&2; exit 1; fi
echo "ok   the launcher only starts the app"
