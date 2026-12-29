#!/usr/bin/env bash
# Tests sign_updates.sh with a throwaway key. Needs openssl 3 (Ed25519). The real sign_update and the Swift key tool are replaced by two
# small stand-ins built on openssl, which speak the same command line, so this checks the script's own work: the .sig files, the check
# of the key pair, the notice without a secret and the failure for a bad key. The signature itself is checked with openssl at the end,
# against the public key, the way the app checks it with ring.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/sign_updates.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

grep -Eq '^OpenSSL [3-9]' <<< "$(openssl version)" || { echo "skipped: this test needs OpenSSL 3 for Ed25519"; exit 0; }

# A throwaway key: a 32-byte seed in base64 (what generate_keys -x writes) and its public key in base64.
seed_hex="$(openssl rand -hex 32)"
seed_b64="$(printf '%s' "$seed_hex" | xxd -r -p | base64)"
# PKCS#8 for Ed25519 is a fixed 16-byte prefix and the seed.
printf '%s' "302e020100300506032b657004220420$seed_hex" | xxd -r -p > "$work/key.der"
openssl pkey -inform DER -in "$work/key.der" -out "$work/key.pem" 2> /dev/null
openssl pkey -in "$work/key.pem" -pubout -outform DER 2> /dev/null | tail -c 32 | base64 > "$work/public.b64"
public_b64="$(tr -d '\n' < "$work/public.b64")"

# The stand-in for sign_update: `--ed-key-file - -p FILE` prints the signature, `--ed-key-file - --verify FILE SIG` checks it.
cat > "$work/sign_update" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
read -r seed || true
hex="$(printf '%s' "$seed" | base64 -d | xxd -p -c 64)"
d="$(mktemp -d)"; trap 'rm -rf "$d"' EXIT
printf '%s' "302e020100300506032b657004220420$hex" | xxd -r -p > "$d/k.der"
openssl pkey -inform DER -in "$d/k.der" -out "$d/k.pem" 2> /dev/null
case "$*" in
  *"--verify"*)
    file="$4"; sig="$5"
    printf '%s' "$sig" | base64 -d > "$d/sig"
    openssl pkey -in "$d/k.pem" -pubout -out "$d/pub.pem" 2> /dev/null
    openssl pkeyutl -verify -pubin -inkey "$d/pub.pem" -rawin -in "$file" -sigfile "$d/sig" > /dev/null ;;
  *) openssl pkeyutl -sign -inkey "$d/k.pem" -rawin -in "${@: -1}" | base64 | tr -d '\n'; echo ;;
esac
STUB
chmod +x "$work/sign_update"
# The stand-in for the Swift tool: the public key of the private key on standard input.
cat > "$work/public_key" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
read -r seed || true
hex="$(printf '%s' "$seed" | base64 -d | xxd -p -c 64)"
printf '%s' "302e020100300506032b657004220420$hex" | xxd -r -p | openssl pkey -inform DER -pubout -outform DER 2> /dev/null | tail -c 32 | base64 | tr -d '\n'
echo
STUB
chmod +x "$work/public_key"

export SPARKLE_SIGN_UPDATE="$work/sign_update" SPARKLE_PUBLIC_KEY_TOOL="$work/public_key"
head -c 4096 /dev/urandom > "$work/IronPet-0.0.2-linux-amd64.deb"
head -c 2048 /dev/urandom > "$work/IronPet-0.0.2-windows-x64-unsigned.zip"
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. With the key: each file gets a .sig that verifies against the public key, and the key is not printed.
out="$(SPARKLE_ED_PRIVATE_KEY="$seed_b64" SPARKLE_PUBLIC_ED_KEY="$public_b64" "$script" "$work"/IronPet-0.0.2-linux-amd64.deb "$work"/IronPet-0.0.2-windows-x64-unsigned.zip 2>&1)"
echo "$out"
case "$out" in *"$seed_b64"*) fail "the private key was printed" ;; esac
openssl pkey -pubin -inform DER -in <(printf '%s' "302a300506032b6570032100" | xxd -r -p; base64 -d < "$work/public.b64") -out "$work/pub.pem" 2> /dev/null
for f in IronPet-0.0.2-linux-amd64.deb IronPet-0.0.2-windows-x64-unsigned.zip; do
  [ -s "$work/$f.sig" ] || fail "$f.sig was not written"
  [ "$(base64 -d < "$work/$f.sig" | wc -c | tr -d ' ')" = 64 ] || fail "$f.sig is not 64 bytes of signature"
  base64 -d < "$work/$f.sig" > "$work/sig.bin"
  openssl pkeyutl -verify -pubin -inkey "$work/pub.pem" -rawin -in "$work/$f" -sigfile "$work/sig.bin" > /dev/null || fail "$f.sig does not verify with the public key"
done
# A changed byte no longer verifies.
cp "$work/IronPet-0.0.2-linux-amd64.deb" "$work/changed.deb"; printf 'x' | dd of="$work/changed.deb" bs=1 seek=7 conv=notrunc 2> /dev/null
base64 -d < "$work/IronPet-0.0.2-linux-amd64.deb.sig" > "$work/sig.bin"
if openssl pkeyutl -verify -pubin -inkey "$work/pub.pem" -rawin -in "$work/changed.deb" -sigfile "$work/sig.bin" > /dev/null 2>&1; then fail "a changed file verified"; fi

# 2. Without the secret: a notice, exit 0, no .sig.
rm -f "$work"/*.sig
out="$(env -u SPARKLE_ED_PRIVATE_KEY SPARKLE_PUBLIC_ED_KEY="$public_b64" "$script" "$work/IronPet-0.0.2-linux-amd64.deb")"
case "$out" in *"::notice::"*) ;; *) fail "no notice without the secret: $out" ;; esac
ls "$work"/*.sig > /dev/null 2>&1 && fail "a .sig was written without the secret"

# 3. A key that is not the pair of the public key fails and writes nothing.
other_seed="$(openssl rand -base64 32)"
if SPARKLE_ED_PRIVATE_KEY="$other_seed" SPARKLE_PUBLIC_ED_KEY="$public_b64" "$script" "$work/IronPet-0.0.2-linux-amd64.deb" > "$work/out.txt" 2>&1; then fail "a key of another pair signed"; fi
grep -q "does not match" "$work/out.txt" || fail "no reason for the wrong pair: $(cat "$work/out.txt")"
case "$(cat "$work/out.txt")" in *"$other_seed"*) fail "the private key was printed" ;; esac
ls "$work"/*.sig > /dev/null 2>&1 && fail "a .sig was written for the wrong pair"

# 4. No public key, a missing file and a broken key fail.
if SPARKLE_ED_PRIVATE_KEY="$seed_b64" env -u SPARKLE_PUBLIC_ED_KEY "$script" "$work/IronPet-0.0.2-linux-amd64.deb" > /dev/null 2>&1; then fail "signed without a public key"; fi
if SPARKLE_ED_PRIVATE_KEY="$seed_b64" SPARKLE_PUBLIC_ED_KEY="$public_b64" "$script" "$work/missing.deb" > /dev/null 2>&1; then fail "signed a missing file"; fi
if SPARKLE_ED_PRIVATE_KEY="not a key" SPARKLE_PUBLIC_ED_KEY="$public_b64" "$script" "$work/IronPet-0.0.2-linux-amd64.deb" > /dev/null 2>&1; then fail "signed with a broken key"; fi

echo "test_sign_updates: all checks passed"
