#!/bin/bash
set -euo pipefail
if ! command -v brew >/dev/null 2>&1; then
  printf 'Install Homebrew from https://brew.sh, then rerun this script.\n' >&2
  exit 1
fi
brew install python ffmpeg whisper-cpp ollama
printf '\nDependencies installed. Download the medium Whisper model with scripts/download-model.sh.\n'
printf 'For offline summaries: ollama serve, then ollama pull qwen2.5:7b in another terminal.\n'
