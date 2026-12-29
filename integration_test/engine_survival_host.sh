#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host driver for integration_test/engine_survival_device_test.dart: the
# 1.5.157 N10 proof that the Flutter engine outlives a destroyed Activity.
#
#   SERIAL=emulator-5554 integration_test/engine_survival_host.sh <scenario> <out-dir>
#
# scenario: home  - lease held, Home, wait, relaunch (proof A)
#           back  - lease held, Back, wait, relaunch (proof C)
#           idle  - no lease, Home, relaunch: handshake retirement (proof B)
#           save  - Hermes Save through DocumentsUI, which destroys the
#                   Activity; the result must land in the recreated one (D)
#
# The app under test must already be installed: the diagnostic package, built
# with the test above as its entrypoint. Emulator only. Don't keep activities must already be in
# effect: `settings put global always_finish_activities 1` only reaches the
# activity manager at boot (the Settings UI calls setAlwaysFinish), so set it
# and reboot the emulator first; every run checks the Activity was destroyed.
# The app is force-stopped before and after each run.
set -euo pipefail

ADB=${ADB:-$HOME/android-sdk/platform-tools/adb}
SERIAL=${SERIAL:-emulator-5554}
# The device-test guard admits only the separate diagnostic package, so the
# owner's app (com.marko.unboundchat) is never installed over or driven.
PKG=${PKG:-com.marko.unboundchat.researchdiagnostic}
ACTIVITY=$PKG/com.marko.unboundchat.MainActivity
AWAY_SECONDS=${AWAY_SECONDS:-15}
scenario=${1:?scenario: home|back|idle}
out=${2:?output directory}
mkdir -p "$out"
log="$out/${scenario}_host.txt"
: >"$log"

a() { "$ADB" -s "$SERIAL" "$@"; }
note() { echo "$(date +%H:%M:%S.%3N) $*" | tee -a "$log"; }
markers() { a logcat -d -v time -s flutter:I | grep 'P157_ENGINE' || true; }
wait_for() { # pattern seconds
  local deadline=$((SECONDS + $2))
  while ((SECONDS < deadline)); do
    if markers | grep -q -- "$1"; then return 0; fi
    sleep 1
  done
  return 1
}
wait_count() { # pattern count seconds
  local deadline=$((SECONDS + $3))
  while ((SECONDS < deadline)); do
    if (($(markers | grep -c -- "$1" || true) >= $2)); then return 0; fi
    sleep 1
  done
  return 1
}
fgs_running() {
  a shell dumpsys activity services "$PKG" |
    grep -A40 'flutter_foreground_task.service.ForegroundService' |
    grep -q 'isForeground=true'
}
cleanup() {
  a shell am force-stop "$PKG" || true
}
trap cleanup EXIT

hardware=$(a shell getprop ro.hardware | tr -d '\r')
case "$hardware" in
  ranchu | goldfish) ;;
  *) echo "refusing to run on a non-emulator device ($hardware)" >&2; exit 2 ;;
esac

case "$scenario" in
  home) key=KEYCODE_HOME; route=/p157/lease; ready='phase=lease_held' ;;
  back) key=KEYCODE_BACK; route=/p157/lease; ready='phase=lease_held' ;;
  idle) key=KEYCODE_HOME; route=/; ready='phase=idle_ready' ;;
  save) key=none; route=/p157/save; ready='phase=save_picker_open' ;;
  *) echo "unknown scenario $scenario" >&2; exit 2 ;;
esac

# Prints "x y" for the centre of the first clickable, enabled node whose text
# or content description matches; the dump is device data, parsed as data.
node_centre() { # xml-file regex
  python3 -I -c '
import re, sys, xml.etree.ElementTree as ET
pattern = re.compile(sys.argv[2], re.I)
for node in ET.parse(sys.argv[1]).iter("node"):
    label = node.get("text") or node.get("content-desc") or ""
    if pattern.fullmatch(label) and node.get("enabled") == "true":
        x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.get("bounds")))
        print((x1 + x2) // 2, (y1 + y2) // 2)
        break
' "$1" "$2"
}
ui_dump() { # local-file
  a shell uiautomator dump /sdcard/p157_ui.xml >/dev/null
  a pull /sdcard/p157_ui.xml "$1" >/dev/null
}
top_activity() {
  a shell dumpsys activity activities | grep -m1 -E 'topResumedActivity|mResumedActivity' | tr -d '\r'
}
save_through_documentsui() {
  local deadline=$((SECONDS + 60))
  until top_activity | grep -q documentsui; do
    ((SECONDS < deadline)) || { note "FAIL documentsui_never_on_top top=$(top_activity)"; return 1; }
    sleep 1
  done
  note "documentsui on top: $(top_activity)"
  sleep 4
  a shell dumpsys activity activities | grep -E "$PKG|state=|finishing=" |
    grep -B1 -A1 'MainActivity' >"$out/save_activities_while_picker.txt" || true
  note "activity records while picker open: $(tr '\n' ' ' <"$out/save_activities_while_picker.txt" | cut -c1-400)"
  local xml="$out/save_ui.xml" at
  ui_dump "$xml"
  at=$(node_centre "$xml" 'save') || true
  if [[ -z "$at" ]]; then
    # Some roots (Recent) cannot take a new file; open Downloads first.
    at=$(node_centre "$xml" 'show roots') || true
    [[ -n "$at" ]] && { a shell input tap $at; sleep 2; ui_dump "$xml"; }
    at=$(node_centre "$xml" 'downloads?') || true
    [[ -n "$at" ]] && { a shell input tap $at; sleep 3; ui_dump "$xml"; }
    at=$(node_centre "$xml" 'save') || true
  fi
  [[ -n "$at" ]] || { note "FAIL no_save_button"; return 1; }
  note "tap SAVE at $at"
  a shell input tap $at
}

a shell am force-stop "$PKG"
a shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null || true
a logcat -b all -c
note "scenario=$scenario always_finish_activities=$(a shell settings get global always_finish_activities | tr -d '\r')"
a shell am start -W -n "$ACTIVITY" --es route "$route" >>"$log"
wait_for "$ready" 180 || { note "FAIL never_ready"; markers >>"$log"; exit 1; }
pid=$(a shell pidof "$PKG" | tr -d '\r')
note "ready pid=$pid fgs=$(fgs_running && echo yes || echo no)"

if [[ "$scenario" == save ]]; then
  save_through_documentsui || true
  wait_for 'phase=save_done' 90 || true
  sleep 3
  saved_name=$(markers | grep -o 'name=p157_save_[0-9a-f]*\.txt' | head -1 | cut -d= -f2)
  note "download listing: $(a shell ls -l /sdcard/Download/ 2>/dev/null | grep p157_save | tr '\n' ' ')"
  [[ -n "$saved_name" ]] && note "saved content: $(a shell cat "/sdcard/Download/$saved_name" 2>/dev/null | tr '\n' ' ')"
  a logcat -d -v time >"$out/save_logcat_full.txt"
  a logcat -d -b events -v time | grep -E 'wm_(on_create|on_stop|on_destroy|destroy_activity|finish_activity).*(unboundchat|documentsui)' >"$out/save_events_excerpt.txt" || true
  grep -E 'P157_ENGINE|StreamingEngine|FlutterJNI|HermesMediaExport|FATAL|AndroidRuntime|documentsui.*(START|finish)|ActivityTaskManager.*(unboundchat|documentsui)' \
    "$out/save_logcat_full.txt" | grep -v 'VRI\[' >"$out/save_logcat_excerpt.txt" || true
  starts=$(markers | grep -c 'phase=save_picker_open' || true)
  done_ok=$(markers | grep -c 'result=saved hostDestroyed=true' || true)
  passed=$(markers | grep -c 'result=pass' || true)
  content_ok=no
  [[ -n "$saved_name" ]] && a shell cat "/sdcard/Download/$saved_name" 2>/dev/null | grep -q 'p157 save proof' && content_ok=yes
  note "summary starts=$starts saved_after_host_destroyed=$done_ok passed=$passed file_content_ok=$content_ok"
  verdict=FAIL
  [[ "$starts" == 1 && "$done_ok" == 1 && "$passed" == 1 && "$content_ok" == yes ]] && verdict=PASS
  note "verdict=$verdict"
  [[ "$verdict" == PASS ]]
  exit $?
fi

note "press $key"
a shell input keyevent "$key"
sleep 3
a shell dumpsys activity activities | grep -E "$PKG|state=|finishing=" |
  grep -B1 -A1 'MainActivity' >"$out/${scenario}_activities_after_${key}.txt" || true
note "activity records after $key: $(tr '\n' ' ' <"$out/${scenario}_activities_after_${key}.txt" | cut -c1-400)"
destroyed() {
  a logcat -d -b events -v time | grep -E 'wm_on_destroy_called.*com.marko.unboundchat.MainActivity' || true
}
for ((t = 0; t < 20; t++)); do
  [[ -n "$(destroyed)" ]] && break
  sleep 1
done
destroyed=no
[[ -n "$(destroyed)" ]] && destroyed=yes
note "activity destroyed=$destroyed $(destroyed | tr '\n' ' ')"

fgs_ok=yes
pid_ok=yes
for ((t = 3; t < AWAY_SECONDS; t += 3)); do
  now_pid=$(a shell pidof "$PKG" | tr -d '\r' || true)
  if fgs_running; then fgs=yes; else fgs=no; fgs_ok=no; fi
  [[ "$now_pid" == "$pid" ]] || pid_ok=no
  note "away t=${t}s pid=$now_pid fgs=$fgs"
  sleep 3
done

note "relaunch"
a shell am start -W -n "$ACTIVITY" >>"$log"
if [[ "$scenario" == idle ]]; then
  wait_count 'phase=idle_ready' 2 180 || true
  sleep 8
else
  wait_for 'result=pass' 120 || true
  sleep 2
fi
final_pid=$(a shell pidof "$PKG" | tr -d '\r' || true)

a logcat -d -v time >"$out/${scenario}_logcat_full.txt"
a logcat -d -b events -v time | grep -E 'wm_(on_create|on_stop|on_destroy|destroy_activity|finish_activity).*unboundchat' >"$out/${scenario}_events_excerpt.txt" || true
grep -E 'P157_ENGINE|StreamingEngine|FlutterJNI|HermesMediaExport|FATAL|AndroidRuntime|flutter_foreground_task|ForegroundService|MainActivity' \
  "$out/${scenario}_logcat_full.txt" | grep -v 'VRI\[' >"$out/${scenario}_logcat_excerpt.txt" || true

ready_runs=$(markers | grep -c -- "$ready" || true)
starts=$(markers | grep -cE 'phase=(lease_held|idle_ready)' || true)
detached_jni=$(grep -c 'FlutterJNI was detached.*streaming_engine' "$out/${scenario}_logcat_full.txt" || true)
timed_out=$(grep -c 'engine_prepare_destroy_timed_out' "$out/${scenario}_logcat_full.txt" || true)
retired=$(grep -c 'StreamingEngine.*engine_retired' "$out/${scenario}_logcat_full.txt" || true)
crashes=$(grep -c 'FATAL EXCEPTION' "$out/${scenario}_logcat_full.txt" || true)
passed=$(markers | grep -c 'result=pass' || true)
note "summary activity_destroyed=$destroyed starts=$starts ready_runs=$ready_runs passed=$passed pid=$pid final_pid=$final_pid pid_stable=$pid_ok fgs_whole_time=$fgs_ok detached_jni_streaming=$detached_jni prepare_timed_out=$timed_out engine_retired=$retired crashes=$crashes"

verdict=FAIL
if [[ "$scenario" == idle ]]; then
  [[ "$destroyed" == yes && "$starts" == 2 && "$retired" -ge 1 && "$detached_jni" == 0 && "$timed_out" == 0 && "$crashes" == 0 && "$passed" == 0 ]] && verdict=PASS
else
  [[ "$destroyed" == yes && "$starts" == 1 && "$passed" == 1 && "$pid_ok" == yes && "$fgs_ok" == yes && "$detached_jni" == 0 && "$timed_out" == 0 && "$crashes" == 0 ]] && verdict=PASS
fi
note "verdict=$verdict"
[[ "$verdict" == PASS ]]
