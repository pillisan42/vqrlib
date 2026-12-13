#!/usr/bin/env bash
# run-linux.sh - builds (if needed) and launches the Flutter Linux desktop demo.
#
# The native library is located via the VQRLIB_LIBRARY environment variable
# (see dart/vqrlib/lib/src/native_lib.dart). Nothing is hard-coded to a
# machine: every path is derived from this script's location in the repo.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"     # apps/flutter_linux_desktop_demo
REPO_ROOT="$(cd "$HERE/../.." && pwd)"                   # repo root
BUNDLE="$HERE/build/linux/x64/release/bundle/flutter_linux_desktop_demo"

# --- flutter ------------------------------------------------------------------
if [ -n "${FLUTTER:-}" ]; then
  FLUTTER_BIN="$FLUTTER"
elif command -v flutter >/dev/null 2>&1; then
  FLUTTER_BIN="$(command -v flutter)"
elif [ -x "$HOME/.local/opt/flutter/bin/flutter" ]; then
  FLUTTER_BIN="$HOME/.local/opt/flutter/bin/flutter"
else
  echo "error: flutter not found. Set \$FLUTTER or put it on PATH." >&2
  exit 1
fi

# --- native library ------------------------------------------------------------
export VQRLIB_LIBRARY="${vqrlibLibrary:-$REPO_ROOT/core/target/release/libvqrlib_ffi.so}"
if [ ! -f "$VQRLIB_LIBRARY" ]; then
  echo "error: native library not found: $VQRLIB_LIBRARY"
  echo "       build it first:  scripts/build-rust.sh --host-only"
  exit 1
fi

# --- build if needed --------------------------------------------------------------
if [ ! -x "$BUNDLE" ]; then
  echo "Bundle not found - building (release) ..."
  (cd "$HERE" && "$FLUTTER_BIN" pub get && "$FLUTTER_BIN" build linux --release)
fi

# Also drop the .so next to the executable so the app finds it even when the
# package resolver cannot reach the repo tree (installed copies, etc.).
cp -f "$VQRLIB_LIBRARY" "$(dirname "$BUNDLE")/lib/" 2>/dev/null || true

exec "$BUNDLE"