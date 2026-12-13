# vqrlib — Dart / Flutter integration guide

Step-by-step: add vqrlib to a Dart or Flutter app and transfer data over animated QR codes.

---

## 0. What you are actually wiring together

```
your Dart code
   └─ package:vqrlib          safe null-safe wrapper
        └─ dart:ffi
             └─ vqrlib_ffi    C ABI cdylib  (Rust)
                  └─ txqr      fountain codes + qrcode/rqrr/gif
```

You never touch Rust. You **do** have to ship the native library yourself — that is step 2, and it is where most integrations fail.

---

## 1. Add the dependency

```yaml
# pubspec.yaml
dependencies:
  vqrlib:
    path: ../../dart/vqrlib      # or a git/hosted ref
```

```
flutter pub get
```

---

## 2. Ship the native library  ← **do not skip**

Every target needs the right `vqrlib_ffi` binary next to your app.

| Platform | File | Where it goes |
|---|---|---|
| Windows | `vqrlib_ffi.dll` | next to the `.exe`, or on `PATH` |
| macOS | `libvqrlib_ffi.dylib` | inside the app bundle, or `PATH` |
| Linux | `libvqrlib_ffi.so` | next to the executable, or `LD_LIBRARY_PATH` |
| Android | `libvqrlib_ffi.so` | `android/app/src/main/jniLibs/<abi>/` |
| iOS | *not supported yet* | — |

Build them:

```powershell
./scripts/build-rust.ps1              # host + all Android ABIs
./scripts/build-rust.ps1 -HostOnly
```

### Android: 16 KB page size

Android 15+ ships devices with **16 KB memory pages**. Every `LOAD` segment of your `.so` must be aligned to `16384` or the app fails to load. NDK r27 still aligns to 4 KB by default (only r28 changed that), so `core/.cargo/config.toml` forces it:

```toml
[target.aarch64-linux-android]
rustflags = ["-C", "link-arg=-Wl,-z,max-page-size=16384"]
```

Verify a built APK:

```powershell
& "$env:LOCALAPPDATA/Android/Sdk/build-tools/37.0.0/zipalign.exe" -c -P 16 4 app-debug.apk
echo $LASTEXITCODE      # 0 = good
```

Also set `useLegacyPackaging = false` so libraries are stored uncompressed and mmap'd directly.

### Finding / overriding the library at runtime

```dart
// Auto-discovery:
final lib = VqrLib.instance;

// Explicit path (useful in tests or when bundling oddly):
VqrLib.useLibrary(path: 'C:/libs/vqrlib_ffi.dll');

// What did I actually get?
print(VqrLib.instance.version);              // "0.1.0"
print(VqrLib.instance.libraryPath);
print(VqrLib.instance.captureCompiledIn);    // false on Android
```

---

## 3. Send

```dart
import 'dart:typed_data';
import 'package:vqrlib/vqrlib.dart';

final payload = Uint8List.fromList('air-gapped secret'.codeUnits);

final sender = VqrSender(
  payload,
  config: const EncodeConfig(
    scheme: Scheme.fast,       // or Scheme.compat
    chunkLen: 80,
    redundancy: 1.0,
    ecLevel: EcLevel.q,
    fps: 12,
    scale: 8,
    quietZone: 4,
  ),
);

print(sender.frameCount);          // frames in one loop
print(sender.loopDurationSeconds); // double? — seconds per loop at the configured fps
print(sender.loopDuration);        // same value as a Duration

// Render each frame and display them in a loop:
for (var i = 0; i < sender.frameCount; i++) {
  final img = Image.memory(sender.renderPng(i));   // Flutter widget
  showImage(img);
  await Future.delayed(Duration(milliseconds: (1000 / 12).round()));
}

sender.dispose();
```

### Render formats

| Method | Returns | Use for |
|---|---|---|
| `renderPng(i)` | `Uint8List` PNG | display / save |
| `renderRgba(i)` | `RgbaImage` | direct pixel upload (`decodeImageFromPixels`) |
| `renderGray(i)` | `GrayFrame` | cheap preview, tests |
| `wireFrames` / `wireFrame(i)` | protocol bytes | skip QR entirely, feed a receiver directly |
| `gifBytes()` | animated GIF | one-shot save / share |

---

## 4. Receive

### 4a. From a capture source (desktop only)

```dart
final rx = VqrReceiver(scheme: Scheme.fast);
final cap = VqrCapture.open(CaptureKind.screen);   // webcam | screen | clipboard | file

await for (final event in receiveFrom(cap, receiver: rx)) {
  switch (event) {
    case ReceiveCompleted(:final payload):
      print('done: ${utf8.decode(payload)}');
    case ReceiveProgress(:final progress, :final receivedChunks, :final totalChunks):
      print('${(progress * 100).toStringAsFixed(0)}%  $receivedChunks/$totalChunks');
  }
}
cap.dispose();
rx.dispose();
```

`receiveFrom` returns a **cancellable** stream. `sub.cancel()` stops polling cleanly.

Capture kinds:

| Kind | Notes |
|---|---|
| `CaptureKind.webcam` | `VqrCapture.listCameras()` to enumerate |
| `CaptureKind.screen` | whole-monitor grab |
| `CaptureKind.clipboard` | picks up a pasted / PrintScreen'd image |
| `CaptureKind.file` | GIF / PNG / JPEG / directory of images |

### 4b. Pushing frames yourself (required on Android)

**On Android the `capture` feature is compiled out.** `VqrCapture` throws there. The platform owns the camera and you push frames in:

```dart
rx.pushGray(width, height, yBytes);   // one grayscale frame
```

Other push entry points: `pushWire(bytes)`, `pushRgba(w, h, px)`, `pushPng(bytes)`.

---

## 5. Android: camera → `pushGray` correctly

A YUV_420_888 frame's **Y plane is already grayscale** — but its `rowStride` is usually **larger** than the image width. You must copy row-by-row:

```dart
out[row * width + col] = buf[row * rowStride + col * pixelStride];
```

A bulk copy shears every row and **nothing ever decodes**.

Use the shipped helper, which handles both real buffer layouts:

```dart
import 'package:flutter_android_demo/yplane.dart';   // or copy it into your app

final r = extractYPlaneSafe(
  formatGroup: image.format.group.name,
  bytes: image.planes.first.bytes,
  width: image.width,
  height: image.height,
  rowStride: image.planes.first.bytesPerRow,
  pixelStride: image.planes.first.bytesPerPixel ?? 1,
);

if (!r.ok) {
  // r.failure + r.detail tell you WHY. Never silently drop a frame.
  print('frame unusable: ${r.failure} ${r.detail}');
  return;
}
rx.pushGray(r.plane!.width, r.plane!.height, r.plane!.bytes);
```

**Why `Safe`?** The camera plugin hands out two layouts:

- **Padded** — `bytes.length == rowStride * height`
- **Trimmed** — `bytes.length == width * height`, but it *still reports* `bytesPerRow > width`

Naive code only handles (A) and silently drops every frame on (B), which looks exactly like "the camera sees nothing".

---

## 6. Keep native work off the UI isolate

A 640×480 Y-plane extract is ~300k iterations, and `pushGray` is a synchronous QR decode. Doing either on the UI isolate janks or ANRs the app.

**Pattern used by both demo apps:** create the sender/receiver **on a worker isolate**, send only small results back.

```dart
// worker isolate — owns the handle
final rx = VqrReceiver(scheme: Scheme.fast);
// ... pushGray loop lives here ...
uiPort.send({'progress': rx.progress, 'chunks': rx.receivedChunks});

// UI isolate — never touches native code in the hot path
```

See `apps/flutter_desktop_demo/lib/src/receive_worker.dart` and `apps/flutter_android_demo/lib/src/receive_worker.dart` for complete, working implementations.

Same rule for **sending**: `VqrSender(...)` plus N × `renderPng(i)` is 300+ native encodes — never do that in one UI frame.

---

## 7. Read the counters

```dart
rx.progress;          // 0.0 .. 1.0, based on recovered blocks
rx.receivedChunks;
rx.totalChunks;
rx.missedFrames;      // frames with no QR in them
rx.foreignFrames;     // QR found, but not a vqrlib frame
rx.isComplete;
```

`missedFrames` climbing while `receivedChunks` stays 0 = the camera sees no QR.
`foreignFrames` climbing = it sees QRs, but they are someone else's.

---

## 8. Dispose correctly

Every wrapper owns a native handle. **Always dispose**, including on error paths.

```dart
VqrSender? sender;
try {
  sender = VqrSender(payload);
  // ... use it ...
} finally {
  sender?.dispose();
}
```

**Gotcha:** if you build the sender and *then* render in a loop, assign the field **before** the loop. Otherwise a throw mid-loop leaves the handle unreachable and leaked:

```dart
// WRONG — a throw in renderPng leaks the sender
final s = VqrSender(payload);
final frames = List.generate(s.frameCount, (i) => s.renderPng(i));
_sender = s;

// RIGHT
final s = VqrSender(payload);
_sender = s;                                  // assign first
final frames = List.generate(s.frameCount, (i) => s.renderPng(i));
```

Handles throw `VqrDisposedException` after disposal rather than crashing — use that as a safety net, not a design.

---

## 9. Schemes — both ends must agree

| | `Scheme.fast` (default) | `Scheme.compat` |
|---|---|---|
| Code | RaptorQ (RFC 6330) | Luby Transform |
| Reconstruct | any `k` distinct frames | any `k` distinct frames |
| Interop | vqrlib only | **unmodified Go `divan/txqr` readers** |
| Speed | fast decode | slower decode |

**A mismatch does not work.** Since the recent fix it no longer *panics* — frames are counted as foreign and skipped — but a COMPAT QR still cannot be decoded by a FAST receiver. If nothing decodes, check the scheme on **both** ends first.

---

## 10. Tuning

| Knob | Effect |
|---|---|
| `chunkLen` | bytes per QR. Bigger = fewer frames, but harder to scan. 60–120 is a good range |
| `redundancy` | extra frames beyond the minimum. 0.5 = fast/clean, 2.0+ = harsh conditions |
| `ecLevel` | QR error correction. `h` survives the most damage, shrinks payload most |
| `fps` | match the display; 10–15 is usually plenty |
| `scale` / `quietZone` | module size / border — raise both if scanning is marginal |

Lighting and viewing angle dominate decode rate long before any of these matter.

---

## 11. Troubleshooting

| Symptom | Likely cause |
|---|---|
| `Failed to load native library` | `.so`/`.dll` not shipped or not on the search path — use `VqrLib.useLibrary(path:)` |
| Android: app won't start, page-size error | 16 KB alignment missing — see §2 |
| Android: `VqrCapture` throws | expected — capture is compiled out, use `pushGray` |
| Nothing decodes, `missedFrames` rising | no QR in frame: too small, blurry, out of frame |
| Nothing decodes, `foreignFrames` rising | scheme mismatch, or scanning someone else's QR |
| Sheared / smeared image | row stride ignored — see §5 |
| UI freezes while sending | PNG renders on the UI isolate — see §6 |
| `panic inside vqrlib` | now contained as a skipped frame; check `rx.lastPanic` if exposed |

**Best single diagnostic:** render the exact bytes you are feeding the decoder and *look at them*. `apps/flutter_android_demo` has a "Show what the decoder sees" button that does exactly this via `dart:ui.decodeImageFromPixels`. If the QR looks wrong there, the plane is wrong; if it looks sharp, it is resolution or lighting.

---

## 12. Know the limits

- **Bandwidth is low.** Think kilobytes per minute — keys, tokens, small documents across an air gap.
- **No acknowledgement channel.** The sender loops forever and cannot know the receiver finished. Add your own confirmation.
- **QR is plaintext and photographable.** The protocol gives integrity, **not confidentiality and not authentication**. Encrypt sensitive payloads yourself.
