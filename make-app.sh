#!/bin/bash
set -euo pipefail

APP_NAME="VPS SSH Tunnel"
BUNDLE_ID="local.vps-ssh-tunnel"
EXECUTABLE="VpsSshTunnel"
APP_VERSION="2.3.2"
BUILD_NUMBER="2"
DIST="dist"
APP_DIR="$DIST/$APP_NAME.app"

swift build -c release

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp ".build/release/$EXECUTABLE" "$APP_DIR/Contents/MacOS/$EXECUTABLE"
strip -x "$APP_DIR/Contents/MacOS/$EXECUTABLE"

if [ ! -f Resources/AppIcon.icns ]; then
    echo "AppIcon.icns not found, generating..."
    swift scripts/generate-icon.swift Resources
    iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

if LC_ALL=C grep -aRqE '/Users/|/home/|Intermediates\.noindex|\.build/out' "$APP_DIR"; then
    echo "Error: release bundle contains build-machine paths" >&2
    LC_ALL=C grep -aRohE '/Users/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+){0,5}|/home/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+){0,5}|Intermediates\.noindex|\.build/out' "$APP_DIR" | head -5 >&2 || true
    exit 1
fi

codesign --force --deep --sign - "$APP_DIR"

echo "Built: $APP_DIR"
