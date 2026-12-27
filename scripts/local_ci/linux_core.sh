#!/usr/bin/env bash
# The "linux" job of ci.yml: IronPetCore on Linux in swift:6.1-noble. Mirrors .github/workflows/ci.yml, see workflows.sha.
# Called as: linux_core.sh <checkout> <log folder> <commit>.
#
# The container copies GitHub's layout (see lib.sh): tail -f /dev/null as PID 1, the checkout at /__w/ironpet/ironpet, root, and
# every step as docker exec. The build folder is a docker volume, so no Mac build folder leaks in. The image is swift:6.1-noble plus
# the apt line of CI's first step, built once, so the step does not download the packages again.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
if ! lc_docker_ready; then lc_not_run linux-core "$2" "docker is not reachable"; exit 0; fi
lc_init linux-core "$1" "$2" "$3"

IMAGE=ironpet-local-ci/swift:6.1-noble
if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
  lc_sh "Build the image (swift:6.1-noble and the apt line of CI)" "$LC_CHECKOUT" "
    printf 'FROM swift:6.1-noble\nRUN apt-get update && apt-get install -y libsqlite3-dev pkg-config unzip\n' | docker build -t $IMAGE -
  " || { lc_finish failed "cannot build the image"; exit 0; }
fi

C=$(lc_container_name core)
lc_container_start "$C" "$IMAGE" -v ironpet-local-ci-core-build:"$LC_WORKDIR/.build" ||
  { lc_finish failed "cannot start the container"; exit 0; }
lc_info "image" "$IMAGE $(docker image inspect --format '{{.Id}}' "$IMAGE")"
lc_info "swift" "$(docker exec "$C" swift --version 2>&1 | head -1)"
lc_info "architecture" "$(docker exec "$C" uname -m)"
lc_info "pid 1" "$(docker exec "$C" cat /proc/1/comm)"

lc_skip_step "Install SQLite headers and unzip" "already in the image"

build_ok=true
lc_exec "Build the core" "$C" "$LC_WORKDIR" 'swift build --target IronPetCore' 1800 || build_ok=false

# On Linux SwiftPM passes every test that matches --filter to the test binary as one argument. All
# IronPetCoreTests ids came to about 133 KB, over the kernel's 128 KB limit for a single argument
# (posix_spawn "Argument list too long"). Nine runs by the start of the class name keep each under 60 KB. The desktop
# classes are split by the letter after "Desktop" because they alone came to about 100 KB. The patterns cover every
# first character, so a new test class lands in one of them.
if [ "$build_ok" = true ]; then
  lc_exec "Core tests" "$C" "$LC_WORKDIR" 'for letters in '"'"'[A-Ca-c]'"'"' '"'"'Desktop[A-Ea-e]'"'"' '"'"'Desktop[F-Lf-l]'"'"' '"'"'Desktop[M-Sm-s]'"'"' '"'"'Desktop[T-Zt-z]'"'"' '"'"'D(?!esktop)'"'"' '"'"'[E-Le-l]'"'"' '"'"'[M-Rm-r]'"'"' '"'"'[^A-Ra-r]'"'"'; do
  swift test --filter "^IronPetCoreTests\\.${letters}"
done' 1800
  lc_failing_from_log "$LC_LAST_LOG"
else
  lc_skip_step "Core tests" "the build failed"
fi

lc_finish auto
