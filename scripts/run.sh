#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP="$PROJECT_DIR/dist/Meeting Notes.app"
if [ ! -x "$APP/Contents/MacOS/MeetingNotes" ]; then
  "$PROJECT_DIR/scripts/build.sh"
fi
# Launch directly so MEETING_NOTES_ENV / MEETING_NOTES_DIR overrides are inherited.
exec "$APP/Contents/MacOS/MeetingNotes"
