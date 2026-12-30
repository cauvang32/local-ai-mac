#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION" 2>/dev/null || echo "2.3.0")"
SUPPORT_DIR="${HOME}/Library/Application Support/LocalAI"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
if [[ ! -w "$INSTALL_DIR" ]]; then
  INSTALL_DIR="${HOME}/Applications"
fi
APP_BUNDLE="${INSTALL_DIR}/Local AI.app"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Run install-mac.sh inside macOS 14+." >&2
  exit 1
fi

echo "=== Installing Local AI v${VERSION} for macOS ==="

if [[ -x "/Library/NullMoth/ai/ai_install.sh" ]] && ! command -v llama-server >/dev/null 2>&1 && [[ ! -x "/Library/NullMoth/ai/llama-server" ]]; then
  echo ""
  echo "NOTE: NullMoth AI components are staged at /Library/NullMoth/ai/ai_install.sh"
  echo "      Run '/Library/NullMoth/ai/ai_install.sh' to install NullMoth RTX 4060 CUDA/llama-server support."
  echo ""
fi

mkdir -p "$SUPPORT_DIR/models" "$INSTALL_DIR"

if command -v swiftc >/dev/null 2>&1; then
  if [[ -x "$SCRIPT_DIR/scripts/setup-dev-cert.sh" ]]; then
    bash "$SCRIPT_DIR/scripts/setup-dev-cert.sh" || true
  fi
  echo "Building full Universal Local AI.app via scripts/build-dmg.sh..."
  VERSION="$VERSION" bash "$SCRIPT_DIR/scripts/build-dmg.sh"
  rm -rf "$APP_BUNDLE"
  cp -R "$SCRIPT_DIR/build/Local AI.app" "$APP_BUNDLE"
  cp "$SCRIPT_DIR/download-qwen35-4b.sh" "${SUPPORT_DIR}/download-qwen35-4b.sh"
  chmod +x "${SUPPORT_DIR}/download-qwen35-4b.sh"
else
  echo "swiftc not found (Xcode CLT not installed) — installing browser-window launcher."
  mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
  cp "$SCRIPT_DIR/backend.py" "${APP_BUNDLE}/Contents/Resources/backend.py"
  cp "$SCRIPT_DIR/cloud_client.py" "${APP_BUNDLE}/Contents/Resources/cloud_client.py"
  cp "$SCRIPT_DIR/mac_tools.py" "${APP_BUNDLE}/Contents/Resources/mac_tools.py"
  cp "$SCRIPT_DIR/ui.html" "${APP_BUNDLE}/Contents/Resources/ui.html"
  cp "$SCRIPT_DIR/hud.html" "${APP_BUNDLE}/Contents/Resources/hud.html"
  cp "$SCRIPT_DIR/download-qwen35-4b.sh" "${SUPPORT_DIR}/download-qwen35-4b.sh"
  chmod +x "${SUPPORT_DIR}/download-qwen35-4b.sh" "${APP_BUNDLE}/Contents/Resources/backend.py"

  cat > "${APP_BUNDLE}/Contents/MacOS/LocalAI" <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail
RES_DIR="$(cd "$(dirname "$0")/../Resources" && pwd)"
if ! curl -fsS "http://127.0.0.1:11435/api/health" >/dev/null 2>&1; then
  nohup /usr/bin/python3 "${RES_DIR}/backend.py" --port 11435 >/tmp/local-ai-mac.log 2>&1 &
  for _ in $(seq 1 25); do
    curl -fsS "http://127.0.0.1:11435/api/health" >/dev/null 2>&1 && break
    sleep 0.2
  done
fi
open "http://127.0.0.1:11435"
LAUNCHER
  chmod +x "${APP_BUNDLE}/Contents/MacOS/LocalAI"
fi

echo ""
echo "Installed: ${APP_BUNDLE}"
echo "Tip: If macOS still shows an older Screen Recording permission entry from an ad-hoc build,"
echo "     run: tccutil reset ScreenCapture dev.quocanh.LocalAI"
