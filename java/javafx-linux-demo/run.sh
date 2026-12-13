#!/usr/bin/env bash
# run.sh - launches the JavaFX Send/Receive demo on Linux.
# The native library is located via -Dvqrlib.library; override with $vqrlibDll.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_ROOT="$(cd "$HERE/.." && pwd)"
REPO_ROOT="$(cd "$JAVA_ROOT/.." && pwd)"
OUT="$JAVA_ROOT/out"
AFX_JAR="$JAVA_ROOT/lib/atlantafx/atlantafx-base-2.0.1.jar"

if [ ! -f "$OUT/demo/demo/VqrDemoApp.class" ]; then
  echo "Not built yet - running build.sh first ..."
  "$HERE/build.sh"
fi

# --- JDK (17+) ------------------------------------------------------------------
if [ -n "${VQR_JDK:-}" ] && [ -x "$VQR_JDK/bin/java" ]; then
  JAVA="$VQR_JDK/bin/java"
elif [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
  JAVA="$JAVA_HOME/bin/java"
elif [ -x "$HOME/.local/opt/jdk17/bin/java" ]; then
  JAVA="$HOME/.local/opt/jdk17/bin/java"
else
  JAVA="$(command -v java)" || { echo "error: java not found. Set VQR_JDK or JAVA_HOME." >&2; exit 1; }
fi

# --- JavaFX module path ----------------------------------------------------------
if [ -n "${VQR_JAVAFX:-}" ]; then
  JFX_LIB="$VQR_JAVAFX"
elif [ -d "$JAVA_ROOT/lib/javafx-linux/lib" ]; then
  JFX_LIB="$JAVA_ROOT/lib/javafx-linux/lib"
elif [ -d "$HOME/.local/opt/javafx/lib" ]; then
  JFX_LIB="$HOME/.local/opt/javafx/lib"
elif [ -d /usr/share/openjfx/lib ]; then
  JFX_LIB=/usr/share/openjfx/lib
else
  echo "error: JavaFX not found. Set VQR_JAVAFX or run build.sh." >&2; exit 1
fi
[ -d "$JFX_LIB" ] || JFX_LIB="$(dirname "$(find "$JFX_LIB" -name javafx.controls.jar | head -1)")"

# --- native library ----------------------------------------------------------------
DLL="${vqrlibDll:-$REPO_ROOT/core/target/release/libvqrlib_jni.so}"
if [ ! -f "$DLL" ]; then
  echo "error: native library not found: $DLL (build it with scripts/build-rust.sh --host-only, or set \$vqrlibDll)" >&2
  exit 1
fi

exec "$JAVA" \
  "-Dvqrlib.library=$DLL" \
  --module-path "$JFX_LIB" \
  --add-modules javafx.controls,javafx.graphics,javafx.base \
  -cp "$OUT/vqrlib-java:$OUT/demo:$AFX_JAR" \
  demo.VqrDemoApp