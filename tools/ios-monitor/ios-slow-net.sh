#!/bin/bash
# Simulate a slow connection on the phone (Developer Mode must be on).
#   ./ios-slow-net.sh                 -> SlowNetworkDSL (2 Mbps down)
#   ./ios-slow-net.sh <profile>       -> any profile from: ./ios-slow-net.sh list
#   ./ios-slow-net.sh off             -> clear whatever is active
# Lasts while this runs; Ctrl-C (or a phone disconnect, e.g. installing the
# app) clears it, so start it again after every install.
set -uo pipefail
cd "$(dirname "$0")"
. ./_pmd.sh
if [ "${1:-}" = "list" ]; then "${PMD[@]}" developer dvt condition list; exit; fi
if [ "${1:-}" = "off" ]; then "${PMD[@]}" developer dvt condition clear; exit; fi
# 'condition set' quits at once if stdin closes; hold it open.
tail -f /dev/null | "${PMD[@]}" developer dvt condition set "${1:-SlowNetworkDSL}"
