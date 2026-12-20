#!/usr/bin/env bash
# stumpnet: worker-side inbox watcher.
# Blocks until inbox/ has a new valid request (or STOP), prints it, and exits.
# Polls every 15s while root LOOP_ON is valid, else every 60s (WATCH_ON_S, WATCH_OFF_S).
# Setup: docs/GUIDE.md Step 6. Next step for the worker: scripts/worker_respond.py.
set -uo pipefail

# Mailbox root: $MAILBOX_ROOT if set, otherwise the directory this script lives in.
D="${MAILBOX_ROOT:-$(cd "$(dirname "$0")" && pwd)}"
touch "$D/seen.txt"
# Poll intervals in seconds (defaults from the guide: 15 while the loop is on, 60 otherwise).
WATCH_ON_S="${WATCH_ON_S:-15}"
WATCH_OFF_S="${WATCH_OFF_S:-60}"
RE='^[0-9]{8}T[0-9]{6}Z_[A-Za-z0-9_-]{3,40}\.json$'
last=""

while true; do
  [ -e "$D/inbox/STOP" ] && { echo "STOP present in inbox"; exit 0; }
  st=$(MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py" 2>/dev/null || echo "OFF error")
  [ -n "$last" ] && [ "${st%% *}" != "${last%% *}" ] && echo "LOOP_STATE $st"
  last="$st"

  new=$(
    find "$D/inbox" -maxdepth 1 -type f -size -17k -printf '%f\n' 2>/dev/null \
      | grep -E "$RE" \
      | sort \
      | grep -vxF -f "$D/seen.txt" || true
  )
  if [ -n "$new" ]; then
    echo "LOOP_STATE $st"
    echo "$new" | sed 's/^/NEW_REQUEST /'
    exit 0
  fi

  case "$st" in
    ON*) sleep "$WATCH_ON_S" ;;
    *)   sleep "$WATCH_OFF_S" ;;
  esac
done
