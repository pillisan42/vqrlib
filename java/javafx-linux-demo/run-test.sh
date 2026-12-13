#!/usr/bin/env bash
# run-test.sh - runs the headless round-trip test on Linux (no display needed).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_ROOT="$(cd "$HERE/.." && pwd)"
REPO_ROOT="$(cd "$JAVA_ROOT/.." && pwd)"
OUT="$JAVA_ROOT/out"

if [ ! -f "$OUT/test/VqrRoundTripTest.class" ]; then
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

DLL="${vqrlibDll:-$REPO_ROOT/core/target/release/libvqrlib_jni.so}"
[ -f "$DLL" ] || { echo "error: native library not found: $DLL" >&2; exit 1; }

exec "$JAVA" "-Dvqrlib.library=$DLL" -cp "$OUT/vqrlib-java:$OUT/test" VqrRoundTripTest