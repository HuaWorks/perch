#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/build-env.sh

: "${MACOS_CERTIFICATE_BASE64:?Missing signing certificate}"
: "${MACOS_CERTIFICATE_PASSWORD:?Missing certificate password}"
: "${APPLE_ID:?Missing Apple ID}"
: "${APPLE_TEAM_ID:?Missing Apple team ID}"
: "${APPLE_APP_SPECIFIC_PASSWORD:?Missing notarization password}"
: "${PERCH_VERSION:?Missing release version}"
: "${PERCH_SPARKLE_PUBLIC_KEY:?Missing Sparkle public key}"

umask 077
work=$(mktemp -d)
keychain="$work/signing.keychain-db"
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

password=$(openssl rand -hex 32)
printf '%s' "$MACOS_CERTIFICATE_BASE64" | base64 -D > "$work/signing.p12"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/signing.p12" -P "$MACOS_CERTIFICATE_PASSWORD" -f pkcs12 \
    -k "$keychain" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain"
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
rm "$work/signing.p12"
unset MACOS_CERTIFICATE_BASE64 MACOS_CERTIFICATE_PASSWORD

export PERCH_SIGNING_IDENTITY
PERCH_SIGNING_IDENTITY=$(security find-identity -v -p codesigning "$keychain" |
    awk -v team="($APPLE_TEAM_ID)" '/Developer ID Application:/ && index($0, team) {print $2; exit}')
: "${PERCH_SIGNING_IDENTITY:?No matching Developer ID Application identity}"

# The temporary signing keychain stays private; ship a bundle whose resources
# and executable are readable by every user of /Applications.
(umask 022; ./build.sh)
name="Perch-$PERCH_VERSION.dmg"
dmg="build/release/$name"
./scripts/package-dmg.sh "$dmg"
codesign --force --sign "$PERCH_SIGNING_IDENTITY" --timestamp "$dmg"
xcrun notarytool submit "$dmg" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" --wait --timeout 45m
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict "$dmg"
(cd build/release && shasum -a 256 "$name" > "$name.sha256")
