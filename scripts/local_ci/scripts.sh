#!/usr/bin/env bash
# The "scripts" job of ci.yml: script syntax only. The driver skips it when the mac part runs, whose "Check scripts" step covers it.
# Called as: scripts.sh <checkout> <log folder> <commit>.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
lc_init scripts "$1" "$2" "$3"

lc_sh "Check scripts" "$LC_CHECKOUT" '
  for script in scripts/*.sh; do bash -n "$script"; done
  python3 -m py_compile scripts/e2e.py scripts/gen_agent_catalog.py scripts/ios_revoke_certificates.py scripts/power_bench.py
  for t in scripts/test_local_ci*.sh; do "$t" || exit 1; done
'

lc_finish auto
