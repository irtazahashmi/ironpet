#!/usr/bin/env bash
# Builds the Linux desktop app and the phone front: `cargo build --release -p ironpet-desktop -p ironpet-front --locked` in desktop/.
# Usage: build_app.sh <IronPetHost>
#
# IRONPET_SCHEMA is the schema of that IronPetHost: unset, it is taken from `IronPetHost --schema-version`; set, it has to be that
# number (check_schema.sh). Otherwise the script stops before cargo runs. IRONPET_VERSION (the release version, from the tag or the
# VERSION file) is passed on to cargo, which records it as the app's version; package_deb.sh checks it against the package version.
# CARGO names another cargo, which the test uses. EXTRA_CARGO_ARGS adds arguments to the cargo command (desktop-update.yml passes
# --features ironpet-desktop/e2e-hooks), and is empty in a release.
set -euo pipefail

host="${1:?usage: build_app.sh <IronPetHost>}"
here="$(cd "$(dirname "$0")" && pwd)"
IRONPET_SCHEMA="$("$here/../check_schema.sh" "$host")"
export IRONPET_SCHEMA
[ -z "${IRONPET_VERSION:-}" ] || export IRONPET_VERSION
cd "$here/../.."
# shellcheck disable=SC2086
exec "${CARGO:-cargo}" build --release -p ironpet-desktop -p ironpet-front --locked ${EXTRA_CARGO_ARGS:-}
