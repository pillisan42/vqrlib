# flutter_linux_desktop_demo

Flutter **Linux desktop** edition of the vqrlib Send/Receive demo.
The Dart code is shared with [`../flutter_desktop_demo`](../flutter_desktop_demo)
(Windows); this directory adds the `linux/` platform project and Linux
build/run scripts.

## Requirements

- Flutter SDK with Dart 3.14+ (`flutter --version`), resolved via `$FLUTTER`,
  `PATH`, or `~/.local/opt/flutter/bin/flutter`
- Linux desktop toolchain: clang, cmake, ninja, libgtk-3-dev
  (`sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev`)
- A built native library: `core/target/release/libvqrlib_ffi.so`
  (run `scripts/build-rust.sh --host-only` from the repo root)
- A display (WSLg, X11 or Wayland)

## Usage

```bash
./run-linux.sh        # builds if needed, then launches the demo
```

The native library is passed to the app through the `VQRLIB_LIBRARY`
environment variable (override with `$vqrlibLibrary`); no absolute machine
paths are baked into the project.

Tests (headless):

```bash
flutter test
```