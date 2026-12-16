#!/bin/bash
# Stream TwitchMods' [TWAB...] log lines live from a USB-connected iPhone into
# logs/latest.txt (the previous run is kept as logs/ios-log-<time>.txt).
#
#   ./ios-log.sh          -> [TWAB lines only
#   ./ios-log.sh --all    -> everything the Twitch process logs
#   ./ios-log.sh --wifi   -> over Wi-Fi: through tunneld if one is running,
#                            otherwise Apple's own Wi-Fi connection (Private
#                            Wi-Fi Address must be off for the home network)
#
# Stops when the phone disconnects (an app install does this); run it again.
set -uo pipefail
cd "$(dirname "$0")"
. ./_pmd.sh
mkdir -p logs
[ -s logs/latest.txt ] && mv logs/latest.txt "logs/ios-log-$(date -r logs/latest.txt +%Y%m%d-%H%M%S).txt"

args=(syslog live -pn Twitch)
all=0; wifi=0
for a in "$@"; do
  case "$a" in --all) all=1 ;; --wifi) wifi=1 ;; esac
done
[ "$all" = 1 ] || args+=(-m "[TWAB")
if [ "$wifi" = 1 ]; then
  # The UDID tunneld has a tunnel for (first one listed).
  udid=$(curl -s --max-time 5 http://127.0.0.1:49151/ | python -c "import sys,json;d=json.load(sys.stdin);print(next(iter(d),''))" 2>/dev/null)
  # No tunneld: the phone is listed over Wi-Fi by Apple Mobile Device Service
  # itself (needs Wi-Fi sync on and Private Wi-Fi Address off for that network),
  # so the plain connection works.
  [ -n "$udid" ] && args+=(--tunnel "$udid")
fi
echo "Writing logs/latest.txt"
# Colour codes stripped so the file reads cleanly.
"${PMD[@]}" "${args[@]}" | sed -u 's/\x1b\[[0-9;]*m//g' | tee logs/latest.txt
