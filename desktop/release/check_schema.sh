#!/usr/bin/env bash
# The schema rule of the Linux and Windows builds. Usage: check_schema.sh <IronPetHost>
#
# The desktop app reads IRONPET_SCHEMA at build time (BUNDLED_SCHEMA in shell-core/src/bundled_server.rs) and compares it with the
# schema of a database it finds. The number has to be the one of the IronPetHost that ships beside the app.
# Prints that number on stdout, so a build does `export IRONPET_SCHEMA="$(check_schema.sh <IronPetHost>)"`.
#   IRONPET_SCHEMA unset or empty: the number is what `IronPetHost --schema-version` prints.
#   IRONPET_SCHEMA set: it has to be the same number.
# Stops with a one-line reason (exit 1, nothing on stdout) when `--schema-version` fails or prints no positive integer, when a set
# IRONPET_SCHEMA is not a positive integer, or when it differs from the host's number. `--print` before the host is accepted and
# changes nothing.
set -euo pipefail

if [ "${1:-}" = "--print" ]; then shift; fi
host="${1:?usage: check_schema.sh <IronPetHost>}"

case "$host" in */*) ;; *) host="./$host" ;; esac
test -x "$host" || { echo "error: $host is not an executable file" >&2; exit 1; }
# The host's own error goes to stderr, so a loader error or a crash shows up in the build log.
bundled="$("$host" --schema-version)" || { echo "error: $host --schema-version failed" >&2; exit 1; }
bundled="$(printf '%s' "$bundled" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
if ! [[ $bundled =~ ^[1-9][0-9]*$ ]]; then
  echo "error: $host --schema-version printed '$bundled', not a positive integer" >&2
  exit 1
fi
if [ -n "${IRONPET_SCHEMA:-}" ]; then
  if ! [[ $IRONPET_SCHEMA =~ ^[1-9][0-9]*$ ]]; then
    echo "error: IRONPET_SCHEMA is '$IRONPET_SCHEMA', not a positive integer" >&2
    exit 1
  fi
  if [ "$IRONPET_SCHEMA" != "$bundled" ]; then
    echo "error: IRONPET_SCHEMA is $IRONPET_SCHEMA but the bundled server's schema is $bundled" >&2
    exit 1
  fi
fi
echo "$bundled"
