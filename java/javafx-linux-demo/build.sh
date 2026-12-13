#!/usr/bin/env bash
# build.sh - Linux counterpart of ../build.ps1.
# Compiles the vqrlib Java binding + headless test + JavaFX demo on Linux.
#
# Sources are shared with the Windows demo (../javafx-demo/src and
# ../vqrlib-java/src); only the toolchain and the JavaFX jars differ.
#
# Resolution order (all overridable with environment variables):
#   JDK      : $VQR_JDK -> $JAVA_HOME -> ~/.local/opt/jdk17 -> /usr/lib/jvm/* -> PATH
#   JavaFX   : $VQR_JAVAFX -> lib/javafx-linux -> ~/.local/opt/javafx ->
#              /usr/share/openjfx -> auto-download OpenJFX 21 SDK into lib/javafx-linux
#   AtlantaFX: lib/atlantafx/atlantafx-base-2.0.1.jar (auto-downloaded if missing)
#
# Usage:  ./build.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # java/javafx-linux-demo
JAVA_ROOT="$(cd "$HERE/.." && pwd)"                    # java
REPO_ROOT="$(cd "$JAVA_ROOT/.." && pwd)"               # repo root
OUT="$JAVA_ROOT/out"
AFX_JAR="$JAVA_ROOT/lib/atlantafx/atlantafx-base-2.0.1.jar"

# --- locate a JDK 17+ --------------------------------------------------------
find_jdk() {
  local cands=()
  [ -n "${VQR_JDK:-}" ]   && cands+=("$VQR_JDK")
  [ -n "${JAVA_HOME:-}" ] && cands+=("$JAVA_HOME")
  cands+=("$HOME/.local/opt/jdk17")
  for d in /usr/lib/jvm/*/; do cands+=("${d%/}"); done
  for c in "${cands[@]}"; do
    if [ -x "$c/bin/javac" ]; then
      local maj
      maj=$("$c/bin/javac" -version 2>&1 | sed -nE 's/.*javac ([0-9]+).*/\1/p' | head -1)
      [ -z "$maj" ] && maj=0
      if [ "$maj" -ge 17 ]; then echo "$c"; return 0; fi
      echo "  (skipping $c : javac $maj, need >= 17)" >&2
    fi
  done
  if command -v javac >/dev/null 2>&1; then
    local maj
    maj=$(javac -version 2>&1 | sed -nE 's/.*javac ([0-9]+).*/\1/p' | head -1)
    [ "${maj:-0}" -ge 17 ] && { command -v javac | xargs dirname | xargs dirname; return 0; }
  fi
  echo "error: no JDK 17+ found. Set VQR_JDK or JAVA_HOME." >&2
  return 1
}
JDK_BIN="$(find_jdk)"
JAVAC="$JDK_BIN/bin/javac"
JAR="$JDK_BIN/bin/jar"
echo "javac: $JAVAC"

# --- locate / fetch JavaFX ---------------------------------------------------
find_javafx() {
  local cands=()
  [ -n "${VQR_JAVAFX:-}" ] && cands+=("$VQR_JAVAFX")
  cands+=("$JAVA_ROOT/lib/javafx-linux" "$HOME/.local/opt/javafx" /usr/share/openjfx /usr/lib/javafx)
  for c in "${cands[@]}"; do
    if [ -f "$c/lib/javafx.controls.jar" ] || [ -f "$c/javafx.controls.jar" ]; then
      if [ -d "$c/lib" ]; then echo "$c/lib"; else echo "$c"; fi
      return 0
    fi
  done
  return 1
}
JFX_LIB="$(find_javafx || true)"
if [ -z "${JFX_LIB:-}" ]; then
  echo "JavaFX SDK not found - downloading OpenJFX 21.0.5 (linux-x64) ..."
  mkdir -p "$JAVA_ROOT/lib"
  curl -fsSL -o "$JAVA_ROOT/lib/javafx-linux.zip" \
    "https://download2.gluonhq.com/openjfx/21.0.5/openjfx-21.0.5_linux-x64_bin-sdk.zip"
  (cd "$JAVA_ROOT/lib" && rm -rf javafx-linux javafx-linux.zip.tmp \
    && unzip -q javafx-linux.zip && mv javafx-sdk-* javafx-linux && rm javafx-linux.zip)
  JFX_LIB="$JAVA_ROOT/lib/javafx-linux/lib"
fi
echo "javafx: $JFX_LIB"

# --- fetch AtlantaFX if missing ----------------------------------------------
if [ ! -f "$AFX_JAR" ]; then
  echo "AtlantaFX not found - downloading ..."
  mkdir -p "$(dirname "$AFX_JAR")"
  curl -fsSL -o "$AFX_JAR" \
    "https://repo1.maven.org/maven2/io/github/mkirk/atlantafx-base/2.0.1/atlantafx-base-2.0.1.jar"
fi

mkdir -p "$OUT/vqrlib-java" "$OUT/test" "$OUT/demo"

# --- 1. binding library -------------------------------------------------------
echo "[1/4] compiling org.vqrlib ..."
"$JAVAC" --release 17 -d "$OUT/vqrlib-java" \
  $(find "$JAVA_ROOT/vqrlib-java/src/main/java" -name '*.java')

# --- 2. headless round-trip test ----------------------------------------------
echo "[2/4] compiling VqrRoundTripTest ..."
"$JAVAC" --release 17 -cp "$OUT/vqrlib-java" -d "$OUT/test" \
  $(find "$JAVA_ROOT/vqrlib-java/src/test/java" -name '*.java')

# --- 3. JavaFX demo ------------------------------------------------------------
echo "[3/4] compiling JavaFX demo (AtlantaFX) ..."
"$JAVAC" --module-path "$JFX_LIB" --add-modules javafx.controls,javafx.graphics,javafx.base \
  -cp "$OUT/vqrlib-java:$AFX_JAR" -d "$OUT/demo" \
  $(find "$JAVA_ROOT/javafx-demo/src/main/java" -name '*.java')
cp -r "$JAVA_ROOT/javafx-demo/src/main/resources/." "$OUT/demo/"
[ -f "$OUT/demo/demo/demo.css" ] || { echo "error: demo resources missing" >&2; exit 1; }

# --- 4. jar the binding ---------------------------------------------------------
echo "[4/4] packaging vqrlib-java.jar ..."
"$JAR" --create --file "$OUT/vqrlib-java.jar" -C "$OUT/vqrlib-java" .

echo
echo "Build OK."
echo "  binding : $OUT/vqrlib-java.jar"
echo "  demo    : $HERE/run.sh"