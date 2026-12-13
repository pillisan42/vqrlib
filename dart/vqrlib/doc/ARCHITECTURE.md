# Architecture

How a blob of bytes gets from one device to another by flashing QR codes at it.

---

## 1. The big picture

```
        SENDING DEVICE                                                     RECEIVING DEVICE

 +---------------------+                                          +---------------------------+
 |  your app (Dart /   |                                          |   your app (Flutter /     |
 |  Kotlin / CLI)      |                                          |   Dart CLI / test)        |
 |  payload: bytes     |                                          |   wants: the bytes back   |
 +---------+---------+                                          +-------------+-------------+
           |                                                                  ^
           | EncodeConfig                                                     | payload / progress
           v                                                                  |
 +---------------------+                                          +-----------+------------+
 |   vqrlib-core       |                                          |  vqrlib Dart bindings  |
 |   (Rust)            |                                          |  VqrSender VqrReceiver |
 |  - chunking         |                                          |  VqrCapture receiveFrom|
 |  - fountain encode  |                                          |  EncodeConfig, errors  |
 |  - QR matrices      |                                          |  memory-safe wrappers  |
 |  - GIF/PNG render   |                                          +-----------+------------+
 +---------+---------+                                                      ^
           |                                                                | C ABI calls
           v                                                                v
 +---------------------+                                          +---------------------------+
 |   txqr (Rust crate) |                                          |      vqrlib-ffi           |
 |  fountain codes +   |                                          |  @no_mangle extern "C"    |
 |  QR codec + image   |                                          |  opaque handles, malloc   |
 +---------+---------+                                          |  buffers, panic guards      |
           |                                                    +-------------+---------------+
           | wire frames: "blockCode/chunkLen/total|payload"                  |
           v                                                                  |
 +---------------------+                                                      |
 |  animated QR frames |                                                      |
 |  GIF / PNG / RGBA   |                                                      |
 |  displayed at N fps |                                                      |
 +---------+---------+                                                      |
           |                                                                |
           |   👁  camera / screen grab / clipboard / GIF file                |
           v                                                                |
 +---------------------+                                                    |
 |  vqrlib-capture     | ----------------------------------------------->---+
 |  webcam | screen    |        grayscale frames (w, h, bytes)
 |  clipboard | file   |
 +---------------------+
```

Everything to the left of the arrow is "make pictures"; everything to the right
is "turn pictures back into bytes". The two halves never talk directly — the
animated QR display *is* the channel.

---

## 2. Layers and where each one lives

| layer | location | responsibility |
|---|---|---|
| **`vqrlib-core`** (Rust) | `core/vqrlib-core/` | `Sender` / `Receiver`, `EncodeConfig`, chunking, fountain coding, QR matrices, PNG/GIF rendering, error type |
| **`txqr`** (third-party Rust crate) | crates.io | the actual fountain-code implementations (RaptorQ + Go-txqr-compatible), the QR codec, image I/O |
| **`vqrlib-capture`** (Rust) | `core/vqrlib-capture/` (a.k.a. `vqrlib-capture/` at the repo root) | webcam / screen / clipboard / file frame sources → grayscale frames |
| **`vqrlib-ffi`** (Rust cdylib) | `core/vqrlib-ffi/` | the C ABI: `vqrlib.h` + `lib.rs`. Opaque handles, `malloc`'d return buffers, `catch_unwind` panic guards, thread-local errors |
| **Dart bindings** (this package) | `dart/vqrlib/` | ffigen-generated raw bindings + safe high-level API (`VqrSender`, `VqrReceiver`, `VqrCapture`, `receiveFrom`), library resolution, memory ownership |
| **Flutter apps** | `apps/` (owned by other agents) | UI: display the animated QR, open a capture, show progress |
| **Java / Android bindings** | `java/`, `android/` (owned by other agents) | the same C ABI consumed via JNI |

The **C header** `core/vqrlib-ffi/include/vqrlib.h` is the single source of
truth. Dart, Java and any other language bind against exactly it.

---

## 3. Send path: bytes → animated QR

```
payload bytes
   │
   ├─ (optional) deflate compression                 EncodeConfig.compressed
   │
   ├─ split into k source blocks of `chunk_len`      EncodeConfig.chunkLen (default 100)
   │
   ├─ fountain encode                                EncodeConfig.scheme
   │     fast   → RaptorQ (RFC 6330): source + repair symbols
   │     compat → txqr/Go: sequential blocks, no repair symbols
   │
   ├─ each symbol becomes a wire frame:
   │       "blockCode/chunkLen/total|payload"
   │
   ├─ QR-encode each wire frame                      EncodeConfig.ecLevel (L/M/Q/H)
   │
   └─ render: PNG / RGBA / grayscale / animated GIF  EncodeConfig.scale, quietZone, fps
```

`VqrSender` does **all** of this up-front, in the constructor. Displaying frame
*i* is then a cheap lookup, which matters when you are driving a 12 fps
animation from a UI thread.

---

## 4. Receive path: pictures → bytes

```
capture frame (gray / rgba / png / wire bytes)
   │
   ├─ QR scan ────────────── no QR?  → PushResult.skipped   (missed_frames++)
   │
   ├─ parse "blockCode/chunkLen/total|payload"
   │        not a vqrlib frame → PushResult.skipped          (foreign_frames++)
   │        wrong scheme       → VqrException (CRC / integrity error)
   │
   ├─ feed the fountain decoder
   │      duplicate symbol   → ignored
   │      out-of-order       → fine
   │      enough symbols?    → PushResult.complete
   │
   └─ VqrReceiver.takeData() → Uint8List payload
```

Push as often as you can catch a frame. The receiver is a stateful accumulator:
`pushGray` on every camera frame, at whatever rate the camera delivers, is the
intended usage.

---

## 5. The two schemes

| | `Scheme.fast` (default) | `Scheme.compat` |
|---|---|---|
| fountain code | **RaptorQ** (RFC 6330) | `github.com/divan/txqr` (Go) compatible |
| repair symbols | yes — controlled by `redundancy` | no (sequential blocks only) |
| loss tolerance | high: any *k* distinct symbols reconstruct, plus code-level erasure protection | low: you must catch essentially every frame |
| throughput | better for large payloads | slightly smaller frames |
| interop | vqrlib only | interoperates with Go txqr senders/receivers |
| use when | default choice, especially over a lossy camera link | you must talk to an existing txqr ecosystem |

A `fast` receiver cannot decode `compat` frames and vice-versa — the wire
frames carry a scheme marker and a CRC, so a mismatch fails loudly
(`VqrException`, "integrity check failed") rather than corrupting data.

---

## 6. Why frame order does not matter

Fountain codes are **rateless and unordered**: the encoder emits symbols, each
self-describing (`blockCode` identifies which linear combination of source
blocks it carries). The decoder solves the system of equations as symbols
arrive. Consequences:

* Frames can be displayed in any order, repeated, or skipped.
* The receiver can join a transfer **mid-loop** — it does not need to see the
  first frame.
* The sender just loops the animation until it is done.
* Duplicates cost nothing (the decoder deduplicates by block code).

`compat` mode relaxes this: it mimics the Go implementation, where frames are
sequential, so dropping a frame means a hole you cannot fill. Use `fast` unless
interop forces your hand.

---

## 7. What `redundancy` buys you

`redundancy` = extra repair symbols per source symbol (fast scheme only).

| value | effect |
|---|---|
| `0.0` | no repair symbols: you must catch every single source frame |
| `0.5` (default) | ~50 % more frames than the minimum: tolerates ~33 % frame loss |
| `1.0` | double the frames: tolerates ~50 % frame loss |
| `2.0`–`3.0` | for very bad links (cheap camera, motion, glare, low refresh rate) |

Trade-off: more frames = a longer loop = more time on screen. Because the code
is rateless, extra frames never hurt correctness — only duration. Practical
guidance:

* Screen-to-screen, good camera: default `0.5` at 12–15 fps is plenty.
* Handheld phone of a monitor, glare, refresh mismatch: `1.0`–`2.0`.
* Terrible link: raise `ecLevel` to `Q`/`H` **and** `redundancy` to `2.0`+.

Two independent error-correction layers are at work: the QR EC level fixes
corrupted *modules* inside one frame; the fountain redundancy fixes *missing*
frames entirely.

---

## 8. Frame timing

`fps` only affects the display loop (`loopDuration = frameCount / fps`). The
receiver is timing-agnostic: it ingests whatever it is given. The sender should
loop the animation continuously — completion is detected on the receiving side,
so the sender typically loops until the user says stop or an out-of-band ack
arrives.

---

## 9. Capture sources

`vqrlib-capture` normalises four very different inputs into one thing: an
8-bit grayscale frame.

| kind | source | notes |
|---|---|---|
| `webcam` | DirectShow / V4L2 / AVFoundation | `arg` = device index; enumerate with `VqrCapture.listCameras()` |
| `screen` | desktop grab | `arg` = monitor index; screen-to-screen is the fastest, cleanest path |
| `clipboard` | system clipboard | an image pasted from anywhere becomes a frame stream |
| `file` | GIF / still / directory of images | used for tests, offline transfers, and the example CLI |

Capture is a **cargo feature** (`capture`, on by default). Android builds turn it
off: there the camera must be driven by Kotlin (`CameraX`) or Flutter
(`camera` plugin), and those frames are pushed in with
`VqrReceiver.pushGray`. The Dart side detects this via
`VqrLib.captureCompiledIn`.

---

## 10. Where the boundaries are

```
 Dart heap  │  everything a Dart API returns is a copy: Uint8List, String, GrayFrame
 ──────────┼────────────────────────────────────────────────────────────────────
 C ABI      │  opaque handles, malloc'd buffers, int32 codes, thread-local errors
 ──────────┼────────────────────────────────────────────────────────────────────
 Rust       │  owns all state; never panics across the boundary (catch_unwind)
```

The Dart layer exists so that no Dart or Flutter code ever touches a `Pointer`
that it must release. See `doc/BINDING.md` for the exact rules.
