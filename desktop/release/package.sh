#!/usr/bin/env bash
# Stages the Windows release folder: the executables, the DLLs they load that Windows does not ship, the pet sheets and the
# launcher. The workflow zips the folder. Usage: package.sh <stage-dir>
#
# Environment:
#   HOST_EXE     IronPetHost.exe
#   DESKTOP_EXE  ironpet.exe
#   FRONT_EXE    ironpet-front.exe, the phone front the app starts
#   SPEECH_EXE   ironpet-speech.exe, the helper the server runs for speech on its own computer. It sits beside IronPetHost.exe.
#   HOOK_EXE     ironpet-hook.exe, the status hook the coding agents run on a Windows server. The host copies it from beside IronPetHost.exe
#                to %LOCALAPPDATA%\IronPet\bin when it installs the agents' hooks, so a zip without it shows no agent sessions.
#   IRONPET_VERSION the release version ironpet.exe was built with, and IRONPET_BUILD its build number if any. Optional. When set,
#                   `DESKTOP_EXE --version` has to print it, and it is written to <stage>/IronPetHost.version for the server.
#   IRONPET_SCHEMA  the schema ironpet.exe was built for. Optional. When set it has to be what `HOST_EXE --schema-version`
#                prints. The script stops (check_schema.sh) when that fails or prints no positive integer, or when it differs.
#   PETS_DIR     folder of pet sprite sheets (ghost.png, ...), copied to <stage>/pets, which the host reads beside its executable
#   ACP_DIR      folder with the built chat adapters claude.mjs, codex.mjs and pi.mjs (sidecar/out), copied to <stage>/acp, which the
#                host reads beside its executable (ACPRuntime.adapterFile). A missing or empty adapter stops the script, because chat
#                with a real agent cannot start without it.
#   DLL_DIRS     folders to search for DLLs, separated by ":", first match wins (Swift runtime, SDK, vcpkg)
#   SYSTEM_DIR   Windows' System32 folder. A DLL found there and not in DLL_DIRS is Windows' own and stays out, except the
#                Visual C++ runtime (vcruntime*, msvcp*, concrt*), which a clean machine may lack and which is copied.
#   ALLOW_E2E_HOOKS 1 lets a build with the e2e-hooks feature be staged. Only the update check of desktop-update.yml sets it.
#   OBJDUMP      a tool that prints "DLL Name: x.dll" lines for `-p file` (llvm-objdump from the Swift toolchain)
# A DLL that is in neither DLL_DIRS nor SYSTEM_DIR stops the script, because the app would not start without it.
set -euo pipefail

stage="${1:?usage: package.sh <stage-dir>}"
: "${HOST_EXE:?}" "${DESKTOP_EXE:?}" "${FRONT_EXE:?}" "${SPEECH_EXE:?}" "${HOOK_EXE:?}" "${PETS_DIR:?}" "${ACP_DIR:?}" "${DLL_DIRS:?}" "${SYSTEM_DIR:?}"
OBJDUMP="${OBJDUMP:-llvm-objdump}"
here="$(cd "$(dirname "$0")" && pwd)"

"$here/check_schema.sh" "$HOST_EXE" >&2
# The release version (the tag or the VERSION file). The app has to have been built with it, and the server reads it from the
# IronPetHost.version file next to it. Unset, the zip is a developer build and has no such file.
if [ -n "${IRONPET_VERSION:-}" ]; then
  version_line="$IRONPET_VERSION${IRONPET_BUILD:+"+$IRONPET_BUILD"}"
  "$here/check_version.sh" "$DESKTOP_EXE" "$version_line"
fi
for adapter in claude codex pi; do
  if [ ! -s "$ACP_DIR/$adapter.mjs" ]; then
    echo "error: $ACP_DIR/$adapter.mjs is missing or empty; build the adapters first (cd sidecar && npm ci && bun build)" >&2
    exit 1
  fi
done

# The test-only e2e-hooks build can switch "Commands and files" on and read its log, so it never ships. Its script driver reads
# IRONPET_E2E_SCRIPT, a name that is in the binary only when the feature is on.
# desktop-update.yml stages such a build on purpose (ALLOW_E2E_HOOKS=1) to update it on a runner. Its zip never leaves the job.
if [ "${ALLOW_E2E_HOOKS:-}" != 1 ] && grep -aq IRONPET_E2E_SCRIPT "$DESKTOP_EXE"; then
  echo "error: $DESKTOP_EXE was built with the e2e-hooks feature, which a release must not have" >&2
  exit 1
fi

rm -rf "$stage"
mkdir -p "$stage/pets" "$stage/acp"
cp "$HOST_EXE" "$stage/IronPetHost.exe"
if [ -n "${IRONPET_VERSION:-}" ]; then printf '%s\n' "$version_line" > "$stage/IronPetHost.version"; fi
cp "$DESKTOP_EXE" "$stage/ironpet.exe"
cp "$FRONT_EXE" "$stage/ironpet-front.exe"
cp "$SPEECH_EXE" "$stage/ironpet-speech.exe"
cp "$HOOK_EXE" "$stage/ironpet-hook.exe"
cp "$PETS_DIR"/*.png "$stage/pets/"
cp "$ACP_DIR/claude.mjs" "$ACP_DIR/codex.mjs" "$ACP_DIR/pi.mjs" "$stage/acp/"
cp "$here/IronPet.cmd" "$here/IronPet.ps1" "$here/README.txt" "$stage/"
# The icons of the app are Lucide's. Its ISC licence has to ship with them, next to ironpet.exe.
cp "$here/../app/assets/LICENSE-lucide.txt" "$stage/LICENSE-lucide.txt"

# Case-insensitive lookup of one file name in a ":"-separated list of folders. Prints the path, or nothing.
find_dll() {
  local name="$1" list="$2" dir hit
  local IFS=:
  for dir in $list; do
    [ -d "$dir" ] || continue
    hit=$(find "$dir" -maxdepth 1 -iname "$name" -print -quit 2>/dev/null || true)
    if [ -n "$hit" ]; then echo "$hit"; return 0; fi
  done
}

queue=("$stage/IronPetHost.exe" "$stage/ironpet.exe" "$stage/ironpet-front.exe" "$stage/ironpet-speech.exe" "$stage/ironpet-hook.exe")
missing=()
i=0
while [ "$i" -lt "${#queue[@]}" ]; do
  file="${queue[$i]}"
  i=$((i + 1))
  while IFS= read -r dll; do
    [ -n "$dll" ] || continue
    lower=$(echo "$dll" | tr '[:upper:]' '[:lower:]')
    case "$lower" in api-ms-win-*|ext-ms-win-*) continue ;; esac # Windows' API sets
    if [ -n "$(find_dll "$dll" "$stage")" ]; then continue; fi    # already staged
    found=$(find_dll "$dll" "$DLL_DIRS")
    if [ -z "$found" ]; then
      sys=$(find_dll "$dll" "$SYSTEM_DIR")
      case "$lower" in
        vcruntime*|msvcp*|concrt*) found="$sys" ;;
      esac
      if [ -z "$found" ]; then
        if [ -z "$sys" ]; then missing+=("$dll (needed by $(basename "$file"))"); fi
        continue
      fi
    fi
    cp "$found" "$stage/$(basename "$found")"
    queue+=("$stage/$(basename "$found")")
    echo "added $(basename "$found")" >&2
  done < <("$OBJDUMP" -p "$file" | sed -n 's/^.*DLL Name: *//p' | tr -d '\r')
done

if [ "${#missing[@]}" -gt 0 ]; then
  printf 'error: no copy of %s\n' "${missing[@]}" >&2
  exit 1
fi
echo "staged $(find "$stage" -type f | wc -l | tr -d ' ') files in $stage" >&2
