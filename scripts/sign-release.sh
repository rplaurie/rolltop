#!/usr/bin/env bash
# On a fresh GitHub-hosted macOS runner, after the secret-free build and tests.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${VERSION:?}" "${DEVELOPER_ID_P12:?}" "${P12_PASSWORD:?}" \
  "${NOTARY_PRIVATE_KEY:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER:?}"

private="$(mktemp -d "$RUNNER_TEMP/rolltop-sign.XXXXXX")"
export ROLLTOP_KEYCHAIN="$private/signing.keychain-db"
export NOTARY_KEY="$private/notary.p8"
clean_up() {
  security delete-keychain "$ROLLTOP_KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$private"
}
trap clean_up EXIT
trap 'exit 1' HUP INT TERM

# Only the selected signing identity, never a whole login keychain.
printf '%s' "$DEVELOPER_ID_P12" | base64 -D > "$private/identity.p12"
printf '%s\n' "$NOTARY_PRIVATE_KEY" > "$NOTARY_KEY"
password="$P12_PASSWORD"
unset DEVELOPER_ID_P12 P12_PASSWORD NOTARY_PRIVATE_KEY

# Apple PKI's Developer ID G2 intermediate. Import it as a certificate, not a trust anchor.
curl -fsSL --retry 3 https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$private/G2.cer"
echo "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a  $private/G2.cer" |
  shasum -a 256 --check --status
unlock="$(openssl rand -hex 32)"
security create-keychain -p "$unlock" "$ROLLTOP_KEYCHAIN"
security set-keychain-settings -lut 7200 "$ROLLTOP_KEYCHAIN"
security unlock-keychain -p "$unlock" "$ROLLTOP_KEYCHAIN"
security list-keychains -d user -s "$ROLLTOP_KEYCHAIN"
security import "$private/G2.cer" -k "$ROLLTOP_KEYCHAIN"
security import "$private/identity.p12" -P "$password" -f pkcs12 -k "$ROLLTOP_KEYCHAIN" -T /usr/bin/codesign
rm "$private/identity.p12"
unset password
security set-key-partition-list -S apple-tool:,apple: -k "$unlock" "$ROLLTOP_KEYCHAIN" >/dev/null
unset unlock

# package-app checks the valid identity and team before signing and verifies each result.
scripts/package-app.sh --from-ci
codesign --display --extract-certificates="$private/chain-" build/Rolltop.app
cmp "$private/G2.cer" "$private/chain-1" || { echo "The app wasn't signed with the Developer ID G2 chain." >&2; exit 1; }
cd build
for file in "Rolltop-$VERSION.dmg" "Rolltop-$VERSION.zip"; do
  shasum -a 256 "$file" > "$file.sha256"
done
