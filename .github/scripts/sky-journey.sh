#!/bin/sh
# Deterministic end-to-end journey on a booted emulator.
#
#   sky-journey.sh <evidence-dir> <debug-apk> [release-apk]
#
# 1. installs the debug APK and launches it with a frozen clock (2026-10-14 05:00 UTC), a fixed
#    observer (Vancouver) and a fixed pose (east, 35° up) in map mode;
# 2. asserts through `android layout` that the HUD shows that pose and that the satellites loaded;
# 3. opens the Objects and Settings tabs through the launch extra and asserts their content;
# 4. if a release APK is given, installs it, launches it and checks the process survives.
set -eu
OUT="$1"; DEBUG_APK="$2"; RELEASE_APK="${3:-}"
PKG=com.jpcottin.skylens
mkdir -p "$OUT"
# adb follows ANDROID_SERIAL by itself; `android layout` needs the serial spelled out when more
# than one device is attached (a local run next to other emulators).
LAYOUT_DEVICE="${ANDROID_SERIAL:+--device=$ANDROID_SERIAL}"

# A loaded runner's emulator drops its adb connection now and then (`adb: device offline`)
# and is back within seconds; every phase waits for it rather than failing on the first
# command that meets the gap. Polls up to 60 s.
wait_online() {
  for _ in $(seq 1 30); do
    [ "$(adb get-state 2>/dev/null | tr -d '\r')" = "device" ] && return 0
    sleep 2
  done
  echo "ERROR: device still offline after 60 s"; adb devices; return 1
}

# An "isn't responding" dialog from another app (the launcher, on a loaded runner) can
# come up over the app after the launch, whatever hide_error_dialogs says, and then the
# layout holds nothing but the dialog. Press its Wait button and look again.
dismiss_anr() {
  # $1 = layout json
  c=$(grep -oE '"text": ?"Wait"[^{}]*"center": ?"\[[0-9]+,[0-9]+\]"' "$1" | grep -oE '[0-9]+,[0-9]+' | tail -1)
  [ -n "$c" ] || return 0
  echo "not-responding dialog over the app, pressing Wait at $c"
  adb shell input tap "${c%,*}" "${c#*,}" || true
  sleep 2
}

# Starts the activity with the debug extras in $*, from a stopped process: a running one
# would bring back its own activity and keep the extras it was started with. The arguments
# are kept, so a launch whose window never shows can be repeated.
LAUNCH=""
launch() {
  LAUNCH="$*"
  adb shell am force-stop $PKG
  adb shell "am start -W -n $PKG/.MainActivity $LAUNCH"
}

layout_contains() {
  # $1 = pattern, $2 = evidence name; polls up to 90 s.
  for i in $(seq 1 18); do
    android layout $LAYOUT_DEVICE > "$OUT/$2.json" 2>/dev/null || true
    adb shell screencap -p /data/local/tmp/j.png >/dev/null 2>&1 && adb pull /data/local/tmp/j.png "$OUT/$2.png" >/dev/null 2>&1 || true
    if grep -qi -- "$1" "$OUT/$2.json"; then wait_online; return; fi
    dismiss_anr "$OUT/$2.json"
    # A busy runner's emulator can report the launch complete and then show no SkyLens
    # window at all: a black screen under the status bar, no launcher either, nothing but
    # SYSTEM in the layout, and one relaunch was not always enough. Every 30 s, log what
    # the window manager has in focus, wake the screen, drop any keyguard and start the
    # activity again rather than wait out the rest on nothing.
    if [ $((i % 6)) = 0 ] && [ "$i" -lt 18 ] && ! grep -q '"window-title": \{0,1\}"SkyLens"' "$OUT/$2.json"; then
      echo "no app window after $((i * 5)) s (app pid: $(adb shell pidof $PKG | tr -d '\r')), launching again"
      adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -2 || true
      adb shell dumpsys activity activities 2>/dev/null | grep -E 'ResumedActivity' | head -2 || true
      adb shell input keyevent KEYCODE_WAKEUP || true
      adb shell wm dismiss-keyguard || true
      launch "$LAUNCH" >/dev/null || true
    fi
    sleep 5
  done
  echo "ERROR: '$1' not found in layout ($2)"; cat "$OUT/$2.json"; return 1
}

# Crash/ANR dialogs from other apps (the launcher on a loaded runner) would steal the focus
# and hide the app from the layout checks; dismiss any that is up and hide the next ones.
wait_online
adb shell settings put global hide_error_dialogs 1
adb shell input keyevent KEYCODE_ESCAPE || true
adb install -r "$DEBUG_APK"
adb shell pm grant $PKG android.permission.ACCESS_FINE_LOCATION || true
adb shell pm grant $PKG android.permission.CAMERA || true
launch "--el skylens.time 1791954000000 --es skylens.location '49.2827,-123.1207,70' --es skylens.pose '100,35,0' --ez skylens.map true"
layout_contains "E 100" sky-hud
layout_contains "satellites" sky-status
# Objects tab, opened through the launch extra so the check does not depend on where the
# navigation bar or rail puts the item. The header and the search field are always composed
# (the ISS itself may be far down the lazy list and therefore absent from the layout tree).
launch "--el skylens.time 1791954000000 --es skylens.location '49.2827,-123.1207,70' --es skylens.pose '100,35,0' --ez skylens.map true --es skylens.tab objects" >/dev/null
layout_contains "Satellites" objects
layout_contains "Search the sky" objects-search
# Settings tab: the orbit data status and the compass section are composed near the top.
launch "--el skylens.time 1791954000000 --es skylens.location '49.2827,-123.1207,70' --es skylens.pose '100,35,0' --ez skylens.map true --es skylens.tab settings" >/dev/null
layout_contains "Layers" settings

if [ -n "$RELEASE_APK" ]; then
  # Lightbuild writes an unsigned release APK; sign it with the debug keystore so it installs.
  SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
  APKSIGNER="$(ls -d "$SDK"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1)"
  [ -f "$HOME/.android/debug.keystore" ] || keytool -genkeypair -v -keystore "$HOME/.android/debug.keystore" -storepass android -alias androiddebugkey -keypass android -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
  SIGNED="$OUT/app-release-signed.apk"
  "$APKSIGNER" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --ks-key-alias androiddebugkey --key-pass pass:android --out "$SIGNED" "$RELEASE_APK"
  # The debug build was signed by Lightbuild's own key: an in-place update is refused.
  wait_online
  adb uninstall $PKG >/dev/null 2>&1 || true
  adb install "$SIGNED"
  adb logcat -c
  adb shell am start -W -n $PKG/.MainActivity
  sleep 8
  adb shell pidof $PKG >/dev/null || { echo "ERROR: release app died on launch"; adb logcat -d | grep -A30 "FATAL EXCEPTION" | head -60; exit 1; }
  if adb logcat -d | grep -q "FATAL EXCEPTION"; then echo "ERROR: crash in logcat"; adb logcat -d | grep -A30 "FATAL EXCEPTION" | head -60; exit 1; fi
  adb shell screencap -p /data/local/tmp/r.png && adb pull /data/local/tmp/r.png "$OUT/release.png" >/dev/null
fi
echo "journey OK"
