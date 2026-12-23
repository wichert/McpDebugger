#!/bin/bash
# Builds a signed release of the app and puts it in a dmg, ready to be notarized.
#
# Usage: tools/build_dmg.sh [build number]
#
# Set SIGN_IDENTITY to sign with another certificate than Simplon's.
set -euo pipefail

cd "$(dirname "$0")/.."
build_number="${1:-1}"
identity="${SIGN_IDENTITY:-Developer ID Application: Simplon B.V. (RW4C3Y8FJF)}"
app=build/Build/Products/Release/McpDebugger.app

# Notarization needs the hardened runtime, a timestamp, and no get-task-allow entitlement.
xcodebuild -scheme McpDebugger -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build \
    ARCHS="arm64 x86_64" \
    CURRENT_PROJECT_VERSION="$build_number" \
    CODE_SIGN_IDENTITY="$identity" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS=--timestamp \
    clean build
codesign --verify --deep --strict "$app"

version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
dmg="build/McpDebugger-$version.dmg"
contents="$(mktemp -d)"
trap 'rm -rf "$contents"' EXIT
chmod 755 "$contents"
ditto "$app" "$contents/McpDebugger.app"
ln -s /Applications "$contents/Applications"
hdiutil create -volname "MCP Debugger" -srcfolder "$contents" -fs HFS+ -format UDZO -ov "$dmg"
codesign --sign "$identity" --timestamp "$dmg"
echo "Created $dmg"
