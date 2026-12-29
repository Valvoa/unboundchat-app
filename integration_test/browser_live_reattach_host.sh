#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host driver for integration_test/browser_live_reattach_device_test.dart: the
# 1.5.158 N18 proof that the agent browser live view repaints, on the same
# session and without a new navigation, after Android destroys and recreates
# its Activity around the retained engine.
#
#   SERIAL=emulator-5554 integration_test/browser_live_reattach_host.sh <out-dir>
#
# The app under test must already be installed: the diagnostic package, built
# with the test above as its entrypoint. Emulator only. Don't keep activities
# must already be in effect (`settings put global always_finish_activities 1`
# reaches the activity manager only at boot, so set it and reboot first); the
# run checks that the Activity really was destroyed. The app is force-stopped
# before and after the run.
set -euo pipefail

ADB=${ADB:-$HOME/android-sdk/platform-tools/adb}
SERIAL=${SERIAL:-emulator-5554}
# The device-test guard admits only the separate diagnostic package, so the
# owner's app (com.marko.unboundchat) is never installed over or driven.
PKG=${PKG:-com.marko.unboundchat.researchdiagnostic}
ACTIVITY=$PKG/com.marko.unboundchat.MainActivity
AWAY_SECONDS=${AWAY_SECONDS:-6}
out=${1:?output directory}
mkdir -p "$out"
log="$out/host.txt"
: >"$log"

a() { "$ADB" -s "$SERIAL" "$@"; }
note() { echo "$(date +%H:%M:%S.%3N) $*" | tee -a "$log"; }
markers() { a logcat -d -v time -s flutter:I | grep 'P158_LIVE' || true; }
wait_for() { # pattern seconds
  local deadline=$((SECONDS + $2))
  while ((SECONDS < deadline)); do
    if markers | grep -q -- "$1"; then return 0; fi
    sleep 0.5
  done
  return 1
}
cleanup() { a shell am force-stop "$PKG" || true; }
trap cleanup EXIT

hardware=$(a shell getprop ro.hardware | tr -d '\r')
case "$hardware" in
  ranchu | goldfish) ;;
  *) echo "refusing to run on a non-emulator device ($hardware)" >&2; exit 2 ;;
esac

# Prints the colour name at the centre of the live view in a raw capture,
# and stores a PNG copy. The capture is device data, parsed as data.
shot() { # name
  local raw="$out/$1.raw"
  a exec-out screencap >"$raw"
  python3 -I - "$raw" "$out/$1.png" <<'PY'
import struct, sys, zlib
raw = open(sys.argv[1], "rb").read()
w, h = struct.unpack_from("<II", raw, 0)
header = len(raw) - w * h * 4
pixels = raw[header:]
def at(x, y):
    i = (y * w + x) * 4
    return pixels[i], pixels[i + 1], pixels[i + 2]
def name(r, g, b):
    if r > 170 and g < 110 and 80 < b < 200: return "red"
    if r < 80 and g > 120 and 60 < b < 160: return "green"
    if r < 100 and g < 140 and b > 200: return "blue"
    if r < 40 and g < 40 and b < 40: return "dark"
    return "other"
samples = [at(w // 2, h * y // 10) for y in (4, 5, 6, 7)]
names = sorted({name(*s) for s in samples})
rows = b"".join(b"\0" + pixels[y * w * 4:(y + 1) * w * 4] for y in range(h))
png = b"\x89PNG\r\n\x1a\n"
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
png += chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b"")
open(sys.argv[2], "wb").write(png)
print(names[0] if len(names) == 1 else "mixed:" + "+".join(names), " ".join("%d,%d,%d" % s for s in samples))
PY
  rm -f "$raw"
}

a shell am force-stop "$PKG"
a shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null || true
a logcat -b all -c
note "always_finish_activities=$(a shell settings get global always_finish_activities | tr -d '\r') webview=$(a shell dumpsys webviewupdate | grep -m1 'Current WebView package' | tr -d '\r')"
a shell am start -W -n "$ACTIVITY" >>"$log"
wait_for 'phase=live_ready' 180 || { note "FAIL never_ready"; markers >>"$log"; exit 1; }
pid=$(a shell pidof "$PKG" | tr -d '\r')
before=$(shot before_home)
note "before Home pid=$pid live_view=$before"

note "press Home"
a shell input keyevent KEYCODE_HOME
destroyed() {
  a logcat -d -b events -v time | grep -E 'wm_on_destroy_called.*com.marko.unboundchat.MainActivity' || true
}
for ((t = 0; t < 20; t++)); do
  [[ -n "$(destroyed)" ]] && break
  sleep 1
done
destroyed=no
[[ -n "$(destroyed)" ]] && destroyed=yes
note "activity destroyed=$destroyed"
sleep "$AWAY_SECONDS"

note "relaunch"
start_ms=$(date +%s%3N)
a shell am start -W -n "$ACTIVITY" >>"$log"
shown_ms=$(date +%s%3N)
note "am start returned after $((shown_ms - start_ms)) ms"
painted_within_2s=no
first_painted_ms=-1
for i in 1 2 3 4; do
  sleep 0.5
  colour=$(shot "after_return_${i}")
  elapsed=$(($(date +%s%3N) - shown_ms))
  note "after return +${elapsed}ms live_view=$colour"
  if [[ "$colour" == red* && "$painted_within_2s" == no && $elapsed -le 2500 ]]; then
    painted_within_2s=yes
    first_painted_ms=$elapsed
  fi
done
sleep 3
late=$(shot after_return_5s)
note "after return +5s live_view=$late"

wait_for 'phase=green' 60 || note "no phase=green marker"
sleep 1
green=$(shot after_green_load)
note "after green load live_view=$green"
wait_for 'phase=reopened' 90 || note "no phase=reopened marker"
sleep 1
reopened=$(shot after_reopen)
note "after reopen live_view=$reopened"
wait_for 'result=pass' 60 || true
sleep 1
final_pid=$(a shell pidof "$PKG" | tr -d '\r' || true)

a logcat -d -v time >"$out/logcat_full.txt"
a logcat -d -b events -v time | grep -E 'wm_(on_create|on_stop|on_destroy|destroy_activity|finish_activity).*unboundchat' >"$out/events_excerpt.txt" || true
grep -E 'P158_LIVE|StreamingEngine|FlutterJNI|InAppWebView|FATAL|AndroidRuntime|MainActivity' \
  "$out/logcat_full.txt" | grep -v 'VRI\[' >"$out/logcat_excerpt.txt" || true

crashes=$(grep -c 'FATAL EXCEPTION' "$out/logcat_full.txt" || true)
passed=$(markers | grep -c 'result=pass' || true)
callbacks=$(markers | grep -oE 'phase=(green|blue) callbacks=[a-z]+' | tr '\n' ' ')
note "summary destroyed=$destroyed before=$before painted_within_2s=$painted_within_2s first_painted_ms=$first_painted_ms late=$late green=$green reopened=$reopened callbacks=[$callbacks] passed=$passed pid=$pid final_pid=$final_pid crashes=$crashes"

verdict=FAIL
if [[ "$destroyed" == yes && "$before" == red* && "$painted_within_2s" == yes && "$green" == green* && "$passed" == 1 && "$pid" == "$final_pid" && "$crashes" == 0 ]]; then
  verdict=PASS
fi
note "verdict=$verdict"
[[ "$verdict" == PASS ]]
