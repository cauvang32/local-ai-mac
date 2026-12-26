#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUPPORT_DIR="${HOME}/Library/Application Support/LocalAI"
APP_BUNDLE="${HOME}/Applications/Local AI.app"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Run install-mac.sh inside macOS Tahoe 26 on your Hackintosh." >&2
  exit 1
fi

echo "=== Installing Local AI for macOS + NullMoth ==="

# Check NullMoth AI staging
if [[ -x "/Library/NullMoth/ai/ai_install.sh" ]] && ! command -v llama-server >/dev/null 2>&1 && [[ ! -x "/Library/NullMoth/ai/llama-server" ]]; then
  echo ""
  echo "NOTE: NullMoth AI components are staged at /Library/NullMoth/ai/ai_install.sh"
  echo "      Run '/Library/NullMoth/ai/ai_install.sh' to install NullMoth RTX 4060 CUDA/llama-server support."
  echo ""
fi

mkdir -p "$SUPPORT_DIR/models" "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "$SCRIPT_DIR/backend.py" "${APP_BUNDLE}/Contents/Resources/backend.py"
cp "$SCRIPT_DIR/ui.html" "${APP_BUNDLE}/Contents/Resources/ui.html"
cp "$SCRIPT_DIR/download-qwen35-4b.sh" "${SUPPORT_DIR}/download-qwen35-4b.sh"
cp "$SCRIPT_DIR/icon.svg" "${APP_BUNDLE}/Contents/Resources/icon.svg"
chmod +x "${SUPPORT_DIR}/download-qwen35-4b.sh" "${APP_BUNDLE}/Contents/Resources/backend.py"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>LocalAI</string>
  <key>CFBundleIdentifier</key>
  <string>dev.quocanh.LocalAI</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Local AI</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Local AI connects to your local llama-server or Ollama instance on 127.0.0.1.</string>
</dict>
</plist>
PLIST

if command -v swiftc >/dev/null 2>&1; then
  echo "Compiling native Swift WebKit shell (LocalAIShell.swift)…"
  swiftc -O -framework Cocoa -framework WebKit \
    "$SCRIPT_DIR/LocalAIShell.swift" \
    -o "${APP_BUNDLE}/Contents/MacOS/LocalAI"
else
  echo "swiftc not found (Xcode CLT not installed) — installing browser-window launcher."
  cat > "${APP_BUNDLE}/Contents/MacOS/LocalAI" <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail
RES_DIR="$(cd "$(dirname "$0")/../Resources" && pwd)"
if ! curl -fsS "http://127.0.0.1:11435/api/status" >/dev/null 2>&1; then
  nohup /usr/bin/python3 "${RES_DIR}/backend.py" --port 11435 >/tmp/local-ai-mac.log 2>&1 &
  for _ in $(seq 1 25); do
    curl -fsS "http://127.0.0.1:11435/api/status" >/dev/null 2>&1 && break
    sleep 0.2
  done
fi
if [[ -d "/Applications/Google Chrome.app" ]]; then
  open -na "Google Chrome" --args --app="http://127.0.0.1:11435"
else
  open "http://127.0.0.1:11435"
fi
LAUNCHER
  chmod +x "${APP_BUNDLE}/Contents/MacOS/LocalAI"
fi

echo ""
echo "Installed: ${APP_BUNDLE}"
echo "Next steps:"
echo "  1. Download Qwen3.5-4B GGUF + Vision mmproj (~3.4 GB):"
echo "       bash \"${SUPPORT_DIR}/download-qwen35-4b.sh\""
echo "  2. Open '~/Applications/Local AI.app' (or search 'Local AI' in Spotlight)."
