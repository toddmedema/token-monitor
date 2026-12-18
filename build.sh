#!/bin/bash
# Build Bionic Token Monitor. Usage: ./build.sh [--no-open]
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Bionic Token Monitor"
APP_VERSION="1.0.3"
APP="$APP_NAME.app"
BIN="$APP/Contents/MacOS/BionicTokenMonitor"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# The Command Line Tools SDK ships sqlite3.h but no clang module for it; generate one.
SDKPATH=$(xcrun --show-sdk-path)
mkdir -p build-tmp
cat > build-tmp/sqlite3.modulemap <<EOF
module sqlite3 {
    header "$SDKPATH/usr/include/sqlite3.h"
    export *
}
EOF

# Compile to a temp path first: files written by a shell spawned from a GUI
# app get a kernel com.apple.provenance xattr that xattr(1) cannot remove and
# that codesign rejects as "detritus". A plain cp() makes a fresh inode with
# no inherited attributes, which signs cleanly.
swiftc -O -target arm64-apple-macosx13.0 \
    Sources/ByteTable.swift \
    Sources/BPE.swift \
    Sources/Journal.swift \
    Sources/LiveAPI.swift \
    Sources/EngineActivity.swift \
    Sources/ServerLog.swift \
    Sources/Pricing.swift \
    Sources/Metrics.swift \
    Sources/App.swift \
    Sources/main.swift \
    -o build-tmp/BionicTokenMonitor \
    -Xcc -fmodule-map-file="$(pwd)/build-tmp/sqlite3.modulemap" \
    -framework SwiftUI -framework AppKit -framework ServiceManagement -framework IOKit -lsqlite3

cp build-tmp/BionicTokenMonitor "$BIN"
chmod 755 "$BIN"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.annindyadas.tokenmonitor</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>BionicTokenMonitor</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>5</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Sign the completed bundle so Info.plist and all resources are sealed by the
# signature. Signing only the executable before writing Info.plist produces an
# invalid bundle signature on current macOS.
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP"

echo "Built $BIN"
if [ "${1:-}" != "--no-open" ]; then
    open "$APP"
fi

# Update login item if it was registered under the old name
if [ -d ~/Library/LoginItems/TokenMonitor.app ]; then
    rm -rf ~/Library/LoginItems/TokenMonitor.app
    cp -R "$APP" ~/Library/LoginItems/
    echo "Updated login item to $APP"
fi
