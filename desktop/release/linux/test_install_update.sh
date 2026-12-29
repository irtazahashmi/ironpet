#!/usr/bin/env bash
# Tests install-update with stand-ins: the script is copied to a temp folder with /usr/bin/apt-get and /var/cache rewritten to a stub
# and a temp folder. Needs sha256sum (GNU coreutils), as the helper does.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v sha256sum > /dev/null || { echo "skipped: no sha256sum (GNU coreutils)"; exit 0; }

mkdir -p "$work/cache" "$work/user"
# apt-get stub: records its arguments and the content of the file it is given, and exits with $APT_EXIT.
cat > "$work/apt-get" <<'STUB'
#!/bin/sh
echo "$@" >> "$APT_LOG"
for last; do :; done
cat "$last" > "$APT_SEEN"
exit "${APT_EXIT:-0}"
STUB
chmod +x "$work/apt-get"
# The helper names its tools by absolute path (/usr/bin/cp and so on). On a host that keeps them elsewhere (a Mac), point each at the host's own.
tool_rules=()
for tool in rm mktemp chmod cp sha256sum; do
  [ -x "/usr/bin/$tool" ] || tool_rules+=(-e "s#/usr/bin/$tool #$(command -v "$tool") #")
done
sed -e "s#/usr/bin/apt-get#$work/apt-get#" -e "s#/var/cache/#$work/cache/#" ${tool_rules[@]+"${tool_rules[@]}"} "$here/install-update" > "$work/install-update"
chmod +x "$work/install-update"
export APT_LOG="$work/apt.log" APT_SEEN="$work/apt.seen"

deb="$work/user/IronPet-0.0.2-linux-amd64.deb"
printf 'the verified bytes' > "$deb"
hash="$(sha256sum "$deb" | cut -d ' ' -f 1)"
run() { : > "$APT_LOG"; : > "$APT_SEEN"; set +e; "$work/install-update" "$@" > "$work/out.txt" 2>&1; code=$?; set -e; }
nothing_left() { [ -z "$(ls -A "$work/cache")" ] || fail "$1: the temp folder is left: $(ls "$work/cache")"; }

# A matching hash installs the copy, not the original path.
run "$deb" "$hash"
[ "$code" = 0 ] || fail "a matching hash exited $code: $(cat "$work/out.txt")"
[ "$(wc -l < "$APT_LOG" | tr -d ' ')" = 1 ] || fail "apt-get did not run once"
grep -q "^install -y $work/cache/ironpet-update\..*/update.deb$" "$APT_LOG" || fail "apt-get did not get the copy: $(cat "$APT_LOG")"
grep -qF "$deb" "$APT_LOG" && fail "apt-get got the original path"
[ "$(cat "$APT_SEEN")" = "the verified bytes" ] || fail "the copy has other bytes"
nothing_left "install"

# The file changed after its hash was taken: exit 3, apt never runs.
printf 'swapped bytes' > "$deb"
run "$deb" "$hash"
[ "$code" = 3 ] || fail "a changed file exited $code, not 3"
[ ! -s "$APT_LOG" ] || fail "apt-get ran for a changed file"
grep -q "changed after its check" "$work/out.txt" || fail "no reason for exit 3"
nothing_left "changed"
printf 'the verified bytes' > "$deb"

# Bad arguments and a missing file exit 2 and run nothing.
for args in "" "$deb" "$deb $hash extra" "$deb abc" "$deb ${hash^^}" "$deb ${hash}0" "relative.deb $hash" "$work/user/file.txt $hash" "$work/user/missing.deb $hash"; do
  # shellcheck disable=SC2086
  run $args
  [ "$code" = 2 ] || fail "arguments '$args' exited $code, not 2"
  [ ! -s "$APT_LOG" ] || fail "apt-get ran for '$args'"
  nothing_left "arguments '$args'"
done

# apt's own code passes through, except 126 and 127, which become 1.
for apt in 100:100 126:1 127:1 1:1; do
  APT_EXIT="${apt%%:*}" run "$deb" "$hash"
  [ "$code" = "${apt##*:}" ] || fail "apt exit ${apt%%:*} gave $code, not ${apt##*:}"
  nothing_left "apt exit ${apt%%:*}"
done
# A missing tool (the shell's own 127) is reported as 1, and the temp folder is still removed.
sed -e "s#[^ (]*/sha256sum#$work/no-such-tool#" "$work/install-update" > "$work/install-update.broken"
chmod +x "$work/install-update.broken"
: > "$APT_LOG"; set +e; "$work/install-update.broken" "$deb" "$hash" > "$work/out.txt" 2>&1; code=$?; set -e
[ "$code" = 1 ] || fail "a missing tool exited $code, not 1"
[ ! -s "$APT_LOG" ] || fail "apt-get ran after a missing tool"
nothing_left "missing tool"
echo "test_install_update: all checks passed"
