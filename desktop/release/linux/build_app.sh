#!/usr/bin/env bash
# Builds the Linux desktop app and the phone front: `cargo build --release -p ironpet-desktop -p ironpet-front --locked` in desktop/.
# Usage: build_app.sh <IronPetHost>
#
# IRONPET_SCHEMA has to be set to the schema of that IronPetHost (check_schema.sh --print <IronPetHost>). Otherwise the script stops
# before cargo runs. CARGO names another cargo, which the test uses.
set -euo pipefail

host="${1:?usage: build_app.sh <IronPetHost>}"
here="$(cd "$(dirname "$0")" && pwd)"
"$here/../check_schema.sh" "$host"
cd "$here/../.."
exec "${CARGO:-cargo}" build --release -p ironpet-desktop -p ironpet-front --locked
