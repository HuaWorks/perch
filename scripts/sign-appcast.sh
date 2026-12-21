#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/build-env.sh

: "${SPARKLE_PRIVATE_KEY:?Missing Sparkle signing key}"
: "${PERCH_SPARKLE_DIR:?Missing Sparkle tools}"
: "${PERCH_VERSION:?Missing release version}"
key=$SPARKLE_PRIVATE_KEY
unset SPARKLE_PRIVATE_KEY
archive="Perch-$PERCH_VERSION.dmg"
url="https://github.com/HuaWorks/perch/releases/download/v$PERCH_VERSION/$archive"
printf '%s' "$key" | "$PERCH_SPARKLE_DIR/bin/generate_appcast" --ed-key-file - \
    --download-url-prefix "${url%/*}/" --maximum-deltas 0 build/release
signature=$(python3 - "$url" "$PERCH_VERSION" <<'PYTHON'
import sys
import xml.etree.ElementTree as ET

url, version = sys.argv[1:]
namespace = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
items = ET.parse("build/release/appcast.xml").findall("channel/item")
if len(items) != 1:
    sys.exit("Expected one appcast update")
item = items[0]
enclosure = item.find("enclosure")
if (enclosure is None or enclosure.get("url") != url or
        item.findtext("sparkle:version", namespaces=namespace) != version):
    sys.exit("Appcast enclosure or version does not match the release")
signature = enclosure.get(f"{{{namespace['sparkle']}}}edSignature")
if not signature:
    sys.exit("Missing update signature; check that the Sparkle keys match")
print(signature)
PYTHON
)
printf '%s' "$key" | "$PERCH_SPARKLE_DIR/bin/sign_update" --verify --ed-key-file - \
    "build/release/$archive" "$signature"
printf '%s' "$key" | "$PERCH_SPARKLE_DIR/bin/sign_update" --verify --ed-key-file - \
    build/release/appcast.xml
