#!/usr/bin/env bash
set -euo pipefail

MODELS_DIR="${HOME}/Library/Application Support/LocalAI/models"
mkdir -p "$MODELS_DIR"

HF_BASE="https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main"
MS_BASE="https://modelscope.cn/models/unsloth/Qwen3.5-4B-GGUF/resolve/master"
MAIN_GGUF="Qwen3.5-4B-Q4_K_M.gguf"
MMPROJ_REMOTE="mmproj-F16.gguf"
MMPROJ_LOCAL="mmproj-Qwen3.5-4B-F16.gguf"

fetch_with_fallback() {
  local remote="$1"
  local dest="$2"
  if ! curl -fL -C - --progress-bar "${HF_BASE}/${remote}" -o "$dest"; then
    echo "Primary mirror rate-limited, switching to ModelScope mirror..."
    curl -fL -C - --progress-bar "${MS_BASE}/${remote}" -o "$dest"
  fi
}

echo "Downloading Qwen3.5-4B (Q4_K_M + Vision mmproj, ~3.2 GB total) into:"
echo "  $MODELS_DIR"
echo ""

echo "[1/2] $MAIN_GGUF"
fetch_with_fallback "$MAIN_GGUF" "${MODELS_DIR}/${MAIN_GGUF}"

echo "[2/2] $MMPROJ_LOCAL (Vision / OCR projector)"
fetch_with_fallback "$MMPROJ_REMOTE" "${MODELS_DIR}/${MMPROJ_LOCAL}"

echo ""
echo "Done! Downloaded models:"
ls -lh "${MODELS_DIR}/${MAIN_GGUF}" "${MODELS_DIR}/${MMPROJ_LOCAL}"
