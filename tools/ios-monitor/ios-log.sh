#!/bin/bash
# Stream TwitchMods' [TWAB...] log lines live from a USB-connected iPhone into
# logs/latest.txt (the previous run is kept as logs/ios-log-<time>.txt).
#
#   ./ios-log.sh          -> [TWAB lines only
#   ./ios-log.sh --all    -> everything the Twitch process logs
#
# Stops when the phone disconnects (an app install does this); run it again.
set -uo pipefail
cd "$(dirname "$0")"
. ./_pmd.sh
mkdir -p logs
[ -s logs/latest.txt ] && mv logs/latest.txt "logs/ios-log-$(date -r logs/latest.txt +%Y%m%d-%H%M%S).txt"

args=(syslog live -pn Twitch)
[ "${1:-}" = "--all" ] || args+=(-m "[TWAB")
echo "Writing logs/latest.txt"
# Colour codes stripped so the file reads cleanly.
"${PMD[@]}" "${args[@]}" | sed -u 's/\x1b\[[0-9;]*m//g' | tee logs/latest.txt
