#!/usr/bin/env bash
# The job of linux-desktop.yml: the desktop shell (desktop/, GPUI) built and tested with cargo. Mirrors
# .github/workflows/linux-desktop.yml, see workflows.sha. Called as: linux_desktop.sh <checkout> <log folder> <commit>.
#
# CI runs on the ubuntu-24.04 runner VM. Here it runs in ubuntu:24.04 with the same apt packages and rustup, in a container that copies
# GitHub's layout (see lib.sh). The image is built once, so the install step does not download the packages again. The cargo build
# output and the crate downloads are docker volumes.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
if ! lc_docker_ready; then lc_not_run linux-desktop "$2" "docker is not reachable"; exit 0; fi
lc_init linux-desktop "$1" "$2" "$3"

IMAGE=ironpet-local-ci/desktop:ubuntu-24.04
if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
  lc_sh "Build the image (ubuntu:24.04, the apt packages of CI and rustup)" "$LC_CHECKOUT" "
    docker build -t $IMAGE - <<'DOCKERFILE'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git \\
    build-essential pkg-config cmake clang libclang-dev \\
    libasound2-dev libfontconfig-dev libfreetype-dev \\
    libxkbcommon-dev libxkbcommon-x11-dev libwayland-dev \\
    libx11-dev libx11-xcb-dev libxcb1-dev libxcb-xkb-dev \\
    libvulkan-dev libssl-dev libdbus-1-dev libzstd-dev \\
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
ENV PATH=/root/.cargo/bin:\$PATH
DOCKERFILE
  " || { lc_finish failed "cannot build the image"; exit 0; }
fi

C=$(lc_container_name desktop)
lc_container_start "$C" "$IMAGE" -v ironpet-local-ci-desktop-target:"$LC_WORKDIR/desktop/target" \
  -v ironpet-local-ci-cargo-registry:/root/.cargo/registry -v ironpet-local-ci-cargo-git:/root/.cargo/git ||
  { lc_finish failed "cannot start the container"; exit 0; }
lc_info "image" "$IMAGE $(docker image inspect --format '{{.Id}}' "$IMAGE")"
lc_info "rustc" "$(docker exec "$C" rustc --version 2>&1 | head -1)"
lc_info "architecture" "$(docker exec "$C" uname -m)"
lc_info "pid 1" "$(docker exec "$C" cat /proc/1/comm)"

lc_skip_step "Install system packages" "already in the image"
# The cache step of CI keeps ~/.cargo/registry, ~/.cargo/git and desktop/target. The docker volumes do the same.

build_ok=true
lc_exec "Build the desktop shell" "$C" "$LC_WORKDIR/desktop" 'cargo build -p ironpet-desktop --locked' 3600 || build_ok=false

if [ "$build_ok" = true ]; then
  lc_exec "Test the desktop shell" "$C" "$LC_WORKDIR/desktop" 'cargo test --workspace --locked' 3600
  lc_failing_from_log "$LC_LAST_LOG"
else
  lc_skip_step "Test the desktop shell" "the build failed"
fi

lc_finish auto
