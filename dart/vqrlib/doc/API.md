# vqrlib Dart API

Package: `vqrlib` · Dart `^3.4.0` · bindings for the `vqrlib_ffi` Rust cdylib.

Everything below is exported from `package:vqrlib/vqrlib.dart`:

```dart
import 'package:vqrlib/vqrlib.dart';
```

Conventions used throughout:

* **No raw pointers in the public API.** Every buffer that Rust `malloc`'d is
  copied into a Dart `Uint8List` and released with `vqr_free()` inside a
  `finally` block. You never allocate or free native memory yourself.
* **`dispose()` is idempotent** on every handle-owning class, and using a
  disposed object throws `VqrDisposedException` — never a segfault.
* **Handles are single-isolate.** Create and use a sender / receiver / capture
  on the same isolate. Do not send them over ports.

---

## Contents

1. [VqrLib](#vqrlib)
2. [VqrSender](#vqrsender)
3. [VqrReceiver](#vqreceiver)
4. [VqrCapture](#vqrcapture)
5. [EncodeConfig](#encodeconfig)
6. [Enums](#enums)
7. [Image value types](#image-value-types)
8. [Streams](#streams)
9. [Errors](#errors)
10. [Buffer helpers](#buffer-helpers)

---

## VqrLib

Native library resolution + one-shot helpers.
Source: `lib/src/native_lib.dart`.

| member | kind |
|---|---|
| `VqrLib.open({String? path, bool setDefault = true})` | static factory |
| `VqrLib.instance` | static getter |
| `VqrLib.useLibrary({String? path})` | static method |
| `VqrNative get ffi` | property |
| `String? get libraryPath` | property |
| `String get version` | property |
| `bool get captureCompiledIn` | property |
| `static Uint8List encodeGif(List<int> data, {EncodeConfig config, VqrLib? lib})` | one-shot |
| `static Uint8List decodeGifFile(String path, {Scheme scheme, VqrLib? lib})` | one-shot |

### `VqrLib.open({String? path, bool setDefault = true}) → VqrLib`

Loads the native library.

* **`path`** — explicit DLL/`.so`/`.dylib` path. If omitted, the
  `VQRLIB_LIBRARY` environment variable is used; if that is unset the resolver
  searches candidate directories (see `doc/BINDING.md` §Library resolution).
* **`setDefault`** — when `true` (default) the result becomes
  `VqrLib.instance`, so `VqrSender`, `VqrReceiver` and `VqrCapture` pick it up
  without an explicit `lib:` argument.
* **Throws** `VqrLibraryNotFoundException` whose `attempted` list contains every
  path/strategy tried.

```dart
final lib = VqrLib.open(path: r'C:\P\200.DEV\vqrlib\core\target\release\vqrlib_ffi.dll');
print(lib.version);      // 0.1.0
print(lib.libraryPath);  // the path above
```

### `VqrLib.instance → VqrLib`

Lazily-resolved default library. Every other class defaults to it.

```dart
final sender = VqrSender(payload); // uses VqrLib.instance
```

### `VqrLib.useLibrary({String? path}) → void`

Re-points `VqrLib.instance` (equivalent to `open(path: path)`). Useful in tests
or when a Flutter app locates the library at runtime.

### `ffi → VqrNative`

The raw ffigen bindings, if you need an export that has no Dart wrapper.
Do not call `vqr_free` yourself on a pointer you did not just obtain here.

### `libraryPath → String?`

Where the library came from (`null` only for `DynamicLibrary.process()` on iOS).

### `version → String`

`vqr_version()`, e.g. `"0.1.0"`. `"unknown"` if the native call returns NULL.

### `captureCompiledIn → bool`

`false` when the library was built with `--no-default-features` (capture
compiled out — the Android case). `VqrCapture.open` then throws with a message
telling you to push frames with `VqrReceiver.pushGray` instead.

```dart
if (!VqrLib.instance.captureCompiledIn) {
  // Use the platform camera (CameraX / AVFoundation) and pushGray() its frames.
}
```

### `VqrLib.encodeGif(List<int> data, {EncodeConfig config, VqrLib? lib}) → Uint8List`

One-shot payload → animated GIF bytes.

* **Throws** `VqrException` if `data` is empty or the encoder fails
  (`nativeMessage` carries the Rust error).

```dart
final gif = VqrLib.encodeGif(utf8.encode('hello'),
    config: const EncodeConfig(chunkLen: 40, fps: 10));
File('out.gif').writeAsBytesSync(gif);
```

### `VqrLib.decodeGifFile(String path, {Scheme scheme = Scheme.fast, VqrLib? lib}) → Uint8List`

Decodes every frame of a GIF / still image file and returns the reassembled
payload.

* **Throws** `VqrException` if the file cannot be read or contains no complete
  transfer for `scheme`.

```dart
final text = utf8.decode(VqrLib.decodeGifFile('out.gif'));
```

---

## VqrSender

Payload bytes → prepared QR transfer (frames are encoded up-front).
Source: `lib/src/sender.dart`.

```dart
final cfg = EncodeConfig(
  chunkLen: 80,
  scheme: Scheme.fast,
  redundancy: 1.0,
  fps: 12,
);
final sender = VqrSender(payload, config: cfg);
sender.frameCount;         // int
sender.loopDuration;       // Duration
sender.wirePayloadLen;     // int
sender.wireFrame(0);       // Uint8List
sender.renderPng(0);       // Uint8List
sender.renderRgba(0);      // RgbaImage
sender.gifBytes();         // Uint8List
sender.dispose();
```

### `VqrSender(List<int> payload, {EncodeConfig config = EncodeConfig.defaults, VqrLib? lib})`

Encodes `payload`.

* **Throws** `VqrException` for an empty payload or a rejected configuration.

### Properties

| getter | type | meaning |
|---|---|---|
| `payloadLen` | `int` | original payload size in bytes |
| `wirePayloadLen` | `int` | bytes the frames carry after compression |
| `frameCount` | `int` | number of QR frames in the animation loop |
| `loopDurationSeconds` | `double?` | seconds per loop (`null` if unknown) |
| `loopDuration` | `Duration` | `loopDurationSeconds` as a `Duration` |
| `isDisposed` | `bool` | `true` after `dispose()` |

All of them throw `VqrDisposedException` after disposal; the numeric ones throw
`VqrException` if the native call reports an error (`-1`).

### `wireFrame(int index) → Uint8List`

Protocol bytes for frame `index`: `"blockCode/chunkLen/total|payload"`.
Feed these straight to `VqrReceiver.pushWire` — no QR involved.

* **Throws** `RangeError` if `index` is outside `0 .. frameCount-1`;
  `VqrException` on a native failure.

### `wireFrames → List<Uint8List>`

All frames' protocol bytes, in order (convenience over a loop of `wireFrame`).

### `renderPng(int index) → Uint8List`

PNG bytes for one frame. **Throws** `RangeError` / `VqrException`.

### `renderRgba(int index) → RgbaImage`

RGBA8888 render (`bytes.length == width * height * 4`).
**Throws** `RangeError` / `VqrException`.

### `renderGray(int index) → GrayFrame`

8-bit grayscale render (`bytes.length == width * height`).
**Throws** `RangeError` / `VqrException`.

### `gifBytes() → Uint8List`

The whole transfer as one looping animated GIF.
**Throws** `VqrException`.

### `dispose() → void`

Releases the native sender (`vqr_sender_free`). Safe to call repeatedly.

---

## VqrReceiver

QR frames / images → reassembled payload.
Source: `lib/src/receiver.dart`.

```dart
final rx = VqrReceiver(scheme: Scheme.fast);
final result = rx.pushPng(pngBytes);   // PushResult
if (result == PushResult.complete) {
  final data = rx.takeData()!;
}
rx.dispose();
```

### `VqrReceiver({Scheme scheme = Scheme.fast, VqrLib? lib})`

The scheme **must** match the sender's; frames from the other scheme are
rejected (the native core reports a CRC / integrity error, surfaced as
`VqrException`).

### Push methods

All return a `PushResult` and throw `VqrException` when the native call returns
`-1`.

| method | input | notes |
|---|---|---|
| `pushWire(List<int> frame)` | protocol bytes from `VqrSender.wireFrame` | no QR decoding |
| `pushGray(int width, int height, Uint8List pixels)` | 8-bit grayscale, row-major | the camera path |
| `pushRgba(int width, int height, Uint8List pixels)` | RGBA8888, row-major | Flutter `ui.Image` pixel buffers |
| `pushPng(Uint8List bytes)` | in-memory PNG/JPEG | files, clipboard images |

```dart
// Push the same frame repeatedly: harmless, the fountain code deduplicates.
for (final f in sender.wireFrames) {
  if (rx.pushWire(f) == PushResult.complete) break;
}
```

### Status getters

| getter | type | meaning |
|---|---|---|
| `isComplete` | `bool` | payload fully reassembled |
| `progress` | `double` | `0.0 ..= 1.0` (clamped; `0.0` when unknown) |
| `totalChunks` | `int` | total source blocks, `-1` while unknown |
| `receivedChunks` | `int` | blocks recovered so far |
| `missedFrames` | `int` | frames offered with no readable QR code |
| `foreignFrames` | `int` | QR frames belonging to something that is not a vqrlib transfer |
| `scheme` | `Scheme` | the scheme this receiver decodes |
| `isDisposed` | `bool` | `true` after `dispose()` |
| `lastError` | `String?` | last native error on this thread (`null` = none) |

### `takeData() → Uint8List?`

Takes the completed payload out of the receiver.

* Returns **`null`** when the transfer is not complete — this is *not* an error;
  keep pushing frames.
* Throws `VqrDisposedException` after `dispose()`.

### `reset() → void`

Clears all state so the same receiver can take a brand-new transfer.

### `dispose() → void`

Releases the native receiver (`vqr_receiver_free`). Idempotent.

---

## VqrCapture

Frame sources: webcam, screen, clipboard, file.
Source: `lib/src/capture.dart`. **Only available when the native library was
built with the `capture` feature** (desktop). On Android, capture is compiled
out — use the platform camera and `VqrReceiver.pushGray`.

```dart
final cap = VqrCapture.open(CaptureKind.screen);
final rx = VqrReceiver();
GrayFrame? f;
while ((f = cap.nextGray()) != null) {
  if (rx.pushGray(f!.width, f.height, f.bytes) == PushResult.complete) break;
}
```

### `VqrCapture.open(CaptureKind kind, {String? arg, int width = 0, int height = 0, VqrLib? lib}) → VqrCapture`

| `kind` | `arg` |
|---|---|
| `CaptureKind.webcam` | device index as a decimal string, or `null` for the default camera |
| `CaptureKind.screen` | monitor index as a decimal string, or `null` for the primary monitor |
| `CaptureKind.clipboard` | ignored |
| `CaptureKind.file` | path to a GIF / still image / directory of images |

`width`/`height` are the *requested* capture size; `0` means "source default".

**Throws** `VqrException` when the source cannot be opened (missing file,
device busy, capture compiled out).

### Convenience factories

```dart
VqrCapture.webcam(index: 1);
VqrCapture.screen(monitor: 0);
VqrCapture.clipboard();
VqrCapture.file('C:/path/to/transfer.gif');
```

### `nextGray() → GrayFrame?`

Pulls the next grayscale frame.

* **`null` means "nothing new right now"** — the normal polling answer, *not* a
  failure. The wrapper clears the thread-local error slot before the call so it
  can tell "nothing new" apart from a real error.
* **Throws** `VqrException` on a genuine failure (device disappeared, capture
  error).
* **Throws** `VqrDisposedException` after `dispose()`.

Poll at a sane rate (20–100 ms); the file source paces frames at the encoded
fps, so a tight spin loop just collects `null`s.

### `description → String`

Human-readable source description, e.g.
`"file: C:\...\transfer.gif (3 frames)"`.
**Throws** `VqrException` / `VqrDisposedException`.

### `VqrCapture.listCameras({VqrLib? lib}) → List<String>`

Available webcam identifiers. Returns `[]` when there are no cameras
(the native call returns an empty buffer, which is *not* an error).
**Throws** `VqrException` when capture is not compiled into the build.

### `kind → CaptureKind` / `isDisposed → bool`

As named.

### `dispose() → void`

Closes the source and releases the device (`vqr_capture_close`). Idempotent —
**always call it**, or a webcam stays claimed.

---

## EncodeConfig

Sender options. Every field is nullable; **`null` means "use the library
default"**, so you never have to know the C sentinels.
Source: `lib/src/encode_config.dart`.

```dart
const cfg = EncodeConfig(
  scheme: Scheme.fast,
  chunkLen: 80,
  redundancy: 1.0,
  compressed: true,
  ecLevel: EcLevel.medium,
  scale: 6,
  quietZone: 4,
  fps: 12,
);
```

| field | type | library default | Dart value that selects the default |
|---|---|---|---|
| `scheme` | `Scheme?` | `fast` | `null` |
| `chunkLen` | `int?` | 100 | `null` or `<= 0` |
| `redundancy` | `double?` | 0.5 | `null` or `< 0` |
| `compressed` | `bool?` | on | `null` |
| `ecLevel` | `EcLevel?` | `medium` | `null` |
| `scale` | `int?` | 6 | `null` or `<= 0` |
| `quietZone` | `int?` | 4 | `null` or `< 0` |
| `fps` | `int?` | 12 | `null` or `<= 0` |

Other members:

* `EncodeConfig.defaults` — the all-defaults constant.
* `copyWith(...)` — immutable update.
* `applyTo(Pointer<VqrEncodeConfig> cfg)` — writes the sentinel-encoded struct
  (used internally; public for advanced FFI use).
* `EncodeConfig.fromNativeStruct(VqrEncodeConfig cfg)` — inverse, e.g. after
  calling `vqr_encode_config_default`.

```dart
final defaults = withEncodeConfigStruct((p) {
  VqrLib.instance.ffi.vqr_encode_config_default(p);
  return EncodeConfig.fromNativeStruct(p.ref);
});
```

---

## Enums

### `Scheme`

| value | code | meaning |
|---|---|---|
| `Scheme.fast` | 0 | RaptorQ (RFC 6330): any *k* distinct frames reconstruct |
| `Scheme.compat` | 1 | byte-for-byte `github.com/divan/txqr` (Go) compatible |

`Scheme.fromCode(int)`, `Scheme.code`, `Scheme.wireName` (`"fast"` / `"compat"`).

### `EcLevel`

`low` (L, ~7%), `medium` (M, ~15%, default), `high` (Q, ~25%),
`highest` (H, ~30%). `EcLevel.fromCode`, `.code`, `.label`.

### `PushResult`

| value | code | meaning |
|---|---|---|
| `skipped` | 0 | nothing usable (no QR / foreign QR) |
| `accepted` | 1 | frame ingested, transfer incomplete |
| `complete` | 2 | frame ingested **and** the transfer just completed |
| `error` | -1 | native failure (the Dart wrappers throw instead) |

`PushResult.fromCode(int)`, `.code`, `.ingested` (`accepted || complete`).

### `CaptureKind`

`webcam` (0), `screen` (1), `clipboard` (2), `file` (3). `.code`,
`CaptureKind.fromCode(int)`.

---

## Image value types

Source: `lib/src/images.dart`. Plain immutable value objects.

### `GrayFrame`

| member | type | notes |
|---|---|---|
| `GrayFrame(int width, int height, Uint8List bytes)` | ctor | row-major, no padding |
| `width`, `height` | `int` | pixels |
| `bytes` | `Uint8List` | `width * height` bytes |
| `copy()` | `GrayFrame` | defensive copy |

### `RgbaImage`

| member | type | notes |
|---|---|---|
| `RgbaImage(int width, int height, Uint8List bytes)` | ctor | R,G,B,A per pixel |
| `width`, `height` | `int` | pixels |
| `bytes` | `Uint8List` | `width * height * 4` bytes |
| `toGray()` | `GrayFrame` | Rec. 709 luma conversion |
| `copy()` | `RgbaImage` | defensive copy |

---

## Streams

Source: `lib/src/stream_api.dart`. The shape a Flutter UI usually wants.

### `receiveFrom(VqrCapture cap, {Scheme scheme = Scheme.fast, VqrReceiver? receiver, Duration poll = 80ms, Duration? timeout}) → Stream<ReceiveEvent>`

Polls `cap` on the **current isolate** with `Timer.periodic` and feeds a
receiver.

* Emits `ReceiveProgress` whenever progress changes.
* Emits `ReceiveCompleted(payload)` and closes when the transfer completes.
* Forwards capture/receiver errors with `addError`, then closes.
* Cancelling the subscription stops the timer (`onCancel`).
* `timeout` (optional) closes the stream with a `VqrException` if nothing
  completes in time.
* **Ownership:** the caller owns `cap` and `receiver`; they are *not* disposed
  for you (so you can still read `rx.missedFrames` afterwards). If no
  `receiver` is passed, an internal one is created and disposed on close.

```dart
final cap = VqrCapture.screen();
final rx = VqrReceiver(scheme: Scheme.fast);

final sub = receiveFrom(cap, receiver: rx, timeout: const Duration(seconds: 30))
    .listen(
  (event) {
    switch (event) {
      case ReceiveProgress(:final progress):
        setState(() => p = progress);
      case ReceiveCompleted(:final payload):
        setState(() => result = utf8.decode(payload));
    }
  },
  onError: (Object e) => showError(e),
  onDone: () => cap.dispose(),
);

// later, to abort:
await sub.cancel();
```

### `ReceiveEvent` (sealed)

| member | type | notes |
|---|---|---|
| `isCompleted` | `bool` | `true` for `ReceiveCompleted` |
| `payload` | `Uint8List?` | non-null only when completed |
| `progress` | `double` | `0.0 ..= 1.0` (1.0 when completed) |

Factories: `ReceiveEvent.progress({progress, totalChunks, receivedChunks, framesPushed})`,
`ReceiveEvent.completed(Uint8List payload)`.

### `ReceiveProgress`

`progress`, `totalChunks` (`-1` unknown), `receivedChunks`, `framesPushed`.

### `ReceiveCompleted`

`payload` — the reassembled bytes.

---

## Errors

Source: `lib/src/errors.dart`.

| class | thrown when |
|---|---|
| `VqrException` | base class: any native failure. `message` (Dart side), `nativeMessage` (`vqr_last_error()`), `operation` |
| `VqrDisposedException` | a disposed sender / receiver / capture was used |
| `VqrLibraryNotFoundException` | the native library could not be loaded; `attempted` lists every path tried |

```dart
try {
  VqrCapture.open(CaptureKind.webcam);
} on VqrLibraryNotFoundException catch (e) {
  stderr.writeln('library missing, tried: ${e.attempted}');
} on VqrException catch (e) {
  stderr.writeln('${e.operation}: ${e.message} / ${e.nativeMessage}');
}
```

---

## Buffer helpers

Source: `lib/src/buffers.dart`. Public so that advanced code (or your own FFI
experiments) can follow the same memory rules.

| function | purpose |
|---|---|
| `Uint8List? takeBytes(VqrNative ffi, Pointer<Uint8> ptr, int length)` | copy a Rust buffer into Dart **and** `vqr_free()` it in `finally`; `nullptr` → `null` |
| `String? takeString(VqrNative ffi, Pointer<Uint8> ptr, int length)` | same, UTF-8 decoded |
| `String? lastNativeError(VqrNative ffi)` | copy of `vqr_last_error()` (`null` when none) |
| `void clearNativeError(VqrNative ffi)` | `vqr_clear_error()` |
| `T withNativeBytes<T>(Uint8List data, T Function(Pointer<Uint8>) body)` | scratch input buffer (`malloc` + `free` in `finally`) |
| `T withNativeString<T>(String value, T Function(Pointer<Utf8>) body)` | scratch NUL-terminated UTF-8 input |
| `T withEncodeConfigStruct<T>(T Function(Pointer<VqrEncodeConfig>) body)` | scratch `VqrEncodeConfig` struct |
| `Uint8List? callOutLen(VqrNative ffi, Pointer<Uint8> Function(Pointer<Size>) fn)` | call a `f(size_t*)` API, copy + free the result |
| `({int width, int height, Uint8List bytes})? callOutWhLen(VqrNative ffi, fn)` | call a `f(int32*, int32*, size_t*)` render API |

**Rule:** buffers *returned by* the library are freed with `vqr_free` only.
Buffers allocated by Dart for inputs use `package:ffi`'s allocator. Never mix.
