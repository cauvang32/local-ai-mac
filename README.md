# Local AI for macOS Tahoe 26 + NullMoth (RTX 4060)

Native macOS companion to `/home/quocanh/local-ai` built specifically for your **ASUS TUF Gaming A15 FA507XV Hackintosh** running **macOS Tahoe 26** with **NullMoth (`1401-Mac-3.4.1.dmg` — latest Dec 2026 release)**.

## Features
- **Ask & Code (Python, C++, Rust, Swift, macOS Shell):** Streaming answers, fenced code extraction, optional **Deep Think**, and zero-dependency **SQLite FTS5** local docs retrieval (`.md`, `.py`, `.cpp`, `.rs`, `.swift`, `.pdf`, `.rtf`, `.docx`).
- **OCR & Vision:** Native macOS **`screencapture -i`** crosshair region capture, **`Cmd+V`** clipboard image paste, drag-and-drop image OCR, and 1-click presets (*Extract Text*, *Extract Code*, *Markdown / Table*, *Math / LaTeX*, *Explain / Fix Error*).
- **NullMoth RTX 4060 GPU Engine:** Launches & stops NullMoth's CUDA/NVK `llama-server` (`:8080`) with `Qwen3.5-4B-Q4_K_M.gguf` + `mmproj-F16.gguf` (or connects automatically to Ollama `:11434` if running). Includes a 1-click **Stop & Free VRAM** button.

---

## Option A: Build `.dmg` Automatically on GitHub Actions (`macos-26`)
This folder is a self-contained GitHub repo ready for CI/CD using **`macos-26`**, **`actions/checkout@v6`**, and **`actions/upload-artifact@v4`**. It cross-compiles a **Universal2 (`x86_64` + `arm64`)** `Local AI.app` (so it runs natively on your **x86_64** Hackintosh AND Apple Silicon Macs) and packages `LocalAI-macOS-Universal.dmg`.

```bash
cd /home/quocanh/FA507XV-Hackintosh/post-install/local-ai-mac
git init -b main
git add .
git commit -m "Initial Local AI macOS + NullMoth Universal build"
# Push to your GitHub repo:
git remote add origin https://github.com/cauvang32/local-ai-mac.git
git push -u origin main

# Optional: tag a release to auto-publish .dmg + .zip to GitHub Releases:
git tag v1.0.0 && git push origin v1.0.0
```

Download **`LocalAI-macOS-Universal.dmg`** from the **Actions** artifact (or **Releases**), open it on macOS Tahoe, drag **Local AI.app** to **Applications**, and run `download-qwen35-4b.sh` inside the `.dmg`!

*(Note: Because the CI app is ad-hoc signed rather than Apple Developer notarized, on first launch run `xattr -dr com.apple.quarantine "/Applications/Local AI.app"` or right-click → Open.)*

---

## Option B: Copy `local-ai-mac` Directly via `OCESP` Partition (from Ubuntu)
Since `OCESP` (`nvme1n1p2`, FAT32) is directly readable inside macOS Tahoe, copy this folder onto it from Ubuntu:

```bash
sudo mkdir -p /mnt/ocesp && sudo mount /dev/disk/by-label/OCESP /mnt/ocesp && \
sudo cp -r /home/quocanh/FA507XV-Hackintosh/post-install/local-ai-mac /mnt/ocesp/post-install/ && \
sync && sudo umount /mnt/ocesp
```

---

## Step 2: Setup Inside macOS Tahoe 26
1. *(If you haven't already after installing `1401-Mac-3.4.1.dmg` and rebooting)* — run NullMoth's AI installer:
   ```bash
   /Library/NullMoth/ai/ai_install.sh
   ```
2. Mount `OCESP` in macOS (`diskutil list` → `sudo diskutil mount diskXs2`), then install **Local AI.app**:
   ```bash
   cd /Volumes/OCESP/post-install/local-ai-mac
   bash install-mac.sh
   ```
3. Download **`Qwen3.5-4B` (`Q4_K_M` + Vision `mmproj`, ~3.4 GB)**:
   ```bash
   bash "$HOME/Library/Application Support/LocalAI/download-qwen35-4b.sh"
   ```
4. Open **`~/Applications/Local AI.app`** (or search **Local AI** in Spotlight).
   - Go to **Docs & NullMoth GPU** → click **Start RTX 4060 Server**!
   - When finished, click **Stop & Free VRAM** (or quit the app) to release RTX 4060 memory.
