#!/usr/bin/env bash
# Tests the version rule of the Linux build: build_app.sh gives cargo IRONPET_VERSION, and check_version.sh (which package_deb.sh runs
# on the app) stops when the app was built for another version. Uses a stubbed cargo and a fake IronPetHost.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
printf '#!/usr/bin/env bash\n[ "$1" = --schema-version ] && echo 7\n' > IronPetHost; chmod +x IronPetHost
printf '#!/usr/bin/env bash\necho "cargo IRONPET_VERSION=${IRONPET_VERSION:-unset}" > "$STUB_LOG"\n' > cargo; chmod +x cargo

STUB_LOG="$work/log" CARGO="$work/cargo" IRONPET_VERSION=0.1.16 "$here/build_app.sh" "$work/IronPetHost"
[ "$(cat log)" = "cargo IRONPET_VERSION=0.1.16" ] || { echo "FAIL: cargo got '$(cat log)'" >&2; exit 1; }
echo "ok   cargo build runs with IRONPET_VERSION equal to the package version"

app() { printf '#!/usr/bin/env bash\n[ "$1" = --version ] && echo "%s"\n' "$1" > app; chmod +x app; }
app 0.1.16
"$here/../check_version.sh" ./app 0.1.16
echo "ok   an app of the package version passes"
for built in 0.1.15 dev; do
  app "$built"
  if "$here/../check_version.sh" ./app 0.1.16 2> err; then echo "FAIL: an app built as $built passed" >&2; exit 1; fi
  grep -q "built as '$built' but the package is '0.1.16'" err
done
echo "ok   an app built for another version, or for none, fails"
