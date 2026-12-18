#!/bin/bash
# Build and package the versioned macOS download archive.
set -euo pipefail
cd "$(dirname "$0")"

APP="Bionic Token Monitor.app"
./build.sh --no-open

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
ARCHIVE="Bionic-Token-Monitor-$VERSION.zip"

rm -f "$ARCHIVE" BionicTokenMonitor.zip
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
# Keep the old release asset name available for existing app versions whose
# updater still requests BionicTokenMonitor.zip.
cp "$ARCHIVE" BionicTokenMonitor.zip

echo "Created $ARCHIVE (and legacy alias BionicTokenMonitor.zip)"
