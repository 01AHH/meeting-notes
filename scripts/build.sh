#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
APP="$PROJECT_DIR/dist/Meeting Notes.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/backend" "$PROJECT_DIR/.swift-cache"
ARCH="$(uname -m)"
swiftc -swift-version 5 -parse-as-library -O \
  -target "$ARCH-apple-macos15.0" \
  -module-cache-path "$PROJECT_DIR/.swift-cache" \
  -framework AppKit -framework SwiftUI -framework AVFoundation -framework CoreAudio -framework Speech \
  Sources/MeetingNotes/*.swift -o "$APP/Contents/MacOS/MeetingNotes"
swiftc -O -target "$ARCH-apple-macos15.0" -module-cache-path "$PROJECT_DIR/.swift-cache" \
  -framework Security backend/TokenVault.swift -o "$APP/Contents/MacOS/MeetingNotesTokenStore"
cp resources/Info.plist "$APP/Contents/Info.plist"
# Regenerate the icon with: swift scripts/make-icon.swift
cp resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp backend/meeting_notes.py backend/meeting_prep.py backend/agent_server.py backend/google_calendar.py backend/calendar_feeds.py "$APP/Contents/Resources/backend/"
mkdir -p "$APP/Contents/Resources/backend/vendor"
cp -R backend/vendor/. "$APP/Contents/Resources/backend/vendor/"
cp .env.example "$APP/Contents/Resources/env.example"
cp README.md "$APP/Contents/Resources/README.md"
cp THIRD_PARTY.md resources/LiveWall-LICENSE.txt "$APP/Contents/Resources/"
cp scripts/run-agent.sh "$APP/Contents/Resources/run-agent.sh"
# Ad-hoc signing is sufficient to launch on the machine that builds the app.
# For stable TCC identity across rebuilds, optionally set SIGNING_IDENTITY to your certificate.
codesign --force --sign "${SIGNING_IDENTITY:--}" "$APP/Contents/MacOS/MeetingNotesTokenStore"
codesign --force --sign "${SIGNING_IDENTITY:--}" "$APP"
printf 'Built: %s\n' "$APP"

# ./scripts/build.sh --install also copies the app to /Applications.
if [ "${1:-}" = "--install" ]; then
  osascript -e 'tell application id "local.meetingnotes.mac" to quit' >/dev/null 2>&1 || true
  rm -rf "/Applications/Meeting Notes.app"
  cp -R "$APP" "/Applications/Meeting Notes.app"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Meeting Notes.app" || true
  printf 'Installed: /Applications/Meeting Notes.app\n'
else
  printf 'Open it with: open "%s"\n' "$APP"
fi
