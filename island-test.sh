#!/usr/bin/env bash
# Usage: script/island-test.sh [output_dir]
# Full Dynamic Island test on the connected emulator (debuggable build). Saves screenshots and a
# report.txt with PASS / FAIL / INFO lines; screenshots are for looking at (layout, animation).
# See frameworks/base/packages/SystemUI/docs/dynamic-island.md
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ADB="$ROOT/out/host/linux-x86/bin/adb"
[ -x "$ADB" ] || ADB="$(command -v adb)"
OUT="${1:-$ROOT/out/island-test}"
mkdir -p "$OUT"
REPORT="$OUT/report.txt"
: > "$REPORT"

sh() { "$ADB" shell "$@" | tr -d '\r'; }
island() { "$ADB" shell cmd statusbar island "$@" >/dev/null; }
shot() { sleep "${2:-1.5}"; "$ADB" exec-out screencap -p > "$OUT/$1.png"; echo "  shot $1"; }
log() { echo "$*" | tee -a "$REPORT"; }
pass() { log "PASS  $*"; }
fail() { log "FAIL  $*"; }
info() { log "INFO  $*"; }
# window of the island: present or not, and its frame
island_window() { sh dumpsys window windows | grep -A25 "DynamicIsland" | head -40; }
has_island_window() { local out; out="$(sh dumpsys window windows)"; [[ "$out" == *"DynamicIsland"* ]]; }
sysui_pid() { sh pidof com.android.systemui; }
reset_state() {
    island clear; island off
    sh wm user-rotation free >/dev/null
    sh settings put system font_scale 1.0 >/dev/null
    sh cmd uimode night no >/dev/null
    sh dumpsys battery reset >/dev/null
}

"$ADB" wait-for-device
"$ADB" shell svc power stayon true
"$ADB" shell input keyevent KEYCODE_WAKEUP
"$ADB" shell wm dismiss-keyguard
"$ADB" shell input keyevent KEYCODE_HOME
reset_state
sleep 1
SYSUI_PID_START="$(sysui_pid)"
"$ADB" logcat -c
log "== Dynamic Island test, $(date) =="
log "build: $(sh getprop ro.build.fingerprint)"
log "display: $(sh wm size | tr '\n' ' ') $(sh wm density | tr '\n' ' ')"

# ---- 1. nothing shows by default
log "== 1. nothing shows while nothing happens (the island itself is on by default)"
shot 01-hidden-before
has_island_window && fail "island window exists while nothing is shown" || pass "no island window while idle"

# ---- 2. every source, compact and expanded
log "== 2. sources"
for type in calls media timer charging privacy notifications; do
    island demo "$type"
    shot "02-$type-compact"
    has_island_window && pass "$type: window added" || fail "$type: no island window"
    island expand
    shot "02-$type-expanded"
    island collapse
    island hide "$type"
done

# ---- 3. drop animation: frames right after the island starts, and after it goes away
log "== 3. drop animation (look at pop-*.png and away-*.png)"
island demo calls
for i in 1 2 3 4 5 6 7 8; do "$ADB" exec-out screencap -p > "$OUT/pop-$i.png"; done
island clear
for i in 1 2 3; do "$ADB" exec-out screencap -p > "$OUT/away-$i.png"; done
sleep 1
has_island_window && fail "window still there 1s after the last content went away" || pass "window removed after the exit animation"

# ---- 3b. sizes by content: small (charging) vs large (media with buttons) at each level
log "== 3b. levels: compact / peek / full, small and large content"
for type in charging media; do
    island demo "$type"
    sleep 6                      # the first peek is over, the pill is small again
    shot "3b-$type-compact" 0.5
    island peek
    shot "3b-$type-peek" 2.5
    island expand
    shot "3b-$type-full" 2.5
    island clear
    sleep 2
done

# ---- 3c. the drop: something new while the island is showing comes out on the right
log "== 3c. new item drop (look at drop-*.png: a small circle comes out of the pill on the right)"
island demo calls
sleep 4
island demo media
for i in 1 2 3 4 5 6 7 8; do "$ADB" exec-out screencap -p > "$OUT/drop-$i.png"; done
sleep 4
shot 3c-drop-gone 0.5
island clear
sleep 2

# ---- 3d. appearance: animation, width, height and position
log "== 3d. appearance values (debug override; Settings writes the real ones)"
for v in "70 100 100 0 0" "20 100 100 0 0" "100 100 100 0 0" "70 130 130 0 0" "70 80 90 0 0" "70 100 100 -20 0" "70 100 100 20 24"; do
    island appearance $v
    island demo calls
    sleep 6
    shot "3d-appearance-${v// /_}" 0.3
    island expand
    shot "3d-appearance-${v// /_}-full" 2.5
    island clear
    sleep 2
done
island appearance

# ---- 3e. portrait and landscape, with a changed appearance
log "== 3e. orientation"
island appearance 70 110 100 10 6
"$ADB" shell am start -a android.settings.SETTINGS >/dev/null; sleep 3      # the launcher cannot rotate
for rot in 0 1 2 3 0; do
    sh wm user-rotation lock $rot >/dev/null
    sleep 3
    island demo calls
    sleep 5
    shot "3e-rotation-$rot-rest" 0.3
    island expand
    shot "3e-rotation-$rot-full" 2.5
    island clear
    sleep 2
done
sh wm user-rotation free >/dev/null
"$ADB" shell input keyevent KEYCODE_HOME
island appearance

# ---- 4. priority and several at once
log "== 4. several at once"
for type in notifications charging media timer calls; do island demo "$type"; done
shot 04-multiple-compact
island expand
shot 04-multiple-expanded
island clear

# ---- 5. touches: island takes touches only on itself
log "== 5. touch handling"
island demo calls
sleep 1
"$ADB" shell input tap 540 140            # on the island: expands
shot 05-tap-expands
"$ADB" shell input swipe 540 330 540 40 150   # swipe up on the card: collapses
shot 05-swipe-collapses
# a swipe down from the status bar corner must reach the system, not the island window
"$ADB" shell input swipe 120 5 120 900 300
shot 05-shade-through-island-window
"$ADB" shell input keyevent KEYCODE_BACK
island expand
sleep 9.5
shot 05-auto-collapsed
has_island_window && info "auto-collapse: window still shown (collapsed, expected)"
island clear

# ---- 6. rotation: the window is made again for the new orientation
log "== 6. rotation"
island demo calls
"$ADB" shell am start -a android.settings.SETTINGS >/dev/null; sleep 3
sh wm user-rotation lock 1 >/dev/null
shot 06-landscape-compact 2.5
island expand
shot 06-landscape-expanded
sh wm user-rotation lock 0 >/dev/null
shot 06-portrait-again 2.5
sh wm user-rotation free >/dev/null
island clear

# ---- 7. screen off hides it, waking brings it back
log "== 7. screen off"
island demo timer
sleep 1
"$ADB" shell input keyevent KEYCODE_SLEEP
sleep 2
has_island_window && fail "island window present with the screen off" || pass "no island window with the screen off"
"$ADB" shell input keyevent KEYCODE_WAKEUP
sleep 2
shot 07-after-wake
has_island_window && pass "island back after waking" || fail "island not back after waking"
island clear

# ---- 8. lock screen, with and without a PIN
log "== 8. lock screen"
island demo calls; island demo media; island demo notifications
"$ADB" shell input keyevent KEYCODE_SLEEP; sleep 1; "$ADB" shell input keyevent KEYCODE_WAKEUP
shot 08-keyguard-no-pin 2.5
sh locksettings set-pin 1234 >/dev/null
"$ADB" shell input keyevent KEYCODE_SLEEP; sleep 1; "$ADB" shell input keyevent KEYCODE_WAKEUP
shot 08-keyguard-with-pin-no-notification-expected 2.5
info "with a PIN set the 'notifications' content must be absent in 08-keyguard-with-pin-*.png"
"$ADB" shell input keyevent KEYCODE_MENU
"$ADB" shell input text 1234; "$ADB" shell input keyevent KEYCODE_ENTER
sleep 2
sh locksettings clear --old 1234 >/dev/null
island clear

# ---- 9. real setting through Settings > Graphium > Dynamic Island (not the debug force)
log "== 9. Settings page and the real switches"
reset_state
"$ADB" shell am start -a android.settings.SETTINGS >/dev/null; sleep 3
"$ADB" shell input tap 540 1140; sleep 2.5            # Graphium
"$ADB" shell input swipe 540 1500 540 300 400; sleep 1
"$ADB" shell input swipe 540 1500 540 300 400; sleep 1.5
"$ADB" shell input tap 540 460; sleep 2.5             # Dynamic Island row (positions of the 1080x1920 emulator)
shot 09-settings-page-off 0.5
shot 09-settings-page-on 0.5     # the master switch is on by default
"$ADB" shell input keyevent KEYCODE_HOME

# ---- 10. real events through the real sources (needs the master switch on in Settings)
log "== 10. real sources"
sh dumpsys battery unplug >/dev/null
sh dumpsys battery set level 82 >/dev/null
sh dumpsys battery set ac 1 >/dev/null
shot 10-real-charging 1.0
info "charging: 10-real-charging.png (the master switch is on by default)"
sh dumpsys battery reset >/dev/null
sh am start -a android.intent.action.SET_TIMER --ei android.intent.extra.alarm.LENGTH 90 \
    --ez android.intent.extra.alarm.SKIP_UI true >/dev/null 2>&1
shot 10-real-timer 3
info "timer: Gclock timer notification; see 10-real-timer.png"
"$ADB" shell input keyevent KEYCODE_HOME

# ---- 11. other cutouts
log "== 11. cutouts"
for overlay in narrow wide tall double corner hole; do
    "$ADB" shell cmd overlay enable "com.android.internal.display.cutout.emulation.$overlay" >/dev/null 2>&1
    sleep 12                     # SystemUI reloads when the cutout changes
    island demo calls
    shot "11-cutout-$overlay-compact" 3
    island expand
    shot "11-cutout-$overlay-expanded"
    info "$overlay cutout: $(sh dumpsys window displays | grep -m1 'mDisplayCutout=' | grep -o 'boundingRect=.*' | cut -c1-90)"
    island clear
    "$ADB" shell cmd overlay disable "com.android.internal.display.cutout.emulation.$overlay" >/dev/null 2>&1
    sleep 2
done

# ---- 12. dark theme and large font
log "== 12. dark theme and large font"
sh cmd uimode night yes >/dev/null
island demo media
shot 12-dark-compact 2.5
island expand
shot 12-dark-expanded
island clear
sh cmd uimode night no >/dev/null
sh settings put system font_scale 1.5 >/dev/null
sleep 2
island demo media
island expand
shot 12-font-1.5-expanded 2.5
island clear
sh settings put system font_scale 1.0 >/dev/null

# ---- 13. accessibility
log "== 13. accessibility"
info "uiautomator only dumps the foreground app window, not overlays: check TalkBack by hand"

# ---- 14. stability
log "== 14. stability"
reset_state
SYSUI_PID_END="$(sysui_pid)"
[ "$SYSUI_PID_START" = "$SYSUI_PID_END" ] && pass "SystemUI did not restart (pid $SYSUI_PID_END)" \
    || fail "SystemUI restarted: $SYSUI_PID_START -> $SYSUI_PID_END"
"$ADB" logcat -d > "$OUT/logcat.txt"
if grep -E "FATAL EXCEPTION|ANR in" "$OUT/logcat.txt" >/dev/null; then
    fail "crash or ANR in the log:"; grep -E -A6 "FATAL EXCEPTION|ANR in" "$OUT/logcat.txt" | head -30 | tee -a "$REPORT"
else
    pass "no crash or ANR in the log"
fi
grep -i "DynamicIsland" "$OUT/logcat.txt" | grep -E " [EW] " | head -10 | sed 's/^/WARN  /' | tee -a "$REPORT"
info "SystemUI memory: $(sh dumpsys meminfo com.android.systemui | grep -m1 'TOTAL PSS' | tr -s ' ')"

log "== done; report in $REPORT, screenshots in $OUT =="
