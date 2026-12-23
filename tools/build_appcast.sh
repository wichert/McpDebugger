#!/bin/bash
# Makes build/appcast.xml, the feed that tells installed apps about a new version. Run this after build_dmg.sh, and after
# stapling the notarization ticket: that changes the dmg, and the feed has a signature of it.
#
# Usage: tools/build_appcast.sh <dmg> <URL of the folder with the dmg> < release-notes.md
#
# Set SPARKLE_PRIVATE_KEY to the private key for signing updates.
set -euo pipefail

dmg="$(realpath "$1")"
url="${2%/}/"
cd "$(dirname "$0")/.."
tools=build/SourcePackages/artifacts/sparkle/Sparkle/bin
: "${SPARKLE_PRIVATE_KEY:?is not set}"

updates="$(mktemp -d)"
trap 'rm -rf "$updates"' EXIT
cp "$dmg" "$updates"
cat > "$updates/$(basename "$dmg" .dmg).md"

rm -f build/appcast.xml
"$tools/generate_appcast" --ed-key-file - --download-url-prefix "$url" --embed-release-notes \
    --link https://github.com/wichert/McpDebugger -o "$updates/appcast.xml" "$updates" <<< "$SPARKLE_PRIVATE_KEY"

# A key that does not belong to the public key in the app only gives a warning.
if ! grep -q 'sparkle:edSignature=' "$updates/appcast.xml"; then
    echo "The update is not signed. Does SPARKLE_PRIVATE_KEY belong to UPDATE_PUBLIC_KEY in project.yml?" >&2
    exit 1
fi
mv "$updates/appcast.xml" build/appcast.xml
echo "Created build/appcast.xml"
