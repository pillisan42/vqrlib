# vqrlib — Dart lane

This directory contains the **Dart/Flutter package** for `vqrlib`
(device-to-device transfer over animated QR codes).

```
dart/
  README.md            <- you are here
  vqrlib/              the package
    pubspec.yaml
    ffigen.yaml        how the bindings are regenerated from the C header
    lib/
      vqrlib.dart      barrel export + package-level dartdoc
      src/
        generated/vqr_bindings.g.dart   ffigen output (committed)
        native_lib.dart   library resolution + VqrLib one-shot helpers
        encode_config.dart EncodeConfig, Scheme, EcLevel, PushResult, CaptureKind
        sender.dart        VqrSender
        receiver.dart      VqrReceiver
        capture.dart       VqrCapture
        stream_api.dart    receiveFrom / ReceiveEvent
        buffers.dart       Rust-buffer ownership (takeBytes + vqr_free)
        images.dart        GrayFrame / RgbaImage
        errors.dart        VqrException & friends
    test/              34 tests, real round-trips against the built DLL
    example/vqrlib_example.dart
    doc/               API.md ARCHITECTURE.md BINDING.md BUILD.md
```

## Quick start

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart pub get
dart analyze      # 0 issues
dart test         # all green, against core/target/release/vqrlib_ffi.dll
dart run example/vqrlib_example.dart
```

## 30-second example

```dart
import 'dart:convert';
import 'package:vqrlib/vqrlib.dart';

void main() {
  final sender = VqrSender(utf8.encode('hello over QR'),
      config: const EncodeConfig(chunkLen: 60, fps: 12));

  final rx = VqrReceiver(scheme: Scheme.fast);
  for (final frame in sender.wireFrames) {
    if (rx.pushWire(frame) == PushResult.complete) break;
  }
  print(utf8.decode(rx.takeData()!));

  sender.dispose();
  rx.dispose();
}
```

## Docs

* **API reference** — [`vqrlib/doc/API.md`](vqrlib/doc/API.md)
* **Architecture** — [`vqrlib/doc/ARCHITECTURE.md`](vqrlib/doc/ARCHITECTURE.md)
* **FFI / binding rules** — [`vqrlib/doc/BINDING.md`](vqrlib/doc/BINDING.md)
* **Building the native lib** — [`vqrlib/doc/BUILD.md`](vqrlib/doc/BUILD.md)

## Ownership boundary

This lane owns **only** `dart/**`. The Rust workspace (`core/`), the Java/Android
bindings (`java/`, `android/`) and the Flutter apps (`apps/`) are owned by
other agents. Bugs found in the Rust are reported, not fixed.
