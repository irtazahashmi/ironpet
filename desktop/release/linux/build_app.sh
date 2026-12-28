#!/usr/bin/env bash
# Builds the Linux desktop app and the phone front: `cargo build --release -p ironpet-desktop -p ironpet-front --locked` in desktop/.
# Usage: build_app.sh <IronPetHost>
#
# IRONPET_SCHEMA is the schema of that IronPetHost: unset, it is taken from `IronPetHost --schema-version`; set, it has to be that
# number (check_schema.sh). Otherwise the script stops before cargo runs. CARGO names another cargo, which the test uses.
set -euo pipefail

host="${1:?usage: build_app.sh <IronPetHost>}"
here="$(cd "$(dirname "$0")" && pwd)"
IRONPET_SCHEMA="$("$here/../check_schema.sh" "$host")"
export IRONPET_SCHEMA
cd "$here/../.."
exec "${CARGO:-cargo}" build --release -p ironpet-desktop -p ironpet-front --locked
