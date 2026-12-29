#!/bin/bash
# SPDX-License-Identifier: MIT
# Run UnboundChat on macOS
# Usage: ./scripts/run_macos.sh [--release] [--build]
#   --release  Run the release build (default: debug with hot reload)
#   --build    Build before running (for release mode)

set -euo pipefail
eval "$(/opt/homebrew/bin/brew shellenv)" 2>/dev/null || true

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

RELEASE=false
BUILD=false

for arg in "$@"; do
  case $arg in
    --release) RELEASE=true ;;
    --build) BUILD=true ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

if [ "$RELEASE" = true ]; then
  APP_PATH="$PROJECT_ROOT/build/macos/Build/Products/Release/unboundchat.app"

  if [ "$BUILD" = true ] || [ ! -d "$APP_PATH" ]; then
    echo "Building macOS release..."
    "$PROJECT_ROOT/scripts/build_macos.sh" --skip-clean
  fi

  if [ ! -d "$APP_PATH" ]; then
    echo "ERROR: Release app not found at $APP_PATH"
    echo "Run: ./scripts/build_macos.sh"
    exit 1
  fi

  echo "Launching macOS release build..."
  open "$APP_PATH"
else
  echo "Starting macOS debug (hot reload enabled)..."
  echo "Press 'r' for hot reload, 'R' for hot restart, 'q' to quit"
  echo ""
  env -u SENTRY_AUTH_TOKEN flutter run -d macos
fi
