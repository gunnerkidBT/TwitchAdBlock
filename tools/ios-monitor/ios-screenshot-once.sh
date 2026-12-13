#!/bin/bash
# Single screenshot, right now. ./ios-screenshot-once.sh [outfile]
set -euo pipefail
cd "$(dirname "$0")"
. ./_pmd.sh
mkdir -p screenshots
OUT="${1:-screenshots/latest.png}"
"${PMD[@]}" developer dvt screenshot "$OUT" >/dev/null
echo "$OUT"
