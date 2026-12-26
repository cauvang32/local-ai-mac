#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${VERSION:-1.0.0}"
APP_NAME="Local AI.app"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$BUILD_DIR/$APP_NAME"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
DMG_ROOT="$BUILD_DIR/dmg-root"

echo "=== Building Universal macOS App ($VERSION) ==="
rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$ICONSET_DIR" "$DMG_ROOT" "$DIST_DIR"

echo "[1/5] Cross-compiling LocalAIShell.swift (x86_64 + arm64)..."
swiftc -O -swift-version 5 -target x86_64-apple-macosx14.0 \
  -framework Cocoa -framework WebKit \
  "$ROOT_DIR/LocalAIShell.swift" -o "$BUILD_DIR/LocalAI-x86_64"

swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -framework Cocoa -framework WebKit \
  "$ROOT_DIR/LocalAIShell.swift" -o "$BUILD_DIR/LocalAI-arm64"

lipo -create \
  "$BUILD_DIR/LocalAI-x86_64" \
  "$BUILD_DIR/LocalAI-arm64" \
  -output "$APP_DIR/Contents/MacOS/LocalAI"

ARCH_INFO="$(lipo -info "$APP_DIR/Contents/MacOS/LocalAI")"
echo "Universal binary: $ARCH_INFO"
[[ "$ARCH_INFO" == *"x86_64"* && "$ARCH_INFO" == *"arm64"* ]] || {
  echo "ERROR: Universal binary missing x86_64 or arm64 slice!" >&2
  exit 1
}

echo "[2/5] Generating AppIcon.icns..."
swift -swift-version 5 "$ROOT_DIR/scripts/make-icns.swift" "$BUILD_DIR/icon-1024.png"

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$BUILD_DIR/icon-1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$BUILD_DIR/icon-1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/AppIcon.icns"

echo "[3/5] Bundling backend, UI, scripts, and Info.plist..."
cp "$ROOT_DIR/backend.py" "$APP_DIR/Contents/Resources/backend.py"
cp "$ROOT_DIR/ui.html" "$APP_DIR/Contents/Resources/ui.html"
cp "$ROOT_DIR/download-qwen35-4b.sh" "$APP_DIR/Contents/Resources/download-qwen35-4b.sh"
chmod +x "$APP_DIR/Contents/Resources/backend.py" "$APP_DIR/Contents/Resources/download-qwen35-4b.sh"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>LocalAI</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>dev.quocanh.LocalAI</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Local AI</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Local AI connects to your local llama-server or Ollama instance on 127.0.0.1.</string>
</dict>
</plist>
PLIST

echo "[4/5] Ad-hoc signing $APP_NAME..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "[5/5] Packaging .dmg, .zip, and SHA256SUMS.txt..."
cp -R "$APP_DIR" "$DMG_ROOT/$APP_NAME"
ln -s /Applications "$DMG_ROOT/Applications"
cp "$ROOT_DIR/download-qwen35-4b.sh" "$DMG_ROOT/download-qwen35-4b.sh"
cp "$ROOT_DIR/README.md" "$DMG_ROOT/README.md"

hdiutil create -volname "Local AI" -srcfolder "$DMG_ROOT" -ov -format UDZO \
  "$DIST_DIR/LocalAI-macOS-Universal.dmg"

ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" \
  "$DIST_DIR/LocalAI-macOS-Universal.zip"

(cd "$DIST_DIR" && shasum -a 256 LocalAI-macOS-Universal.dmg LocalAI-macOS-Universal.zip > SHA256SUMS.txt)

ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS.txt"
