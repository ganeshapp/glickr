#!/usr/bin/env bash
# On a fresh CI runner, verify that the packaged app reaches Dart startup
# and opens its last Hive box. No account or GitHub access is needed.
set -euo pipefail
log="$RUNNER_TEMP/glickr-startup.log"
"$1" >"$log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT

for attempt in {1..30}; do
  sleep 1
  kill -0 "$pid" 2>/dev/null || break
  if [[ -f "$2/com.glickr.glickr/album_drafts.hive" ]]; then
    sleep 3
    if kill -0 "$pid" 2>/dev/null && ! grep -q 'Unhandled Exception' "$log"; then
      echo "Glickr opened its local storage and stayed running."
      exit 0
    fi
    break
  fi
done
cat "$log"
exit 1
