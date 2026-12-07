#!/bin/bash
set -euo pipefail
umask 077
MODEL_DIR="${1:-$HOME/Library/Application Support/MeetingNotes/models}"
mkdir -p "$MODEL_DIR"
MODEL="$MODEL_DIR/ggml-medium.bin"
if [ -f "$MODEL" ]; then
  printf 'Already exists: %s\n' "$MODEL"
  exit 0
fi
printf 'Downloading Whisper medium (~1.5 GiB) to %s\n' "$MODEL"
curl --fail --location --continue-at - \
  'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-medium.bin' \
  --output "$MODEL.download"
# SHA-1 published by whisper.cpp's models/README.md (model identity, not a signature).
ACTUAL="$(shasum "$MODEL.download" | cut -d ' ' -f 1)"
if [ "$ACTUAL" != 'fd9727b6e1217c2f614f9b698455c4ffd82463b4' ]; then
  printf 'Model checksum mismatch. Left the .download file for inspection.\n' >&2
  exit 1
fi
mv "$MODEL.download" "$MODEL"
printf 'Model ready: %s\n' "$MODEL"
