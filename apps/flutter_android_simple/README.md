# flutter_android_simple

A **simple** vqrlib sender/receiver for Android, built on the same Rust core
as the other demos but with a minimal UI:

- **Send** — load *what to send* (typed text or any file via the system
  picker), then flash it as a loop of animated QR codes.
- **Receive** — scan the codes with the camera, and when the transfer
  completes, choose *where to save* the data file with the system save
  dialog (Storage Access Framework — the user picks the folder/file, no
  storage permission needed).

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