# Local AI (macOS & Windows 10/11)

A clean, native, privacy-first AI app for **macOS** (Universal `arm64` + `x86_64`, macOS 14–26 Tahoe) and **Windows 10 & Windows 11** (`x64` + `arm64`). Run models privately on-device with `llama.cpp` or Ollama, and switch to any cloud provider when you want extra power.

## Highlights
- **Truly Native macOS Experience (`macos/*.swift`):** Built with modular AppKit (`NSToolbar`, Liquid Glass on macOS 26 Tahoe, `NSGlassEffectView` floating HUD, live System Accent Color sync, Freeze-Frame `ScreenCaptureKit` + `SCContentSharingPicker`, **Instant Apple Vision OCR (<0.2s, 0 VRAM)** + QR detection + scanned PDF OCR, real **Accessibility Writing Tools** with `⌘↩` in-place replacement, `SFSpeechRecognizer` + `AVSpeechSynthesizer` Read Aloud, `SMAppService` Login Item, `NSServices`, and `UNUserNotificationCenter`).
- **Continuous Mac Apps & Personal Assistant Tools (`MacToolsManager.swift` + `mac_tools.py`):** Toggle **Mac Tools** in Chat or HUD so Local AI can chain native macOS tools continuously across multiple steps (works with local GGUF/`llama-server`, Ollama, MLX, LM Studio, and OpenAI/Gemini/Claude):
  - **Apple Calendar (`EventKit`):** Read upcoming schedule and create events.
  - **Apple Reminders (`EventKit`):** List, add, and complete tasks.
  - **Apple Notes:** Search, read, and save new notes.
  - **Live Weather (`CoreLocation` + Open-Meteo):** Current conditions & 7-day forecast for your location or any city.
  - **Safari / Chrome / Arc / Brave / Edge, Apple Mail, Contacts, Finder Selection, My Files & Mac System Status.**
- **Daily Productivity Essentials:** Multi-turn floating HUD with prompt history (`↑`/`↓`) and **Continue in Chat**, multi-file chat attachments (`.pdf`, `.docx`, code, images), full-text search across all past chat messages, pinned chats, Edit & Regenerate, `/` slash prompt templates (`/agenda`, `/weather`, `/notes`, `/page`, `/fix`, `/translate`, `/email`, `/commit`), RAM-aware model recommendations, and **one-click `llama-server` install** on both macOS and Windows.
- **Truly Native Windows 10 & 11 Experience (`windows/LocalAI/*.cs`):** Built with C# .NET 8, WPF + Win32 DWM/PInvoke, Edge WebView2, and WinRT:
  - **Windows 11:** Real Mica main window, Acrylic floating HUD, native Rounded Corners, native Snap Layouts on Maximize hover, and Segoe UI Variable + Segoe Fluent Icons.
  - **Windows 10 (1903–22H2):** Immersive Dark Mode titlebar, Acrylic floating HUD, crisp Aero Snap, and Segoe UI + Segoe MDL2 Assets.
  - **Zero Prerequisites:** Bundles official Python 3.12 Embeddable + `pypdf` and self-contained .NET 8 runtime (with automatic WebView2 check in setup), plus **one-click `llama-server.exe` GPU runtime install** (Vulkan for NVIDIA/AMD/Intel, NVIDIA CUDA 12, or CPU) right inside Settings.
  - **Native Windows Integrations:** Per-Monitor DPI v2 multi-monitor freeze-frame screen capture overlay, live Window & Display Picker, native WinRT `Windows.Data.Pdf` rendering, built-in Windows Speech Recognition + WinMM 16 kHz WAV recording, System Tray + Windows Toast notifications, Launch at Sign-in, Windows Explorer right-click menu (`Scan / Explain / Add Folder`), and `localai://` URI protocol.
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
- **On-Device + Optional Cloud:** Works with local `llama-server` (Apple Metal, NVIDIA CUDA, Vulkan on NVIDIA/AMD/Intel, or CPU) and Ollama with automatic GPU idle sleep, plus optional **OpenAI, Google Gemini, Anthropic Claude, OpenRouter, DeepSeek, Groq, or any OpenAI-compatible API**.
- **My Files (Offline Unicode Search):** Index local folders of notes, PDFs, `.docx`, `.rtf`, and source code in SQLite FTS5 for instant private retrieval with zero cloud upload.

## Install

### Windows 10 & Windows 11
1. Download **`LocalAI-Windows-x64-Setup.exe`** (or **`arm64`** for Snapdragon/ARM PCs, or **`Portable.zip`** for zero-install) from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Run the installer (installs per-user with no admin UAC prompt required).
3. Open **Local AI** → **Settings** → click **Install** next to *Install llama-server Runtime* and download an on-device model (or add a cloud API key).

### macOS (14–26 Tahoe, Universal `arm64` + `x86_64`)
1. Download **`LocalAI-macOS-Universal.dmg`** from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Drag **Local AI.app** into `/Applications`, then allow the app on first launch:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Local AI.app"
   ```
3. Open **Local AI** → **Settings** to download an on-device model (or add a cloud API key).

## Build from Source

### macOS
```bash
# Optional (recommended once): persistent local cert keeps Screen Recording & Mic permissions across rebuilds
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
