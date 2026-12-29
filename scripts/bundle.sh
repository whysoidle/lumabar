#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export PATH="$HOME/.cargo/bin:$PATH"

VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -n 1)"
BUILD_NUM="$(tr -d '[:space:]' < BUILD 2>/dev/null || echo "1")"
ARCH="$(uname -m)"

echo "Building LumaBar v${VERSION} (build ${BUILD_NUM}, ${ARCH})..."
cargo build --release

APP_DIR="$ROOT_DIR/dist/LumaBar.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$ROOT_DIR/target/release/lumabar" "$APP_DIR/Contents/MacOS/lumabar"
chmod +x "$APP_DIR/Contents/MacOS/lumabar"

if [ -f "$ROOT_DIR/assets/AppIcon.icns" ]; then
    cp "$ROOT_DIR/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>ru</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>lumabar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>local.lumabar.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LumaBar</string>
    <key>CFBundleDisplayName</key>
    <string>LumaBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc codesign so macOS LaunchServices launches it smoothly.
codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true

ZIP_PATH="$ROOT_DIR/dist/LumaBar-${VERSION}-macos-${ARCH}.zip"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

BIN_SIZE="$(ls -lh "$APP_DIR/Contents/MacOS/lumabar" | awk '{print $5}')"
echo "Done: $APP_DIR (binary size: $BIN_SIZE)"
echo "Archive: $ZIP_PATH"
