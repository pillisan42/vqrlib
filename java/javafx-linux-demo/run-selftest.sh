#!/usr/bin/env bash
# run-selftest.sh - Linux counterpart of ../javafx-demo/tools/run-selftest.ps1.
#
#   ./run-selftest.sh -m all -i 12
#
# modes: race | raceprobe | jank | gifjank | gifjankfx | all
set -euo pipefail

MODE="all"; ITERS=12; HOLD=120; KB=20; MAXJANK=250
while [ $# -gt 0 ]; do
  case "$1" in
    -m|--mode) MODE="$2"; shift 2 ;;
    -i|--iters) ITERS="$2"; shift 2 ;;
    --hold) HOLD="$2"; shift 2 ;;
    --kb) KB="$2"; shift 2 ;;
    --maxjank) MAXJANK="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_ROOT="$(cd "$HERE/.." && pwd)"
REPO_ROOT="$(cd "$JAVA_ROOT/.." && pwd)"
OUT="$JAVA_ROOT/out"
AFX_JAR="$JAVA_ROOT/lib/atlantafx/atlantafx-base-2.0.1.jar"

if [ ! -f "$OUT/demo/demo/SelfTest.class" ]; then
  echo "Not built yet - running build.sh first ..."
  "$HERE/build.sh"
fi

if [ -n "${VQR_JDK:-}" ] && [ -x "$VQR_JDK/bin/java" ]; then
  JAVA="$VQR_JDK/bin/java"
elif [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
  JAVA="$JAVA_HOME/bin/java"
elif [ -x "$HOME/.local/opt/jdk17/bin/java" ]; then
  JAVA="$HOME/.local/opt/jdk17/bin/java"
else
  JAVA="$(command -v java)"
fi

if [ -d "$JAVA_ROOT/lib/javafx-linux/lib" ]; then
  JFX_LIB="$JAVA_ROOT/lib/javafx-linux/lib"
elif [ -d "$HOME/.local/opt/javafx/lib" ]; then
  JFX_LIB="$HOME/.local/opt/javafx/lib"
else
  JFX_LIB="${VQR_JAVAFX:-/usr/share/openjfx/lib}"
fi

DLL="${vqrlibDll:-$REPO_ROOT/core/target/release/libvqrlib_jni.so}"
[ -f "$DLL" ] || { echo "error: native library not found: $DLL (set \$vqrlibDll)" >&2; exit 1; }

"$JAVA" \
  "-Dvqrlib.library=$DLL" \
  "-Ddemo.selftest=$MODE" \
  "-Ddemo.selftest.iters=$ITERS" \
  "-Ddemo.selftest.hold=$HOLD" \
  "-Ddemo.selftest.kb=$KB" \
  "-Ddemo.selftest.maxjank=$MAXJANK" \
  --module-path "$JFX_LIB" \
  --add-modules javafx.controls,javafx.graphics,javafx.base \
  -cp "$OUT/vqrlib-java:$OUT/demo:$AFX_JAR" \
  demo.VqrDemoApp