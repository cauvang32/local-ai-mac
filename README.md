# Local AI v2.0 for macOS Tahoe 26 + NullMoth (RTX 4060) & 3rd-Party Cloud APIs

Apple Intelligence–style local-first AI workspace built for **macOS Tahoe 26** (Universal `x86_64` + `arm64`, tailored for **NullMoth `1401-Mac-3.4.1.dmg` RTX 4060** Hackintoshes and Apple Silicon Macs).

## What's Included in v2.0
- **Global Hotkeys (Zero Accessibility Prompts — Carbon `RegisterEventHotKey`):**
  - `⌘⌥Space` — Summon floating Liquid Glass **Spotlight HUD** over any app (including full-screen apps)
  - `⌘⇧⌥O` — **Headless Screen OCR** (`screencapture -i` → `pbcopy` + macOS notification)
  - `⌘⇧⌥W` — **Writing Tools HUD** (Proofread, Rewrite, Concise, Summarize, Translate EN↔VI, Explain/Fix Code)
  - `⌘⇧⌥E` — **Visual Intelligence** (capture screen region & ask immediately)
- **System-Wide macOS Right-Click `NSServices`:**
  - Highlight text in Notes, Mail, Safari, Xcode, TextEdit, or Terminal → Right-Click → **Services → Local AI**:
    - *Proofread (Replace)*, *Rewrite Clearly (Replace)*, *Make Concise (Replace)*, *Translate EN↔VI (Replace)* — replaces text **in place**
    - *Summarize in HUD*, *Explain or Fix Code*
  - Right-click files/folders in **Finder → Services → Local AI**:
    - *OCR File to Clipboard*, *Explain File in HUD*, *Index Folder for Docs*
- **Apple Shortcuts & URL Scheme (`localai://`):**
  - `localai://ask?q=Explain+std::variant`, `localai://hud`, `localai://ocr`, `localai://writing-tools`, `localai://visual`, `localai://docs`
- **Invisible GPU Power Management:**
  - **Auto-Wake** starts NullMoth `llama-server` on demand; **Idle Auto-Sleep** automatically frees RTX 4060 VRAM after 3 min on AC / 1 min on battery (`pmset`).
  - Optional **Launch silently in Menu Bar at Login** (`LaunchAgent`).
- **On-Device Apple Speech Recognition (`SFSpeechRecognizer`):** Click `🎤` in the HUD or full app for zero-download voice dictation.
- **Hybrid Local + 3rd-Party Cloud APIs (Heavy Tasks):**
  - Configure **OpenAI, Google Gemini, Anthropic Claude, OpenRouter, DeepSeek, Groq, or Custom OpenAI-compatible** APIs right inside **Docs & Models** (stored locally with `chmod 0600`).
  - Switch between **Local RTX 4060** and **☁ Cloud** anytime, or click **☁ Retry with Cloud** on any reply.

---

## Install on macOS Tahoe 26
1. Download **`LocalAI-macOS-Universal.dmg`** from [GitHub Releases](https://github.com/cauvang32/local-ai-mac/releases).
2. Drag **Local AI.app** to `/Applications`, then clear ad-hoc Gatekeeper quarantine on first launch:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Local AI.app"
   ```
3. *(If not done after installing NullMoth `1401-Mac-3.4.1.dmg`)* run `/Library/NullMoth/ai/ai_install.sh`.
4. Open **Local AI** → click **Download Qwen 3.5 4B (~3.4 GB)** right inside the app (or add a 3rd-party Cloud API key) → done!

## Build Locally or via GitHub Actions (`macos-26`)
Push to `main` or tag `v*` to trigger `.github/workflows/build-macos.yml` on **`macos-26`** (compiles `x86_64` + `arm64` Universal2 binary, generates `AppIcon.icns`, ad-hoc signs, and publishes `.dmg`, `.zip`, and `SHA256SUMS.txt`).
