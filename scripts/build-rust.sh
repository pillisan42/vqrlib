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
