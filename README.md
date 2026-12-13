# vqrlib


**Device-to-device data transfer over animated QR codes.**

One screen flashes a stream of QR codes. Another device watches — with a camera, a
screen grab, the clipboard, or a file — and reconstructs the payload. No network,
no pairing, no handshake. Frame order does not matter and frame loss is tolerated.

Built on the [`divan/txqr`](https://github.com/divan/txqr) protocol via the pure-Rust
[`txqr`](https://docs.rs/txqr) crate, with **Java JNI** and **Dart FFI** bindings and
four demo apps.

Another project that helps was [`fast_qr`](https://github.com/erwanvivien/fast_qr) 
and [`raptorqr`](https://github.com/infrost/RaptorQR) that motivated me to make fast mode (not as fast as raptorqr because I don’t have nice smartphone).

Objective is to have a full example repository with code that works on Java 17+, Flutter, Windows, Linux and Android

Note: This whole codebase has been generated thanks to IA with agentic tool using Qwen 3.8 27B and Qwen4-35-A3B

---

## What's in the box

```
core/                     Rust workspace
  vqrlib-core/            safe API: Sender, Receiver, EncodeConfig, Scheme, render
  vqrlib-capture/         desktop frame sources: webcam · screen · clipboard · file
  vqrlib-ffi/             C ABI cdylib  (38 exports)  → Dart / Flutter
  vqrlib-jni/             JNI cdylib    (30 exports)  → Java / Android

dart/vqrlib/              Dart FFI package + full documentation
java/vqrlib-java/         Java binding
java/javafx-demo/         JavaFX desktop demo        (Send + Receive)
android/                  Plain Android app, Kotlin + CameraX → JNI   (Send + Receive)
apps/flutter_desktop_demo/  Flutter Windows app     (Send + Receive)
apps/flutter_android_demo/  Flutter Android app     (Send + Receive)
apps/flutter_android_simple/ Flutter Android app    (VQR — Send + Receive, multi-QR)

docs/                     PROTOCOL.md · ARCHITECTURE.md
scripts/                  build-rust.ps1 · build-rust.sh
```

---

## VQR — the simple Android app

`apps/flutter_android_simple/` is a minimal sender/receiver app for Android 10–17.
It opens on **Receive** (camera → system save dialog, no storage permission), and
**Send** flashes a file as a loop of animated QR codes — optionally brotli-compressed,
with the original file name encoded into the transfer so the receiver can propose it.

Send mode supports **1/2/4 QR channels**: the same frame loop, phase-shifted across
channels (2 → 0 and ½; 4 → 0, ¼, ½, ¾), and from the second loop on each channel
plays the frames in a fresh random order — every frame still runs exactly once per
loop. The Receive side ingests up to that many codes per camera frame, which speeds
long transfers up (the fountain decoder is order-agnostic).

<table>
  <tr>
    <td><img src="apps/flutter_android_simple/doc/screenshots/device-send-1-channel.png" width="260" alt="Send mode with 1 QR channel"></td>
    <td><img src="apps/flutter_android_simple/doc/screenshots/device-send-4-channels.png" width="260" alt="Send mode with 4 phase-shifted QR channels"></td>
  </tr>
  <tr>
    <td><em>Send mode — 1 QR channel</em></td>
    <td><em>Send mode — 4 phase-shifted QR channels</em></td>
  </tr>
</table>

> Screenshots captured from the running app on a real device via
> `adb exec-out screencap -p`.

---

## Quick start

### 1. Build the native libraries

```powershell
./scripts/build-rust.ps1              # host + all Android ABIs
./scripts/build-rust.ps1 -HostOnly    # host only
```

On Linux (including WSL):

```bash
./scripts/build-rust.sh               # host + all Android ABIs
./scripts/build-rust.sh --host-only   # host only
```

Android builds locate the NDK automatically (`ANDROID_NDK_HOME`,
`ANDROID_HOME`, or the usual install locations) and generate the
machine-specific `core/.cargo/config.toml` from `config.toml.example` —
nothing machine-specific is stored in the repository.

Produces:

| Target | Artifacts |
|---|---|
| Host (Windows) | `core/target/release/vqrlib_ffi.dll`, `vqrlib_jni.dll` |
| Host (Linux) | `core/target/release/libvqrlib_ffi.so`, `libvqrlib_jni.so` |
| Android arm64 | `core/target/aarch64-linux-android/release/libvqrlib_{ffi,jni}.so` |
| Android armv7 | `core/target/armv7-linux-androideabi/release/…` |
| Android x86_64 | `core/target/x86_64-linux-android/release/…` |

Android builds pass `--no-default-features` deliberately — see
[The Android split](#the-android-split) below.

### 2. Run a demo

**JavaFX desktop**
```powershell
cd java
./build.ps1
./run-demo.ps1
```

**Flutter desktop (Windows)**
```powershell
cd apps/flutter_desktop_demo
flutter pub get
flutter run -d windows
```

**JavaFX desktop (Linux / WSL)**
```bash
cd java/javafx-linux-demo
./build.sh        # or ./run-test.sh for the headless round-trip test
./run.sh
```

**Flutter desktop (Linux / WSL)**
```bash
cd apps/flutter_linux_desktop_demo
./run-linux.sh    # builds the bundle if needed, then launches it
```

**Web receiver (single HTML file, no server)**
```powershell
./scripts/build-web-receiver.ps1   # builds core/vqrlib-wasm + bakes it into web/receiver.html
```
Then just open `web/receiver.html` in a browser (file:// works — the camera
only needs a secure context, which file:// is). Receive-only: it scans the
animated QR codes with the webcam and lets you copy/download the payload.
Regenerate after Rust changes; `web/test-receiver.js` / `web/test-e2e.js`
(Node) smoke-test the embedded module.

**Flutter Android**
```powershell
cd apps/flutter_android_demo
flutter pub get
flutter run -d <device-id>
```

**Plain Android (Kotlin + CameraX)**
```powershell
cd android
./gradlew.bat assembleDebug
# APK: app/build/outputs/apk/debug/app-debug.apk
```

Every app has a **Send** mode and a **Receive** mode — including on desktop.

---

## Using the library

### Dart / Flutter

```dart
import 'package:vqrlib/vqrlib.dart';

// Send
final sender = VqrSender(
  Uint8List.fromList('mon_message'.codeUnits),
  config: EncodeConfig(chunkLen: 80, redundancy: 1.0, fps: 12),
);
for (var i = 0; i < sender.frameCount; i++) {
  showImage(Image.memory(sender.renderPng(i)));   // loop these
}
sender.dispose();

// Receive
final rx = VqrReceiver(scheme: Scheme.fast);
final cap = VqrCapture.open(CaptureKind.screen);
await for (final event in receiveFrom(cap, scheme: Scheme.fast)) {
  if (event case ReceiveCompleted(:final payload)) {
    print(utf8.decode(payload));
  }
}
```

Full API: [`dart/vqrlib/doc/API.md`](dart/vqrlib/doc/API.md)

### Java

```java
try (var sender = new VqrSender(payload, EncodeConfig.robust())) {
    for (int i = 0; i < sender.frameCount(); i++) {
        display(sender.renderPng(i));
    }
}

try (var rx = new VqrReceiver(Scheme.FAST)) {
    while (!rx.isComplete()) {
        GrayFrame f = capture.nextGray();
        if (f != null) rx.pushGray(f.width(), f.height(), f.pixels());
    }
    byte[] payload = rx.takeData();
}
```

Full API: [`java/README.md`](java/README.md)

### Rust

```rust
use vqrlib_core::{EncodeConfig, Receiver, Sender, Scheme, PushOutcome};

let sender = Sender::new(data, EncodeConfig::default())?;
let mut rx = Receiver::with_scheme(Scheme::Fast);
for i in 0..sender.frame_count() {
    if rx.push_wire_frame(sender.wire_frame(i)?)? == PushOutcome::Complete { break; }
}
assert_eq!(rx.take_data().unwrap(), data);
```

---

## The four receive sources

Desktop builds can pull QR frames from anywhere:

| Source | How | Notes |
|---|---|---|
| **Webcam** | `CaptureKind.webcam` | MSMF / AVFoundation / V4L2 via `nokhwa` |
| **Screen** | `CaptureKind.screen` | whole-monitor grab via `xcap` |
| **Clipboard** | `CaptureKind.clipboard` | picks up a pasted or PrintScreen'd image |
| **File** | `CaptureKind.file` | GIF / PNG / JPEG / directory of images |

**The fastest way to see a full round trip on one machine:** Send mode → *Save GIF*
→ Receive mode → *File source* → pick the GIF. No camera required.

---

## The Android split

This is the one architectural thing worth understanding before you touch the
Android code.

**The `capture` feature is compiled OUT of every Android build.** `nokhwa`, `xcap`,
and `arboard` do not target Android. So on Android:

- `CaptureKind.webcam` / `.screen` / `.clipboard` → **fail** (stub symbols return
  `"capture sources are not compiled into this build"`)
- `CaptureKind.file` → **also unavailable** (it lives in the capture crate too)
- Camera frames come from the **platform** and are pushed into Rust:

```
Flutter camera plugin / Android CameraX
        ↓  YUV_420_888 → Y plane → grayscale bytes
rx.pushGray(width, height, yBytes)      ← crosses into Rust here
```

This is not a compromise. The Y plane of a YUV camera frame *is* grayscale, so
Rust gets exactly what it wants and the platform owns the hard part — permissions,
lifecycle, camera HAL.

**The trap:** the Y plane's `rowStride` is usually **larger** than the image width.
You must copy row-by-row. A bulk copy shears every row and nothing ever decodes.
Both Android apps do this correctly and have unit tests proving it at a realistic
640×480 with a 1088-byte stride.

For a no-camera Android demo, use `VqrLib.decodeGifFile` (one-shot, lives in core,
not the capture layer).

---

## Two wire schemes

| | `Fast` (default) | `Compat` |
|---|---|---|
| Code | RaptorQ (RFC 6330) | Luby Transform |
| Reconstruct | any `k` distinct frames | any `k` distinct frames |
| Interop | vqrlib only | **unmodified Go `divan/txqr` readers** |
| Compression | supported | never (breaks byte-exactness) |
| Speed | fast decode | slower decode |

Both ends must agree on the scheme. See [`docs/PROTOCOL.md`](docs/PROTOCOL.md) for
the wire format and how to tune `chunkLen`, `redundancy`, EC level, and fps.

---

## Compression & filenames (the vqrlib envelope)

Senders can opt into two payload-level extras that travel **inside** the
transfer, in a tiny `VQRE` envelope the receiver auto-detects — so receivers
need no matching configuration, and transfers without the envelope (including
Go-txqr `Compat` traffic) are untouched:

* **Brotli compression** — set `brotli: true` (Dart/Rust), `.brotli(true)`
  (Java), or tick the **Compress (brotli)** button in the demo apps. Skipped
  automatically when brotli cannot shrink the data; the receiver decompresses
  before handing you `data`/`takeData()`.
* **Suggested filename** — set `filename: 'report.pdf'` / `.filename(...)`.
  Receivers expose it (`rx.filename` / `rx.filename()` / `vqr_receiver_filename_*`
  / `vqr_wasm_filename_*`) and every demo pre-fills its save dialog with it.
  Paths are reduced to a bare, sanitized file name.

```dart
final sender = VqrSender(bytes,
    config: const EncodeConfig(brotli: true, filename: 'quarterly report.pdf'));
// … receiver side:
// rx.isComplete → rx.filename == 'quarterly report.pdf', rx.takeData() decompressed
```

---

## Testing

| Suite | Command | Result |
|---|---|---|
| Rust core | `cargo test -p vqrlib-core` | 22 pass |
| Java | `java/run-test.ps1` | 17 pass |
| Dart | `cd dart/vqrlib && dart test` | 34 pass |
| Flutter desktop | `cd apps/flutter_desktop_demo && flutter test` | 8 pass |
| Flutter Android (host) | `cd apps/flutter_android_demo && flutter test` | 9 pass |
| Flutter Android (emulator) | `flutter test integration_test/app_test.dart` | 6 pass |

The Rust suite covers out-of-order frames, 2/3 frame loss with high redundancy,
duplicate frames, foreign-QR rejection, cross-transfer isolation, and render→scan
self-consistency through the grayscale / RGBA / PNG / GIF paths.

---

## Know the limits

- **Bandwidth is genuinely low.** A QR holds a few hundred bytes at maybe 10/sec.
  Think **kilobytes per minute** — keys, tokens, small documents across an air
  gap. Not video.
- **There is no acknowledgement channel.** The sender loops forever and cannot know
  the receiver finished. That is inherent to txqr. Add your own confirmation (a
  return QR, a beep, a button) if you need it.
- **QR codes are plaintext and photographable.** The protocol gives integrity
  (CRC32 in `Fast`), **not confidentiality and not authentication**. Encrypt
  sensitive payloads before handing them over.
- **Lighting and angle dominate** decode rate long before any protocol parameter
  matters.

---

## Documentation map

| Read | For |
|---|---|
| [`docs/PROTOCOL.md`](docs/PROTOCOL.md) | wire format, schemes, parameter tuning |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | layer stack, the platform split |
| [`dart/vqrlib/doc/API.md`](dart/vqrlib/doc/API.md) | Dart API reference |
| [`dart/vqrlib/doc/BINDING.md`](dart/vqrlib/doc/BINDING.md) | how the Dart↔Rust FFI works |
| [`dart/vqrlib/doc/BUILD.md`](dart/vqrlib/doc/BUILD.md) | building for every target |
| [`java/README.md`](java/README.md) | Java + JavaFX |

---

## License

Apache-2.0, matching the underlying `txqr` crate.
