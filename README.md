# Local AI for macOS

A clean, native, privacy-first AI app for **macOS** (Universal `arm64` + `x86_64`). Run models privately on-device with `llama.cpp` or Ollama, and switch to any cloud provider when you want extra power.

## Highlights
- **Calm, Native Experience:** Built with AppKit, Liquid Glass vibrancy on macOS Tahoe, and an uncluttered three-view workspace (**Chat**, **Scan**, **Settings**).
- **System-Wide Shortcuts:**
  - `⌘⌥Space` — Quick Ask floating panel over any app (including full-screen spaces)
  - `⌘⇧⌥O` — Scan any region of your screen directly to your clipboard
  - `⌘⇧⌥W` — Writing Tools (Proofread, Rewrite, Concise, Summarize, Translate, Explain)
  - `⌘⇧⌥E` — Capture a region of your screen and ask about it
- **Right-Click Services Everywhere:** Select text in Notes, Mail, Safari, Pages, or any editor → **Services → Local AI** to proofread, rewrite, shorten, translate, summarize, or explain. Right-click images, PDFs, or folders in Finder to scan or add to **My Files**.
- **Voice Input & Automation:** Built-in Apple on-device Speech Recognition (`SFSpeechRecognizer`) by default, plus optional runtime detection of user-installed external CLIs (`whisper-cli` / `tinyasr-cli`) or Cloud Whisper (nothing extra linked or bundled—100% MIT). Includes Menu Bar mode, Launch at Login, and `localai://` URL actions for Apple Shortcuts.
- **On-Device + Optional Cloud:** Works with local `llama-server` (Apple Silicon Metal, Intel, or NVIDIA/Metal) and Ollama with automatic GPU idle sleep, plus optional **OpenAI, Google Gemini, Anthropic Claude, OpenRouter, DeepSeek, Groq, or any OpenAI-compatible API**.
- **My Files (Offline Search):** Index local folders of notes, PDFs, and documents in SQLite FTS5 for instant private retrieval with zero cloud upload.

## Install
1. Download **`LocalAI-macOS-Universal.dmg`** from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Drag **Local AI.app** into `/Applications`, then allow the ad-hoc signed app on first launch:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Local AI.app"
   ```
3. Open **Local AI** → open **Settings** to download an on-device model (or add a cloud API key).

## Build from Source
Requires Xcode Command Line Tools on macOS 14+:
```bash
bash scripts/build-dmg.sh
```
Pushing a `v*` tag triggers GitHub Actions (`macos-26`) to compile the Universal2 binary, verify the backend, and publish `.dmg`, `.zip`, and `SHA256SUMS.txt`.

## License
MIT
