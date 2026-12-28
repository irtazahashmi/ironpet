#!/usr/bin/env bash
# The schema rule of the Linux and Windows builds. Usage: check_schema.sh <IronPetHost>  or  check_schema.sh --print <IronPetHost>
#
# The desktop app reads IRONPET_SCHEMA at build time (BUNDLED_SCHEMA in shell-core/src/bundled_server.rs) and compares it with the
# schema of a database it finds. The number has to be the one of the IronPetHost that ships beside the app.
#   --print  prints `IronPetHost --schema-version`, for the step that exports IRONPET_SCHEMA before the app is built.
#   no flag  stops with a one-line reason when IRONPET_SCHEMA is unset, not a positive integer, or not the number the host prints.
set -euo pipefail

print_only=0
if [ "${1:-}" = "--print" ]; then print_only=1; shift; fi
host="${1:?usage: check_schema.sh [--print] <IronPetHost>}"

case "$host" in */*) ;; *) host="./$host" ;; esac
test -x "$host" || { echo "error: $host is not an executable file" >&2; exit 1; }
bundled="$("$host" --schema-version | tr -d '[:space:]')" || { echo "error: $host --schema-version failed" >&2; exit 1; }
if ! [[ $bundled =~ ^[1-9][0-9]*$ ]]; then
  echo "error: $host --schema-version printed '$bundled', not a positive integer" >&2
  exit 1
fi
if [ "$print_only" = 1 ]; then echo "$bundled"; exit 0; fi

if [ -z "${IRONPET_SCHEMA:-}" ]; then
  echo "error: IRONPET_SCHEMA is not set; the app cannot tell a newer database from its own (the bundled server's schema is $bundled)" >&2
  exit 1
fi
if ! [[ $IRONPET_SCHEMA =~ ^[1-9][0-9]*$ ]]; then
  echo "error: IRONPET_SCHEMA is '$IRONPET_SCHEMA', not a positive integer" >&2
  exit 1
fi
if [ "$IRONPET_SCHEMA" != "$bundled" ]; then
  echo "error: IRONPET_SCHEMA is $IRONPET_SCHEMA but the bundled server's schema is $bundled" >&2
  exit 1
fi
echo "schema $bundled"
