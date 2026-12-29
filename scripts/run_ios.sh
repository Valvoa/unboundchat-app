#!/bin/bash
# SPDX-License-Identifier: MIT
# Run UnboundChat on iOS Simulator
# Usage: ./scripts/run_ios.sh [--device <name>] [--list]
#   --device <name>  Specify simulator (default: first available iPhone)
#   --list           List available simulators

set -euo pipefail
eval "$(/opt/homebrew/bin/brew shellenv)" 2>/dev/null || true

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

DEVICE_NAME=""
LIST_ONLY=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --device) DEVICE_NAME="$2"; shift 2 ;;
    --list) LIST_ONLY=true; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

# List available simulators
if [ "$LIST_ONLY" = true ]; then
  echo "Available iOS Simulators:"
  xcrun simctl list devices available | grep -E "iPhone|iPad"
  exit 0
fi

# Find a simulator
if [ -z "$DEVICE_NAME" ]; then
  # Get first available iPhone simulator
  DEVICE_ID=$(xcrun simctl list devices available -j | python3 -c "
import json, sys
data = json.load(sys.stdin)
for runtime, devices in data['devices'].items():
    if 'iOS' in runtime:
        for d in devices:
            if 'iPhone' in d['name'] and d['isAvailable']:
                print(d['udid'])
                sys.exit(0)
" 2>/dev/null || echo "")

  if [ -z "$DEVICE_ID" ]; then
    echo "ERROR: No iPhone simulator found."
    echo "Run: ./scripts/run_ios.sh --list"
    exit 1
  fi
  DEVICE_NAME=$(xcrun simctl list devices available | grep "$DEVICE_ID" | sed 's/ (.*//' | xargs)
else
  DEVICE_ID=$(xcrun simctl list devices available -j | python3 -c "
import json, sys
name = '$DEVICE_NAME'
data = json.load(sys.stdin)
for runtime, devices in data['devices'].items():
    if 'iOS' in runtime:
        for d in devices:
            if name.lower() in d['name'].lower() and d['isAvailable']:
                print(d['udid'])
                sys.exit(0)
" 2>/dev/null || echo "")

  if [ -z "$DEVICE_ID" ]; then
    echo "ERROR: Simulator '$DEVICE_NAME' not found."
    echo "Run: ./scripts/run_ios.sh --list"
    exit 1
  fi
fi

echo "Using simulator: $DEVICE_NAME ($DEVICE_ID)"

# Boot simulator if needed
STATE=$(xcrun simctl list devices | grep "$DEVICE_ID" | grep -o "(Booted)" || echo "")
if [ -z "$STATE" ]; then
  echo "Booting simulator..."
  xcrun simctl boot "$DEVICE_ID"
  open -a Simulator
  sleep 2
fi

echo "Starting iOS debug (hot reload enabled)..."
echo "Press 'r' for hot reload, 'R' for hot restart, 'q' to quit"
echo ""
env -u SENTRY_AUTH_TOKEN flutter run -d "$DEVICE_ID"
