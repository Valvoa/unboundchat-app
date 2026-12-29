#!/bin/bash
# SPDX-License-Identifier: MIT
# Resize the running unboundchat macOS window to a Mac App Store
# screenshot size (default 1280x800 logical pixels → 2560x1600 file
# pixels on Retina). Usage:
#   ./scripts/resize_macos_window.sh           # 1280x800
#   ./scripts/resize_macos_window.sh 1440 900  # custom size

set -euo pipefail

W="${1:-1280}"
H="${2:-800}"

osascript <<EOF
tell application "System Events"
  set targetProcess to first process whose name is "unboundchat"
  tell targetProcess
    set position of front window to {100, 100}
    set size of front window to {$W, $H}
  end tell
end tell
EOF

echo "Window resized to ${W}x${H} logical pixels"
echo "On Retina display, screenshots will be $((W*2))x$((H*2))"
