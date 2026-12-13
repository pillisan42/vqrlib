# vqrlib architecture

vqrlib transfers data between two devices over **animated QR codes** — an
air-gapped, unidirectional visual channel. One screen flashes QR codes in a loop;
the other watches with a camera, grabs the screen, reads the clipboard, or opens a
file.

The protocol is `divan/txqr`. The codec is the pure-Rust `txqr` crate. Everything
above it is ours.

---

## Layer stack

```
┌──────────────────────────────────────────────────────────────────────┐
│  DEMOS                                                               │
│  Flutter desktop · Flutter Android · JavaFX · Android (plain)          │
└──────────────────────────────────────────────────────────────────────┘
              │                                   │
┌─────────────▼─────────────┐     ┌──────────────▼──────────────┐
│  DART BINDING             │     │  JAVA BINDING               │
│  dart/vqrlib              │     │  java/vqrlib-java           │
│  dart:ffi + ffigen        │     │  JNI                        │
│  VqrSender/VqrReceiver/…  │     │  VqrSender/VqrReceiver/…    │
└─────────────┬─────────────┘     └──────────────┬──────────────┘
              │ C ABI                            │ JNI
┌─────────────▼─────────────┐     ┌──────────────▼──────────────┐
│  vqrlib-ffi  (cdylib)     │     │  vqrlib-jni   (cdylib)      │
│  vqr_* symbols            │     │  Java_org_vqrlib_* symbols    │
│  panic-guarded, malloc/   │     │  panic-guarded, throws        │
│  vqr_free buffers         │     │  VqrException                 │
└─────────────┬─────────────┘     └──────────────┬──────────────┘
              └──────────────┬───────────────────┘
┌───────────────────────────▼──────────────────────────────────────────┐
│  vqrlib-core  (safe Rust)                                            │
│  Sender · Receiver · EncodeConfig · Scheme · Rendered/FrameSource     │
└───────────────────────────┬──────────────────────────────────────────┘
┌───────────────────────────▼──────────────────────────────────────────┐
│  vqrlib-capture  (DESKTOP ONLY — feature-gated)                      │
│  webcam (nokhwa) · screen (xcap) · clipboard (arboard) · file        │
└───────────────────────────┬──────────────────────────────────────────┘
┌───────────────────────────▼──────────────────────────────────────────┐
│  txqr 0.2  (third party)                                             │
│  RaptorQ "Fast" · Luby-Transform "Compat" · deflate · qrcode · rqrr │
└──────────────────────────────────────────────────────────────────────┘
```

---

## What each layer is responsible for

### `core/vqrlib-core` — the safe Rust API
The only place transfer *semantics* live. Knows nothing about FFI, cameras, or UIs.

- **`Sender`** — payload in, QR frames out. Does all chunking, fountain encoding,
  and QR matrix generation **up front**, so displaying frame *i* is a lookup and
  never stalls the animation timer.
- **`Receiver`** — accepts frames from any source, in any order, with losses.
  Returns a `PushOutcome` (`Skipped` / `Accepted` / `Complete`) so a live camera
  loop can distinguish "nothing there yet" from "done".
- **`EncodeConfig`** — every tunable, with sane defaults.
- **`render`** — QR matrices → RGBA / grayscale / PNG.
- **`FrameSource`** trait — the capture contract, defined here so the FFI can speak
  it without depending on any camera library.

### `core/vqrlib-capture` — desktop frame sources
Implements `FrameSource` four ways. **Desktop only.** Every source produces 8-bit
grayscale frames ready for `Receiver::push_gray`.

| Source | Crate | Notes |
|---|---|---|
| Webcam | `nokhwa` | MSMF / AVFoundation / V4L2 |
| Screen | `xcap` | whole-monitor grab |
| Clipboard | `arboard` | reports a frame only when the image changes |
| File | `image` | GIF / PNG / JPEG / directory of images, looping playback |

**Not compiled into Android builds.** nokhwa, xcap, and arboard do not target
Android. Android builds pass `--no-default-features`.

### `core/vqrlib-ffi` — C ABI for Dart/Flutter
The contract Dart binds against. Rules:

1. **Opaque handles** (`VqrSender`, `VqrReceiver`, `VqrCapture`), freed with the
   matching `*_free` / `*_close`.
2. **Returned buffers are `malloc`'d in Rust and freed with `vqr_free`** — never
   with the host language's allocator.
3. **Nothing panics across the boundary.** Every entry point is `catch_unwind`ed; a
   panic becomes `NULL`/`-1` plus a message from `vqr_last_error()`.
4. **Handles are single-threaded.** In Dart, keep a handle on the isolate that made
   it.
5. **Errors are thread-local.**

The header at `core/vqrlib-ffi/include/vqrlib.h` is authoritative.

### `core/vqrlib-jni` — JNI for Java/Android
Same core, JNI-shaped. Takes primitives and `byte[]` only — no field lookup into
Java objects — so the Java side can be refactored freely. Rust errors become
`org.vqrlib.VqrException`.

### `dart/vqrlib` — the Dart package
`ffigen`-generated low-level bindings plus a hand-written high-level API:
`VqrSender`, `VqrReceiver`, `VqrCapture`, `EncodeConfig`, and a cancellable
`receiveFrom()` stream for Flutter. Handles native library resolution per platform
and guarantees every Rust buffer is freed.

### `java/vqrlib-java` — the Java binding
Idiomatic Java 21, `AutoCloseable`, with a `NativeLoader` that reports every path
it tried when loading fails.

---

## The platform split that matters

**Desktop** gets capture in Rust. The app opens a `FrameSource`, polls it, and
pushes grayscale frames into the receiver. One process, one language.

**Android** cannot use the Rust capture layer. The split is:

```
Android camera (Kotlin CameraX / Flutter camera plugin)
      │  YUV_420_888 → Y plane → grayscale bytes
      ▼
vqr_receiver_push_gray(handle, w, h, bytes)     ← crosses into Rust here
      ▼
  reassembly
```

This is not a compromise — the Y plane of a YUV camera frame *is* grayscale, so
the Rust side gets exactly what it wants and the platform owns the hard part
(permission, lifecycle, camera HAL).

The one place this bites is **`rowStride`**: the Y plane's row stride is usually
larger than the image width, so you must copy row-by-row. A bulk buffer copy
silently shears every row and nothing ever decodes.

---

## Why two bindings instead of one

The C ABI and JNI are the same core wearing different hats. Keeping them as separate
crates means:

- Dart never pays for JNI, and Java never pays for a C ABI it will not use.
- Each boundary can fail in its own idiomatic way (`vqr_last_error()` vs a thrown
  `VqrException`).
- An Android app can use JNI directly, a Flutter app can use FFI, and both can
  coexist against the same `vqrlib-core`.

---

## Data flow, one round trip

```
send("hello", cfg)
  → Sender::new
      → [deflate]                    (Fast + compressed)
      → RaptorQ encode               → wire frames
      → qrcode encode each           → module matrices
  → render_rgba(i) per frame         → UI displays in a loop at cfg.fps

                          ~~~~ camera / screen / clipboard / file ~~~~

  → grayscale frame
  → Receiver::push_gray
      → rqrr finds the QR grid
      → decode to bytes
      → parse "blockCode/chunkLen/total|"
      → RaptorQ decoder.add
      → PushOutcome::Complete
  → take_data() → "hello"
```

---

## Where to start reading

| If you want to… | Read |
|---|---|
| Understand the wire format and tuning | [`docs/PROTOCOL.md`](PROTOCOL.md) |
| Use it from Dart/Flutter | `dart/vqrlib/README.md` and `doc/API.md` |
| Use it from Java | `java/README.md` |
| Build the native libraries | [`docs/BUILDING.md`](BUILDING.md) |
| Hack on the Rust | `core/vqrlib-core/src/lib.rs` |
