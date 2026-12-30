#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DEFAULT_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION" 2>/dev/null || echo "2.3.0")"
VERSION="${VERSION:-$DEFAULT_VERSION}"
APP_NAME="Local AI.app"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$BUILD_DIR/$APP_NAME"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
DMG_ROOT="$BUILD_DIR/dmg-root"

echo "=== Building Universal macOS App ($VERSION) ==="
rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$ICONSET_DIR" "$DMG_ROOT" "$DIST_DIR"

echo "[1/5] Cross-compiling macos/*.swift (x86_64 + arm64)..."
SWIFT_FRAMEWORKS=(
  -framework Cocoa
  -framework SwiftUI
  -framework Combine
  -framework Security
  -framework Carbon
  -framework Speech
  -framework AVFoundation
  -framework ScreenCaptureKit
  -framework PDFKit
  -framework Vision
  -framework EventKit
  -framework Contacts
  -framework CoreLocation
  -framework IOKit
  -framework UserNotifications
  -framework ServiceManagement
  -framework UniformTypeIdentifiers
  -lsqlite3
)
SWIFT_SOURCES=("$ROOT_DIR"/macos/*.swift)

swiftc -O -swift-version 5 -target x86_64-apple-macosx14.0 \
  "${SWIFT_FRAMEWORKS[@]}" \
  "${SWIFT_SOURCES[@]}" -o "$BUILD_DIR/LocalAI-x86_64"

swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  "${SWIFT_FRAMEWORKS[@]}" \
  "${SWIFT_SOURCES[@]}" -o "$BUILD_DIR/LocalAI-arm64"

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

echo "[3/5] Bundling pure-Swift resources and Info.plist (zero Python / zero WebKit)..."
cp "$ROOT_DIR/download-qwen35-4b.sh" "$APP_DIR/Contents/Resources/download-qwen35-4b.sh"
cp "$ROOT_DIR/VERSION" "$APP_DIR/Contents/Resources/VERSION"
chmod +x "$APP_DIR/Contents/Resources/download-qwen35-4b.sh"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Local AI</string>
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
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Local AI connects to your local llama-server or Ollama instance on 127.0.0.1.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Local AI uses the microphone for on-device voice dictation.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Local AI uses Apple on-device Speech Recognition to transcribe voice prompts.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Local AI captures selected areas of your screen locally for OCR and visual assistance.</string>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>Local AI reads your upcoming schedule and creates events in Apple Calendar when you ask.</string>
  <key>NSCalendarsUsageDescription</key>
  <string>Local AI reads your upcoming schedule and creates events in Apple Calendar when you ask.</string>
  <key>NSRemindersFullAccessUsageDescription</key>
  <string>Local AI lists, creates, and completes tasks in Apple Reminders when you ask.</string>
  <key>NSRemindersUsageDescription</key>
  <string>Local AI lists, creates, and completes tasks in Apple Reminders when you ask.</string>
  <key>NSContactsUsageDescription</key>
  <string>Local AI looks up contacts when you ask to find someone's email or phone number.</string>
  <key>NSLocationWhenInUseUsageDescription</key>
  <string>Local AI optionally uses your city location to check local weather forecasts.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Local AI integrates with Apple Music, Google Chrome, Safari, Apple Messages, Apple Notes, Apple Mail, and Finder when you ask it to inspect or control items.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Documents &amp; Images</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.image</string>
        <string>com.adobe.pdf</string>
        <string>public.plain-text</string>
        <string>net.daringfireball.markdown</string>
      </array>
    </dict>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>dev.quocanh.LocalAI</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>localai</string>
      </array>
    </dict>
  </array>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Proofread</string></dict>
      <key>NSMessage</key><string>proofreadText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
      <key>NSReturnTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Rewrite</string></dict>
      <key>NSMessage</key><string>rewriteText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
      <key>NSReturnTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Make Concise</string></dict>
      <key>NSMessage</key><string>conciseText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
      <key>NSReturnTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Translate</string></dict>
      <key>NSMessage</key><string>translateText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
      <key>NSReturnTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Summarize</string></dict>
      <key>NSMessage</key><string>summarizeText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Explain</string></dict>
      <key>NSMessage</key><string>explainCodeText</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSStringPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Scan File to Clipboard</string></dict>
      <key>NSMessage</key><string>ocrFiles</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSFilenamesPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Explain File</string></dict>
      <key>NSMessage</key><string>explainFiles</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSFilenamesPboardType</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict><key>default</key><string>Local AI/Add Folder to My Files</string></dict>
      <key>NSMessage</key><string>indexFolders</string>
      <key>NSPortName</key><string>LocalAI</string>
      <key>NSSendTypes</key><array><string>NSFilenamesPboardType</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Resolve signing identity: explicit env -> persistent local cert -> ad-hoc
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
KEYCHAIN_ARGS=()
FIND_KEYCHAIN_ARGS=()
if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then
  KEYCHAIN_ARGS=(--keychain "$CODESIGN_KEYCHAIN")
  FIND_KEYCHAIN_ARGS=("$CODESIGN_KEYCHAIN")
fi

if [[ -z "$SIGN_IDENTITY" ]]; then
  for cand in "Local AI Release Signer" "Local AI Dev Signer"; do
    if security find-identity -v -p codesigning ${FIND_KEYCHAIN_ARGS[@]+"${FIND_KEYCHAIN_ARGS[@]}"} 2>/dev/null | grep -Fq "\"${cand}\""; then
      SIGN_IDENTITY="$cand"
      break
    fi
  done
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "[4/5] Signing $APP_NAME with persistent identity: $SIGN_IDENTITY..."
  if [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
    codesign --force --deep --options runtime --timestamp ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} --sign "$SIGN_IDENTITY" "$APP_DIR"
  else
    codesign --force --deep ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} --sign "$SIGN_IDENTITY" "$APP_DIR"
  fi
else
  echo "[4/5] Ad-hoc signing $APP_NAME (tip: run scripts/setup-dev-cert.sh locally to preserve TCC permissions across rebuilds)..."
  codesign --force --deep --sign - "$APP_DIR"
fi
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
