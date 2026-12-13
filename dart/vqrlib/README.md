# vqrlib — Dart / Flutter bindings

Device-to-device data transfer over **animated QR codes**, powered by a Rust
core (RaptorQ fountain codes + `txqr`) behind a small C ABI, wrapped in a
safe, null-safe Dart API.

* **Package:** `dart/vqrlib`
* **Native library:** `core/target/release/vqrlib_ffi.dll` (already built)
* **Contract:** `core/vqrlib-ffi/include/vqrlib.h`

---

## Install

```yaml
# pubspec.yaml
dependencies:
  vqrlib:
    path: ../dart/vqrlib      # adjust to your layout
```

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart pub get
```

Requires Dart **3.4+** and the native library (see [`doc/BUILD.md`](doc/BUILD.md)).

---

## 30-second example

```dart
import 'dart:convert';
import 'package:vqrlib/vqrlib.dart';

void main() {
  // 1. Encode: payload -> animated QR transfer
  final sender = VqrSender(
    utf8.encode('Hello from Dart, riding on animated QR codes.'),
    config: const EncodeConfig(chunkLen: 60, scheme: Scheme.fast, fps: 12),
  );

  // 2. Decode: frames -> payload (any order, any losses, any source)
  final rx = VqrReceiver(scheme: Scheme.fast);
  for (final frame in sender.wireFrames) {
    if (rx.pushWire(frame) == PushResult.complete) break;
  }

  print(utf8.decode(rx.takeData()!));   // Hello from Dart, riding on animated QR codes.

  sender.dispose();
  rx.dispose();
}
```

### GIF in one line, GIF out one line

```dart
final gif = VqrLib.encodeGif(utf8.encode('hello'),
    config: const EncodeConfig(chunkLen: 40, fps: 10));
File('out.gif').writeAsBytesSync(gif);

final text = utf8.decode(VqrLib.decodeGifFile('out.gif'));
```

### Watch the screen and receive

```dart
final cap = VqrCapture.screen();
final rx = VqrReceiver(scheme: Scheme.fast);

receiveFrom(cap, receiver: rx, timeout: const Duration(seconds: 30)).listen((event) {
  if (event case ReceiveProgress(:final progress)) print('${(progress * 100).round()}%');
  if (event case ReceiveCompleted(:final payload)) print(utf8.decode(payload));
});
```

---

## Run the example CLI

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart run example/vqrlib_example.dart
dart run example/vqrlib_example.dart "your message" --out C:\tmp\x.gif --scheme fast --chunk 40
```

It encodes a GIF, decodes it back, replays the frames through the wire API, and
finally re-runs the whole transfer through a *file capture* + the cancellable
stream API.

---

## API at a glance

| class | what it does |
|---|---|
| `VqrSender` | payload → QR frames (`wireFrame`, `renderPng`, `renderRgba`, `renderGray`, `gifBytes`) |
| `VqrReceiver` | frames → payload (`pushWire`, `pushGray`, `pushRgba`, `pushPng`, `takeData`) |
| `VqrCapture` | webcam / screen / clipboard / file frame sources (`nextGray`, `listCameras`) |
| `receiveFrom` | cancellable `Stream<ReceiveEvent>` = capture + receiver |
| `VqrLib` | native library resolution + one-shot `encodeGif` / `decodeGifFile` |
| `EncodeConfig` | chunk size, scheme, redundancy, EC level, scale, quiet zone, fps |
| `Scheme` / `EcLevel` / `PushResult` / `CaptureKind` | enums mirroring the C ABI |

Full reference: **[`doc/API.md`](doc/API.md)**.

---

## Documentation

| doc | contents |
|---|---|
| [`doc/API.md`](doc/API.md) | every public class and method: signature, params, returns, throws, example |
| [`doc/ARCHITECTURE.md`](doc/ARCHITECTURE.md) | fountain codes → QR frames → capture → reassembly; the two schemes; what `redundancy` buys; layer map |
| [`doc/BINDING.md`](doc/BINDING.md) | the C ABI, handle ownership, the `malloc`/`vqr_free` rule, isolate rules, regenerating with ffigen, common mistakes |
| [`doc/BUILD.md`](doc/BUILD.md) | building the Rust lib: Windows MSVC, Android NDK (aarch64 / armv7), Linux, macOS/iOS; pointing Dart at the artifact |

---

## Build & test this package

```powershell
cd C:\P\200.DEV\vqrlib\dart\vqrlib
dart pub get
dart analyze          # 0 issues
dart test             # 34 tests, all round-trips against the real DLL
dart run example/vqrlib_example.dart
```

Regenerate the FFI bindings (needs clang):

```powershell
dart run ffigen --config ffigen.yaml
```

---

## Memory & threading rules (read this once)

1. Buffers returned by the native library are `malloc`'d in Rust and freed with
   `vqr_free()`. The package does this for you, in `finally` blocks — you never
   touch a raw pointer.
2. Handles are **single-isolate**. Create and use a sender / receiver / capture
   on the isolate that opened it.
3. `dispose()` is idempotent on every class; using a disposed object throws
   `VqrDisposedException` instead of crashing.
4. `VqrCapture.nextGray() == null` means *"nothing new, poll again"* — not an
   error. `VqrReceiver.takeData() == null` means *"not complete yet"* — not an
   error.

Details in [`doc/BINDING.md`](doc/BINDING.md).
