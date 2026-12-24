#!/usr/bin/env bash
# Download the Arabic tinyasr model + Silero VAD from Hugging Face.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p App/Models
BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"
curl -fL "$BASE/ar.tzf.gz" -o App/Models/ar.tzf.gz
curl -fL "$BASE/silero_vad.onnx.gz" -o App/Models/silero_vad.onnx.gz
gunzip -f App/Models/ar.tzf.gz App/Models/silero_vad.onnx.gz
ls -lh App/Models
