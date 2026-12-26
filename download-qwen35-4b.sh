#!/usr/bin/env bash
set -euo pipefail

MODELS_DIR="${HOME}/Library/Application Support/LocalAI/models"
mkdir -p "$MODELS_DIR"

BASE_URL="https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main"
MAIN_GGUF="Qwen3.5-4B-Q4_K_M.gguf"
MMPROJ_GGUF="mmproj-F16.gguf"

echo "Downloading Qwen3.5-4B (Q4_K_M + Vision mmproj, ~3.4 GB total) into:"
echo "  $MODELS_DIR"
echo ""

echo "[1/2] $MAIN_GGUF"
curl -fL -C - --progress-bar "${BASE_URL}/${MAIN_GGUF}" -o "${MODELS_DIR}/${MAIN_GGUF}"

echo "[2/2] $MMPROJ_GGUF (Vision / OCR projector)"
curl -fL -C - --progress-bar "${BASE_URL}/${MMPROJ_GGUF}" -o "${MODELS_DIR}/${MMPROJ_GGUF}"

echo ""
echo "Done! Downloaded models:"
ls -lh "${MODELS_DIR}/${MAIN_GGUF}" "${MODELS_DIR}/${MMPROJ_GGUF}"
