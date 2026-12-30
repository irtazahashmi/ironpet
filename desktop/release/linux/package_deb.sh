#!/usr/bin/env bash
# Builds the Debian package of the Linux desktop app. Usage: package_deb.sh <binary> <version> <out-dir>
#
# Environment: HOST_BINARY (IronPetHost), FRONT_BINARY (ironpet-front) and SPEECH_BINARY (ironpet-speech) are required. They are installed in /usr/lib/ironpet, where
# the app looks for them (shell-core/src/bundled_server.rs). IRONPET_SCHEMA is optional. When set, it has to be the schema
# of that IronPetHost (../check_schema.sh), the number the app was built with.
#
# ACP_DIR is required too: the folder with the built chat adapters claude.mjs, codex.mjs and pi.mjs (scripts/build_adapters.sh). They are
# installed in /usr/lib/ironpet/acp, beside IronPetHost, where the server looks (ACPRuntime.adapterFile). A missing or empty adapter
# stops the script before any other work.
#
# PETS_DIR is required too: the folder with the six bundled pet sheets ghost.png to cat.png (scripts/draw_pets.sh, which needs a Mac).
# They are installed in /usr/lib/ironpet/pets, beside IronPetHost, where HostPetAssets looks. A missing, empty or non-PNG sheet stops
# the script before any other work.
#
# Writes <out-dir>/IronPet-<version>-linux-<arch>.deb and the .deb.sha256 beside it, where <arch> is what `dpkg --print-architecture`
# says (amd64 on a release runner). The package has the binary, a desktop entry, the icons and the copyright file. The desktop
# entry's file id and its icon name are the app_id that the app's windows set ("ai.ironpet.desktop"), so GNOME matches a running
# window to the entry. Needs dpkg-dev (dpkg-deb, dpkg-shlibdeps).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
acp_dir="${ACP_DIR:?set ACP_DIR to the folder with claude.mjs, codex.mjs and pi.mjs (scripts/build_adapters.sh)}"
"$here/../check_acp_dir.sh" "$acp_dir"
pets_dir="${PETS_DIR:?set PETS_DIR to the folder with the six pet sheets (scripts/draw_pets.sh)}"
"$here/../check_pets_dir.sh" "$pets_dir"

binary="${1:?usage: package_deb.sh <binary> <version> <out-dir>}"
version="${2:?usage: package_deb.sh <binary> <version> <out-dir>}"
out="${3:?usage: package_deb.sh <binary> <version> <out-dir>}"
root="$(cd "$here/../../.." && pwd)"
app_id="ai.ironpet.desktop"

if ! [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.]+)?$ ]]; then
  echo "error: the version is not like 0.1.0 or 0.1.0-beta.1" >&2
  exit 1
fi
test -f "$binary" || { echo "error: $binary is not a file" >&2; exit 1; }
host="${HOST_BINARY:?set HOST_BINARY to the IronPetHost binary}"
front="${FRONT_BINARY:?set FRONT_BINARY to the ironpet-front binary}"
speech="${SPEECH_BINARY:?set SPEECH_BINARY to the ironpet-speech binary}"
# The app has to be the build of this version, and the server learns it from IronPetHost.version (it has no bundle).
"$here/../check_version.sh" "$binary" "$version"
test -f "$host" || { echo "error: $host is not a file" >&2; exit 1; }
test -f "$front" || { echo "error: $front is not a file" >&2; exit 1; }
test -f "$speech" || { echo "error: $speech is not a file" >&2; exit 1; }
"$here/../check_schema.sh" "$host" >&2

# The test-only e2e-hooks build can switch "Commands and files" on and read its log, so it never ships. Its script driver reads
# IRONPET_E2E_SCRIPT, a name that is in the binary only when the feature is on.
# desktop-update.yml packages such a build on purpose (ALLOW_E2E_HOOKS=1) to install it in a throwaway container. Its file never leaves the job.
if [ "${ALLOW_E2E_HOOKS:-}" != 1 ] && grep -aq IRONPET_E2E_SCRIPT "$binary"; then
  echo "error: $binary was built with the e2e-hooks feature, which a release must not have" >&2
  exit 1
fi

arch="$(dpkg --print-architecture)"
# A "-" in a Debian version starts the package revision, so 0.1.0-beta.1 becomes 0.1.0~beta.1, which also sorts before 0.1.0.
deb_version="${version//-/~}"
name="IronPet-$version-linux-$arch.deb"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
mkdir -p "$stage/DEBIAN" "$stage/usr/bin" "$stage/usr/lib/ironpet" "$stage/usr/share/applications" "$stage/usr/share/doc/ironpet"
install -m 0755 "$binary" "$stage/usr/bin/ironpet"
install -m 0755 "$host" "$stage/usr/lib/ironpet/IronPetHost"
# A release build of the server carries about 120 MB of symbols and debug sections that a user never needs.
strip --strip-unneeded "$stage/usr/lib/ironpet/IronPetHost"
printf '%s\n' "$version" > "$stage/usr/lib/ironpet/IronPetHost.version"
chmod 0644 "$stage/usr/lib/ironpet/IronPetHost.version"
install -m 0755 "$front" "$stage/usr/lib/ironpet/ironpet-front"
# The root helper the app runs through pkexec to install an update (see install-update). Root-owned, mode 0755.
install -m 0755 "$here/install-update" "$stage/usr/lib/ironpet/install-update"
# The server looks for the speech helper beside its own executable. It keeps its symbols, so check_deb.sh can name the functions that
# use AVX-512.
install -m 0755 "$speech" "$stage/usr/lib/ironpet/ironpet-speech"
mkdir -p "$stage/usr/lib/ironpet/acp"
for adapter in claude codex pi; do
  install -m 0644 "$acp_dir/$adapter.mjs" "$stage/usr/lib/ironpet/acp/$adapter.mjs"
done
mkdir -p "$stage/usr/lib/ironpet/pets"
for pet in ghost mochi hamster panda bunny cat; do
  install -m 0644 "$pets_dir/$pet.png" "$stage/usr/lib/ironpet/pets/$pet.png"
done
install -m 0644 "$here/$app_id.desktop" "$stage/usr/share/applications/$app_id.desktop"
for size in 48 128 256 512; do
  dir="$stage/usr/share/icons/hicolor/${size}x${size}/apps"
  mkdir -p "$dir"
  install -m 0644 "$here/icons/$size.png" "$dir/$app_id.png"
done
install -m 0644 "$root/LICENSE" "$stage/usr/share/doc/ironpet/copyright"
# The icons are Lucide's, and its ISC licence has to ship with them.
install -m 0644 "$here/../../app/assets/LICENSE-lucide.txt" "$stage/usr/share/doc/ironpet/LICENSE-lucide.txt"

# The libraries the binary links, from dpkg-shlibdeps. It reads debian/control of the folder it runs in, so it gets a minimal one.
mkdir -p "$work/shlibs/debian"
printf 'Source: ironpet\n\nPackage: ironpet\nArchitecture: any\n' > "$work/shlibs/debian/control"
(cd "$work/shlibs" && dpkg-shlibdeps -O -e"$stage/usr/bin/ironpet" -e"$stage/usr/lib/ironpet/IronPetHost" -e"$stage/usr/lib/ironpet/ironpet-front" -e"$stage/usr/lib/ironpet/ironpet-speech" 2> "$work/shlibdeps.log" > "$work/shlibdeps.out") || {
  cat "$work/shlibdeps.log" >&2
  echo "error: dpkg-shlibdeps failed" >&2
  exit 1
}
cat "$work/shlibdeps.log" >&2
shlibs="$(sed -n 's/^shlibs:Depends=//p' "$work/shlibdeps.out")"
test -n "$shlibs" || { echo "error: dpkg-shlibdeps found no libraries" >&2; exit 1; }

# Libraries the app opens at run time with dlopen, which dpkg-shlibdeps cannot see (found in /proc/<pid>/maps of the running app with its window open, under Xvfb in a clean ubuntu:24.04):
#   libvulkan1, mesa-vulkan-drivers  GPUI draws with Vulkan: the loader, and a driver (lavapipe, or the GPU's own) that the loader finds
#   libwayland-client0               the Wayland session
#   libxkbcommon0, libxkbcommon-x11-0  keyboard handling on Wayland and on X11
#   libx11-xcb1, libxcb1             the X11 session
#   libfreetype6                     fonts
#   libasound2t64                    the microphone (cpal)
dlopen_deps=""
for dep in libvulkan1 mesa-vulkan-drivers libwayland-client0 libxkbcommon0 libxkbcommon-x11-0 libx11-xcb1 libxcb1 libfreetype6 libasound2t64; do
  # Leave out a library that dpkg-shlibdeps already lists.
  if ! grep -qE "(^|, )$dep( |,|\$)" <<< "$shlibs"; then dlopen_deps="$dlopen_deps, $dep"; fi
done

size_kib="$(du -sk "$stage/usr" | cut -f1)"
cat > "$stage/DEBIAN/control" <<CONTROL
Package: ironpet
Version: $deb_version
Architecture: $arch
Maintainer: ironpet project <https://github.com/irtazahashmi/ironpet>
Installed-Size: $size_kib
Depends: $shlibs$dlopen_deps
Recommends: xdotool, gnome-shell-extension-appindicator, gnome-keyring
Section: utils
Priority: optional
Homepage: https://ironpet.ai
Description: Desktop pet that watches coding agents and chats with them
 IronPet shows a pet on the desktop. This package is the desktop app and the
 ironpet server it starts (IronPetHost) with the front that serves the phone.
CONTROL

mkdir -p "$out"
dpkg-deb --root-owner-group --build "$stage" "$out/$name" >&2
(cd "$out" && sha256sum "$name" > "$name.sha256")
echo "$out/$name"
