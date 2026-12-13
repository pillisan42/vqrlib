#!/usr/bin/env bash
# Builds every Rust artifact vqrlib needs, for every target we ship.
#
#   ./build-rust.sh              # host + all Android ABIs
#   ./build-rust.sh --host-only  # host only
#   ./build-rust.sh --check      # cargo check only
#
# Android builds pass --no-default-features on purpose: the `capture` feature
# pulls in nokhwa / xcap / arboard, none of which target Android. On Android the
# camera is owned by Kotlin/Dart and frames are pushed in with
# vqr_receiver_push_gray.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/core"

HOST_ONLY=0
CMD="build"
for a in "$@"; do
  case "$a" in
    --host-only) HOST_ONLY=1 ;;
    --check) CMD="check" ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

echo
echo "==> HOST (desktop: Windows/macOS/Linux)"
if [ "$CMD" = "check" ]; then
  cargo check --workspace --all-targets
else
  cargo build --workspace --release
fi

if [ "$HOST_ONLY" -eq 0 ]; then
  # Locate the NDK and (re)generate the machine-specific cargo config from
  # config.toml.example (no machine-specific paths are stored in the repo).
  # Prefer numeric-versioned NDK dirs (newest first): legacy "android-ndk-rNN"
  # names sort ahead of digits with sort -V, and r23c cannot link fast_qr's
  # cdylib on Windows.
  pick_ndk() {
    local d
    d="$(ls -1d "$@" 2>/dev/null | grep -E '/[0-9]' | sort -V | tail -1)"
    [ -n "$d" ] || d="$(ls -1d "$@" 2>/dev/null | sort -V | tail -1)"
    echo "$d"
  }
  NDK="${ANDROID_NDK_HOME:-}"
  if [ -z "$NDK" ] && [ -n "${ANDROID_HOME:-}" ]; then
    NDK="$(pick_ndk "$ANDROID_HOME"/ndk/*)"
  fi
  if [ -z "$NDK" ]; then
    NDK="$(pick_ndk "$HOME"/Android/Sdk/ndk/* /opt/android-ndk*)"
  fi
  if [ -z "$NDK" ]; then
    echo "error: Android NDK not found. Set ANDROID_NDK_HOME (or ANDROID_HOME)." >&2
    exit 1
  fi
  HOSTDIR="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
  sed -e "s|__NDK__|$NDK|g" -e "s|__HOST__|$HOSTDIR|g" -e "s|__EXE__||g" \
    "$ROOT/core/.cargo/config.toml.example" > "$ROOT/core/.cargo/config.toml"
  echo "==> cargo config generated (NDK: $NDK)"

  for target in aarch64-linux-android armv7-linux-androideabi x86_64-linux-android; do
    echo
    echo "==> ANDROID $target"
    cargo "$CMD" -p vqrlib-ffi -p vqrlib-jni --no-default-features --release --target "$target"
  done

  echo
  echo "==> Android artifacts"
  for t in aarch64-linux-android armv7-linux-androideabi x86_64-linux-android; do
    for f in "target/$t/release/"*.so; do
      [ -e "$f" ] && printf '  %-32s %s\n' "$(basename "$f")" "$(du -h "$f" | cut -f1)"
    done
  done
fi

echo
echo "==> Host artifacts"
ls -1 target/release/vqrlib_*.dll target/release/libvqrlib_*.dylib target/release/libvqrlib_*.so 2>/dev/null \
  | sed 's/^/  /' || true

echo
echo "Build complete."
