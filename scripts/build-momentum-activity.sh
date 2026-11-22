#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/MomentumAgent/bin"
mkdir -p "$BIN"
TEMP="$(mktemp "$BIN/.activity-build.XXXXXX")"
trap 'rm -f "$TEMP"' EXIT
/usr/bin/swiftc "$ROOT/MomentumAgent/activity_probe.swift" -o "$TEMP"
chmod 700 "$TEMP"
mv -f "$TEMP" "$BIN/momentum-activity"
printf 'Built read-only activity probe: %s\n' "$BIN/momentum-activity"
