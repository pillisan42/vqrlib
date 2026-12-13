#!/usr/bin/env bash
# Runs the on-device integration test and auto-approves the Android camera
# permission dialog (flutter test reinstalls the APK, wiping any pm grant).
set -u
export MSYS_NO_PATHCONV=1
ADB="C:/Users/mapst/AppData/Local/Android/Sdk/platform-tools/adb.exe"
APP=com.vqrlib.flutter_android_demo

cd "C:/P/200.DEV/vqrlib/apps/flutter_android_demo" || exit 1

flutter test integration_test/app_test.dart -d emulator-5554 > /tmp/vqr_itest.log 2>&1 &
FT=$!

deadline=$((SECONDS + 600))
approved=0
while [ $SECONDS -lt $deadline ]; do
  if ! kill -0 $FT 2>/dev/null; then break; fi
  FOCUS=$($ADB shell dumpsys activity activities 2>/dev/null | grep -m1 "ResumedActivity" | tr -d '\r')
  case "$FOCUS" in
    *GrantPermissions*)
      if [ $approved -eq 0 ]; then
        echo "[helper] permission dialog detected: $FOCUS"
        $ADB shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1
        $ADB pull /sdcard/ui.xml /tmp/ui.xml > /dev/null 2>&1
        BOUNDS=$(python -c "
import re,sys
x=open('/tmp/ui.xml',encoding='utf-8').read()
for m in re.finditer(r'text=\"([^\"]*)\"[^>]*bounds=\"\[(\d+),(\d+)\]\[(\d+),(\d+)\]\"', x):
    t=m.group(1)
    if t in ('Allow while using the app','Allow','While using the app'):
        print((int(m.group(2))+int(m.group(4)))//2, (int(m.group(3))+int(m.group(5)))//2); break
" 2>/dev/null)
        if [ -n "$BOUNDS" ]; then
          set -- $BOUNDS
          echo "[helper] tapping Allow at $1 $2"
          $ADB shell input tap "$1" "$2"
          approved=1
        else
          echo "[helper] dialog present but no Allow button found in dump"
          sleep 1
        fi
      fi
      ;;
    *)
      # dialog gone again (e.g. second request) - reset so we can re-approve
      if [ $approved -eq 1 ]; then approved=0; fi
      ;;
  esac
  sleep 2
done

wait $FT
RC=$?
echo "[helper] flutter test exit code: $RC"
exit $RC
