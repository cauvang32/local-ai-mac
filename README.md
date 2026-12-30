# Local AI (macOS & Windows 10/11)

A fast, privacy-first, native AI app for **macOS** (100% Pure Native Swift Universal `arm64` + `x86_64`, macOS 14–26 Tahoe) and **Windows 10 & Windows 11** (`x64` + `arm64`). Run models privately on-device with `llama.cpp` or Ollama, and switch to any cloud provider when you want extra power.

## Highlights
- **100% Pure Native Swift on macOS (`macos/*.swift` — Zero Python, Zero WebKit):**
  - Built end-to-end in native **SwiftUI + AppKit + `libsqlite3` FTS5 + Keychain + `URLSession` SSE streaming**. Instant cold launch, tiny memory footprint, native macOS 26 Tahoe Liquid Glass (`NSGlassEffectView` floating HUD), native `⌘,` Settings window, interactive Menu Bar `NSPopover` with drag-and-drop file dropzone, Dock file drop, live `NSToolbar`, Freeze-Frame `ScreenCaptureKit` + `SCContentSharingPicker`, **Instant Apple Vision OCR (<0.2s, 0 VRAM)** + QR detection + scanned PDF OCR, real **Accessibility Writing Tools** with `⌘↩` in-place replacement, `SFSpeechRecognizer` + `AVSpeechSynthesizer` Read Aloud, `SMAppService` Login Item, `NSServices`, and macOS Keychain API key encryption.
- **Continuous Mac Apps, Terminal & Opt-In Computer Use (`MacToolsManager.swift` + `InferenceEngine.swift`):** Toggle **Mac Tools** in Chat or HUD so Local AI can chain native macOS tools continuously across up to 8 steps per turn (works with local GGUF/`llama-server`, Ollama, MLX, LM Studio, and OpenAI/Gemini/Claude):
  - **Apple Music:** Play, pause, skip, volume, now playing, list playlists, play playlist, or search & play songs.
  - **Google Chrome, Safari, Arc, Brave & Edge:** List all open tabs across windows, read active tab page text, open URLs, or focus an existing matching tab.
  - **Apple Messages:** Read recent chats (and message history when Full Disk Access is granted) and send iMessage/SMS *(always asks your explicit approval before sending)*.
  - **Apple Calendar (`EventKit`), Reminders (`EventKit`), Notes, Mail, Contacts, Finder Selection, Open/Focus Apps, Live Weather, My Files & Mac System Status.**
  - **Terminal Commands (Opt-in, OFF by default):** Safe read-only inspection runs directly; any command that writes/modifies state prompts for inline **Allow Once / Allow for Session / Deny** approval; destructive root/privilege/TCC commands are hard-blocked.
  - **macOS Computer Use (Opt-in, OFF by default):** Inspect the frontmost app's Accessibility UI tree (`AXUIElement`) and current screen context (`ScreenCaptureKit` + Vision OCR), and perform approval-gated `gui_click`, `gui_type_text`, `gui_press_hotkey`, and `gui_scroll` with instant `Stop` cancel. Strictly refuses interacting with macOS Security, Privacy, Keychain, System Settings, or password (`AXSecureTextField`) fields.
- **Daily Productivity Essentials:** Multi-turn floating HUD with prompt history (`↑`/`↓`) and **Continue in Chat**, multi-file chat attachments (`.pdf`, `.docx`, code, images), full-text search across all past chat messages, pinned chats, Edit & Regenerate, `/` slash prompt templates (`/agenda`, `/weather`, `/music`, `/tabs`, `/notes`, `/messages`, `/fix`, `/translate`, `/email`, `/commit`), RAM-aware model recommendations, and **one-click `llama-server` install** on both macOS and Windows.
- **Truly Native Windows 10 & 11 Experience (`windows/LocalAI/*.cs`):** Built with C# .NET 8, WPF + Win32 DWM/PInvoke, Edge WebView2, and WinRT:
  - **Windows 11:** Real Mica main window, Acrylic floating HUD, native Rounded Corners, native Snap Layouts on Maximize hover, and Segoe UI Variable + Segoe Fluent Icons.
  - **Windows 10 (1903–22H2):** Immersive Dark Mode titlebar, Acrylic floating HUD, crisp Aero Snap, and Segoe UI + Segoe MDL2 Assets.
  - **Zero Prerequisites:** Bundles official Python 3.12 Embeddable + `pypdf` and self-contained .NET 8 runtime (with automatic WebView2 check in setup), plus **one-click `llama-server.exe` GPU runtime install** (Vulkan for NVIDIA/AMD/Intel, NVIDIA CUDA 12, or CPU) right inside Settings.
- **System-Wide Shortcuts:**
  | Action | macOS | Windows 10 & 11 |
  |---|---|---|
  | **Capture Screen Area → Floating HUD** | `⌘⇧S` (`Win+Shift+S`) | `Alt+Shift+S` *(configurable in Settings)* |
  | **Quick Ask Floating HUD** | `⌘⌥Space` | `Ctrl+Alt+Space` |
  | **Pick Window or Display → HUD** | `⌘⇧D` | `Ctrl+Alt+Shift+D` |
  | **Scan Area Directly to Clipboard** | `⌘⇧⌥O` | `Ctrl+Alt+Shift+O` |
  | **Writing Tools (Selected Text)** | `⌘⇧⌥W` | `Ctrl+Alt+Shift+W` |
  | **Visual Intelligence (Ask About Screen)** | `⌘⇧⌥E` | `Ctrl+Alt+Shift+E` |
  | **Windows Snipping Tool Auto-HUD** | — | Optional toggle in Settings (`Win+Shift+S` → HUD) |
- **On-Device + Optional Cloud:** Works with local `llama-server` (Apple Metal, NVIDIA CUDA, Vulkan on NVIDIA/AMD/Intel, or CPU), Ollama, LM Studio, and MLX with Auto-Wake and Idle Memory Sleep, plus optional **OpenAI, Google Gemini, Anthropic Claude, OpenRouter, DeepSeek, Groq, or any OpenAI-compatible API**.
- **My Files (Offline Unicode Search):** Index local folders of notes, PDFs (with Apple Vision OCR for scanned PDFs), `.docx`, `.rtf`, and source code in SQLite FTS5 for instant private retrieval with zero cloud upload.

## Install

### macOS (14–26 Tahoe, Universal `arm64` + `x86_64`)
1. Download **`LocalAI-macOS-Universal.dmg`** from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Drag **Local AI.app** into `/Applications`, then allow the app on first launch:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Local AI.app"
   ```
3. Open **Local AI** → **Settings (`⌘,`)** → click **Install llama-server** and download an on-device model (or add a Cloud API key stored in macOS Keychain).

### Windows 10 & Windows 11
1. Download **`LocalAI-Windows-x64-Setup.exe`** (or **`arm64`** for Snapdragon/ARM PCs, or **`Portable.zip`** for zero-install) from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Run the installer (installs per-user with no admin UAC prompt required).
3. Open **Local AI** → **Settings** → click **Install** next to *Install llama-server Runtime* and download an on-device model (or add a cloud API key).

## Build from Source

### macOS
```bash
# Optional (recommended once): persistent local cert keeps Screen Recording & Accessibility permissions across rebuilds
bash scripts/setup-dev-cert.sh
bash scripts/build-dmg.sh
# Or install directly to /Applications:
bash install-mac.sh
```

### Windows 10 / 11
Requires .NET 8 SDK, Python 3.12+, and Inno Setup 6 (for the `.exe` installer):
```powershell
.\scripts\build-windows.ps1 -Arch x64
# Optional portable-only build without Inno Setup:
.\scripts\build-windows.ps1 -Arch x64 -SkipInstaller
```

Pushing a `v*` tag triggers both GitHub Actions workflows (`macos-26` + `windows-latest`) to build, self-test, sign (when configured), and publish Universal macOS `.dmg`/`.zip` and Windows `x64` + `arm64` installers & portable ZIPs together.

## License
MIT
