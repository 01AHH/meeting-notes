#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/backend/agent_server.py" ]; then
  SERVER="$SCRIPT_DIR/backend/agent_server.py"
else
  SERVER="$SCRIPT_DIR/../backend/agent_server.py"
fi
for PYTHON in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  if [ -x "$PYTHON" ]; then
    export PYTHONDONTWRITEBYTECODE=1
    exec "$PYTHON" "$SERVER" "$@"
  fi
done
printf 'Python 3 is missing. Install with: brew install python\n' >&2
exit 1
