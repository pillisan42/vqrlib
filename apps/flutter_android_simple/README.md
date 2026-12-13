# flutter_android_simple

A **simple** vqrlib sender/receiver for Android, built on the same Rust core
as the other demos but with a minimal UI:

- **Send** — load *what to send* (typed text or any file via the system
  picker), then flash it as a loop of animated QR codes.
- **Receive** — scan the codes with the camera, and when the transfer
  completes, choose *where to save* the data file with the system save
  dialog (Storage Access Framework — the user picks the folder/file, no
  storage permission needed).

## Send / receive modes

Both pages have a **Robust / Fast** segmented control:

- **Robust** (default) — the conservative setup: small QR codes
  (`chunk_len` 80 send / ~720p scan), `qrcode`-crate encoding, ~12 fps
  animation, ~12 decodes/s. Works on the worst cameras and smallest screens.
- **Fast** — maximum throughput: the `fast_qr` encoder (~12-16x faster to
  encode), a 15/30/60 fps animation selector, and on the receiver a 1080p
  camera with every
  frame decoded and up to 4 codes ingested per frame. A **density** selector
  picks the QR size:
  - **Tiny** — ~150 B per code (v8): small, scannable from a distance or on
    a tiny screen.
  - **Medium** — ~400 B per code (v13): balanced.
  - **High** — ~800 B per code (v20): high capacity.
  - **Very high** — ~2.9 KB per code (v40, EC-L — the most data a single QR
    can hold): fastest transfers, but needs a sharp camera and a reasonably
    large display; fall back to a lower density or Robust when scanning
    proves unreliable.

The wire format is identical in both modes — a Fast sender and a Robust
receiver interoperate fine (the QR mask/version choices may differ, which
no decoder cares about).

## Compatibility

- **Android 10 (API 29) through the latest release** (`minSdk = 29`).
- Native library: `libvqrlib_ffi.so` for `arm64-v8a`, `armeabi-v7a`,
  `x86_64` (copied from the prebuilt artifacts in `flutter_android_demo`;
  rebuild with `scripts/build-rust.sh` if you change the Rust core).

## Build & run

```bash
flutter pub get
flutter run            # on a connected device/emulator
flutter build apk      # release APK
```

Or from the repo root, on a device:

```bash
flutter run -d <device-id>
```

## Notes

- The existing demo (`../flutter_android_demo`) is untouched; this app is a
  separate, self-contained project. It copies the Y-plane extraction helper
  (`lib/yplane.dart`) from that demo.
- Camera frames are decoded on the UI isolate with a simple ~12 fps
  throttle — fine for a simple app; the full demo uses a worker isolate.