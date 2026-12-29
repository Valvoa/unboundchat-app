#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""
Take a screenshot of the unboundchat macOS app window.

Workflow:
1. Find window bounds via Quartz CGWindowList (no permissions needed)
2. Take full screen capture via `screencapture -x`
3. Crop to the window bounds with sips (Retina 2x → physical px)
4. Optionally resize to a Mac App Store accepted dimension
5. Save to ~/Desktop/

Usage:
    python3 scripts/macos_screenshot.py            # crop only
    python3 scripts/macos_screenshot.py --fit      # also resize to nearest valid Apple size
    python3 scripts/macos_screenshot.py --name foo
"""

import argparse
import subprocess
import sys
import time
from pathlib import Path

from Quartz import (
    CGWindowListCopyWindowInfo,
    kCGWindowListOptionOnScreenOnly,
    kCGNullWindowID,
)

# Mac App Store accepted screenshot file sizes (physical pixels)
APPLE_MAC_SIZES = [
    (1280, 800),
    (1440, 900),
    (2560, 1600),
    (2880, 1800),
]


def find_window():
    """Return (window_id, x, y, width, height) for the main unboundchat window."""
    windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly, kCGNullWindowID
    )
    candidates = []
    for w in windows:
        owner = w.get("kCGWindowOwnerName", "")
        if "unboundchat" in owner.lower():
            bounds = w.get("kCGWindowBounds", {})
            wid = w.get("kCGWindowNumber")
            x = int(bounds.get("X", 0))
            y = int(bounds.get("Y", 0))
            width = int(bounds.get("Width", 0))
            height = int(bounds.get("Height", 0))
            if width >= 200 and height >= 200:
                candidates.append((wid, x, y, width, height))
    if not candidates:
        return None
    candidates.sort(key=lambda c: c[3] * c[4], reverse=True)
    return candidates[0]


def get_png_dims(path: Path) -> tuple:
    out = subprocess.run(
        ["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
        capture_output=True, text=True,
    ).stdout
    dims = [int(line.split()[1]) for line in out.splitlines() if "pixel" in line]
    return tuple(dims) if len(dims) == 2 else None


def find_nearest_apple_size(width: int, height: int) -> tuple:
    """Find the closest Apple size, preferring exact aspect 16:10 matches."""
    target_aspect = 1.6  # 16:10
    actual_aspect = width / height
    # Pick the size whose aspect is closest AND that fits the smaller dimension
    best = None
    best_score = float("inf")
    for w, h in APPLE_MAC_SIZES:
        size_aspect = w / h
        # Score: aspect difference + dimension distance penalty
        score = abs(size_aspect - actual_aspect) * 10 + abs(w - width) / 1000
        if score < best_score:
            best_score = score
            best = (w, h)
    return best


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--name", default=None)
    p.add_argument("--fit", action="store_true",
                   help="Resize to nearest Mac App Store accepted size")
    args = p.parse_args()

    win = find_window()
    if win is None:
        sys.exit("ERROR: No unboundchat window found. Is the app running?")
    wid, lx, ly, lw, lh = win
    print(f"Window logical: {lw}x{lh} at ({lx}, {ly})")

    suffix = args.name or time.strftime("%H%M%S")
    desktop = Path.home() / "Desktop"
    full = Path("/tmp") / f"unboundchat-fullscreen-{suffix}.png"
    out = desktop / f"UnboundChat-macos-{suffix}.png"

    # 1) full screen capture
    subprocess.run(["screencapture", "-x", "-t", "png", str(full)], check=True)
    full_dims = get_png_dims(full)
    if not full_dims:
        sys.exit("Failed to read fullscreen dimensions")
    fw, fh = full_dims
    print(f"Fullscreen: {fw}x{fh}")

    # 2) Compute Retina scale factor (2 on Retina, 1 otherwise)
    # Logical screen reported by Quartz vs physical pixels.
    # The unboundchat window's logical bounds (lx, ly, lw, lh) need to be
    # multiplied by the scale factor to get physical pixel coordinates.
    # We can derive scale from screen size: e.g., 5120/2560 = 2.0
    # Look up logical screen via Quartz instead.
    # Easiest: assume scale = round(fw / logical_screen_width).
    # We don't have logical_screen_width directly here, so derive from
    # NSScreen via a tiny osascript fallback, or just hardcode 2.
    # For modern Macs we can safely assume 2.0 since the VM reports 5120x2880
    # for a 2560x1440 logical screen.
    scale = round(fw / 2560) if fw >= 2560 else 1  # cloud Mac VM is 2560 logical
    print(f"Retina scale: {scale}x")

    # 3) Crop to window bounds (in physical px)
    px = lx * scale
    py = ly * scale
    pw = lw * scale
    ph = lh * scale
    print(f"Crop: {pw}x{ph} at ({px}, {py}) physical px")

    subprocess.run([
        "sips",
        "-c", str(ph), str(pw),  # height, width
        "--cropOffset", str(py), str(px),
        str(full),
        "--out", str(out),
    ], check=True, capture_output=True)

    # Verify the crop dims
    cropped_dims = get_png_dims(out)
    print(f"Cropped: {cropped_dims[0]}x{cropped_dims[1]}")

    # 4) Optional fit-to-Apple-size
    if args.fit:
        target_w, target_h = find_nearest_apple_size(*cropped_dims)
        print(f"Resizing to {target_w}x{target_h}...")
        subprocess.run([
            "sips",
            "-z", str(target_h), str(target_w),
            str(out),
        ], check=True, capture_output=True)
        final_dims = get_png_dims(out)
        print(f"Final: {final_dims[0]}x{final_dims[1]}")

    # cleanup tmp fullscreen
    full.unlink()
    print(f"Saved: {out.name}")


if __name__ == "__main__":
    main()
