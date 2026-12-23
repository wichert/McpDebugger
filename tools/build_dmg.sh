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
app="build/Build/Products/Release/MCP Debugger.app"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
# The newest published release. Drafts do not count.
feed="${UPDATE_FEED_URL:-https://github.com/wichert/McpDebugger/releases/latest/download/appcast.xml}"

# Notarization needs the hardened runtime, a timestamp, and no get-task-allow entitlement.
xcodebuild -scheme McpDebugger -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build \
    ARCHS="arm64 x86_64" \
    CURRENT_PROJECT_VERSION="$build_number" \
    CODE_SIGN_IDENTITY="$identity" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS=--timestamp \
    UPDATE_FEED_URL="$feed" \
    clean build

# Without this key the app can not check updates, and never installs one.
if [ -z "$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist")" ]; then
    echo "UPDATE_PUBLIC_KEY is not set in project.yml. See CONTRIBUTING.md." >&2
    exit 1
fi

# Xcode only signs the framework itself, not the programs in it. Signing those changes the framework, and that changes
# the app, so sign from the inside out.
sign=(codesign --force --sign "$identity" --timestamp --options runtime)
"${sign[@]}" "$sparkle/Versions/B/XPCServices/Installer.xpc"
"${sign[@]}" --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
"${sign[@]}" "$sparkle/Versions/B/Autoupdate"
"${sign[@]}" "$sparkle/Versions/B/Updater.app"
"${sign[@]}" "$sparkle"
"${sign[@]}" "$app"
codesign --verify --deep --strict "$app"

version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
dmg="build/McpDebugger-$version.dmg"
contents="$(mktemp -d)"
trap 'rm -rf "$contents"' EXIT
chmod 755 "$contents"
ditto "$app" "$contents/MCP Debugger.app"
ln -s /Applications "$contents/Applications"
# How Finder shows the window. See tools/dmg/make_layout.py, which depends on the file names and the volume name.
cp tools/dmg/background.tiff "$contents/.background.tiff"
cp tools/dmg/DS_Store "$contents/.DS_Store"
hdiutil create -volname "MCP Debugger" -srcfolder "$contents" -fs HFS+ -format UDZO -ov "$dmg"
codesign --sign "$identity" --timestamp "$dmg"
echo "Created $dmg"
