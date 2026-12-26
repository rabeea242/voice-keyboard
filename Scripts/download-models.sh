#!/usr/bin/env bash
# Download Arabic + English tinyasr models, language-ID, Silero VAD.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p App/Models
BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"
curl -fL "$BASE/ar.tzf.gz" -o App/Models/ar.tzf.gz
curl -fL "$BASE/en-es-it-pt.tzf.gz" -o App/Models/en.tzf.gz
curl -fL "$BASE/tinylid.bin.gz" -o App/Models/tinylid.bin.gz
curl -fL "$BASE/silero_vad.onnx.gz" -o App/Models/silero_vad.onnx.gz
gunzip -f App/Models/ar.tzf.gz App/Models/en.tzf.gz App/Models/tinylid.bin.gz App/Models/silero_vad.onnx.gz
ls -lh App/Models
