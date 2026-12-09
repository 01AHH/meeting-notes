#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
export PYTHONDONTWRITEBYTECODE=1
# Use the same Python the app runs (Backend.swift prefers Homebrew's), so version breakage shows up here.
for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  if [ -x "$candidate" ]; then PYTHON="$candidate"; break; fi
done
"$PYTHON" --version
"$PYTHON" -m unittest discover -s tests -v
mkdir -p .build .swift-cache
swiftc -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" -module-cache-path "$PROJECT_DIR/.swift-cache" \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework Speech \
  Sources/MeetingNotes/Errors.swift Sources/MeetingNotes/AudioCapture.swift Sources/MeetingNotes/LiveTranscript.swift tests/AudioCaptureTests.swift -o .build/audio-tests
.build/audio-tests
swiftc -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" -module-cache-path "$PROJECT_DIR/.swift-cache" \
  -framework AppKit -framework SwiftUI \
  Sources/MeetingNotes/Errors.swift Sources/MeetingNotes/Backend.swift Sources/MeetingNotes/CalendarMonitor.swift Sources/MeetingNotes/Theme.swift Sources/MeetingNotes/NoteFormat.swift tests/CalendarTests.swift -o .build/calendar-tests
.build/calendar-tests
swiftc -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" -module-cache-path "$PROJECT_DIR/.swift-cache" \
  Sources/MeetingNotes/Backend.swift Sources/MeetingNotes/Errors.swift Sources/MeetingNotes/ShareText.swift tests/ShareTests.swift -o .build/share-tests
.build/share-tests
swiftc -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" -module-cache-path "$PROJECT_DIR/.swift-cache" \
  Sources/MeetingNotes/Backend.swift Sources/MeetingNotes/Errors.swift Sources/MeetingNotes/NoteFormat.swift tests/NoteFormatTests.swift -o .build/noteformat-tests
.build/noteformat-tests
