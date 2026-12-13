#!/bin/bash
# Poll the iPhone's screen into screenshots/latest.png so Claude can look at
# it with the Read tool during a test session, without a human relaying
# "here's what I see" back and forth.
#
#   ./ios-screenshot-loop.sh          -> every 2s, latest.png only
#   ./ios-screenshot-loop.sh 1 20     -> every 1s, keep last 20 frames too
#
# First screenshot mounts the Developer Disk Image for the device's iOS
# version; pymobiledevice3 fetches and caches it automatically. See README.md.
set -uo pipefail

cd "$(dirname "$0")"
mkdir -p screenshots
INTERVAL="${1:-2}"
KEEP="${2:-0}"

. ./_pmd.sh

echo "Writing screenshots/latest.png every ${INTERVAL}s (ctrl-C to stop)"
n=0
while true; do
  TMP="screenshots/.tmp.png"
  if "${PMD[@]}" developer dvt screenshot "$TMP" >/dev/null 2>&1; then
    mv "$TMP" screenshots/latest.png
    if [ "$KEEP" -gt 0 ]; then
      n=$(( (n + 1) % KEEP ))
      cp screenshots/latest.png "screenshots/frame-$n.png"
    fi
  else
    echo "screenshot failed (device locked, or DDI not mounted yet)" >&2
  fi
  sleep "$INTERVAL"
done
