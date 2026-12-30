# Local AI for macOS

A clean, native, privacy-first AI app for **macOS** (Universal `arm64` + `x86_64`, macOS 14–26 Tahoe). Run models privately on-device with `llama.cpp` or Ollama, and switch to any cloud provider when you want extra power.

## Highlights
- **Truly Native macOS Experience:** Built with modular AppKit (`macos/*.swift`), a real unified `NSToolbar` with native window dragging & Liquid Glass chrome on macOS 26 Tahoe, a draggable Spotlight-style floating HUD (`NSGlassEffectView`), live System Accent Color sync, native `NSOpenPanel`/`NSSavePanel` sheets, native `PDFKit`, `SMAppService` Login Item, and `UNUserNotificationCenter` notifications.
- **Native In-Process Screen Capture (`ScreenCaptureKit`):**
  - Drag-select any screen region via an in-process fullscreen crosshair overlay (`SCScreenshotManager`), OR
  - **Pick Window / Display (`⌘⇧D`)** via Apple's native Control Center `SCContentSharingPicker` — requires **zero permanent Screen Recording permission**.
  - Persistent local code-signing helper (`scripts/setup-dev-cert.sh`) keeps macOS TCC permissions intact across rebuilds.
- **System-Wide Shortcuts:**
  - `⌘⇧S` (`Win+Shift+S`) — Capture any screen area straight into the floating HUD with one-click OCR / Explain / Code / Table actions
  - `⌘⌥Space` — Quick Ask floating panel over any app (remembers dragged position, multi-monitor aware, non-activating over full-screen spaces)
  - `⌘⇧D` — Pick Window or Display into HUD (no Screen Recording permission needed)
  - `⌘⇧⌥O` — Scan any region of your screen directly to your clipboard
  - `⌘⇧⌥W` — Writing Tools (Proofread, Rewrite, Concise, Summarize, Translate, Explain)
  - `⌘⇧⌥E` — Capture a region of your screen and ask about it in the HUD
- **Right-Click Services Everywhere:** Select text in Notes, Mail, Safari, Pages, or any editor → **Services → Local AI** to proofread, rewrite, shorten, translate, summarize, or explain. Right-click images, PDFs, or folders in Finder to scan or add to **My Files**.
- **Voice Input & Automation:** Built-in Apple on-device Speech Recognition (`SFSpeechRecognizer`) by default, plus optional runtime detection of user-installed external CLIs (`whisper-cli` / `tinyasr-cli`) or Cloud Whisper (nothing extra linked or bundled—100% MIT). Includes Menu Bar mode, Login Item (`SMAppService`), and `localai://` URL actions for Apple Shortcuts.
- **On-Device + Optional Cloud:** Works with local `llama-server` (Apple Silicon Metal, Intel, or NVIDIA/Metal) and Ollama with automatic GPU idle sleep, plus optional **OpenAI, Google Gemini, Anthropic Claude, OpenRouter, DeepSeek, Groq, or any OpenAI-compatible API**.
- **My Files (Offline Unicode Search):** Index local folders of notes, PDFs (via native macOS `PDFKit`), and documents in SQLite FTS5 for instant private retrieval with zero cloud upload.

## Install
1. Download **`LocalAI-macOS-Universal.dmg`** from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Drag **Local AI.app** into `/Applications`, then allow the app on first launch:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Local AI.app"
   ```
3. Open **Local AI** → open **Settings** to download an on-device model (or add a cloud API key).

## Build from Source (Recommended for Persistent macOS Permissions)
Requires Xcode Command Line Tools on macOS 14+:
```bash
# Optional (recommended once): create a persistent local code-signing cert in Login Keychain
# so macOS keeps Screen Recording & Microphone permissions across rebuilds
bash scripts/setup-dev-cert.sh

bash scripts/build-dmg.sh
```
Or install directly to `/Applications`:
```bash
bash install-mac.sh
```
Pushing a `v*` tag triggers GitHub Actions (`macos-26`) to compile the Universal2 binary, verify the backend, and publish `.dmg`, `.zip`, and `SHA256SUMS.txt`.

## License
MIT
