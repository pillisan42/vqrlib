# The vqrlib wire protocol

vqrlib moves bytes between two devices using nothing but **animated QR codes** and a
camera, screen grab, clipboard, or file. There is no network, no pairing, no
handshake. One screen flashes QR codes; the other watches.

This is the protocol of [`divan/txqr`](https://github.com/divan/txqr), implemented
in Rust by [`txqr-rs`](https://github.com/fantasyzhjk/txqr-rs), which vqrlib wraps.

---

## Why this works at all

A naive "split the file into QR codes 1..N and scan them in order" scheme is
fragile: miss frame 7 and the whole transfer is broken, and a camera that samples at
an unlucky rate drops frames constantly.

The fix is a **fountain code**. Instead of sending the N chunks once, the sender
produces a stream of *symbols* such that **any sufficiently large subset of them
reconstructs the whole payload**. Frame order is irrelevant. Frame loss is tolerated
transparently. The receiver can start watching halfway through, look away, come
back, and still finish.

That property is what makes a camera — a lossy, unordered, low-bandwidth channel —
practical for file transfer.

---

## Frame format

Every QR code carries one frame. A frame is a short ASCII header, a `|` delimiter,
then raw binary payload:

```
blockCode / chunkLen / total | payload
   0      /   100   /  4096  | <binary>
```

| Field | Meaning |
|---|---|
| `blockCode` | Which symbol this is. `0 .. k-1` are source symbols; `k..` are repair symbols. |
| `chunkLen` | Symbol size in bytes — fixed for the whole transfer. |
| `total` | Total transfer size. `CRC32(data) + data` bytes in `Fast`; base64 text length in `Compat`. |
| `payload` | This frame's bytes. Arbitrary binary, not text. |

The header is plain ASCII so it survives even a lossy text-mode QR read, while the
payload stays raw bytes.

> **Encoding subtlety that matters:** the frame is written as a **single byte-mode
> QR segment**. A naive encoder splits it, because the header is alphanumeric while
> the payload is arbitrary binary — and then some decoders return only the byte
> segments and silently lose the header. One segment costs a few bits and is read
> correctly by every conforming decoder.

---

## The two schemes

### `Fast` (default) — RaptorQ, RFC 6330

RaptorQ is a rateless erasure code: from `k` source symbols it can generate as many
repair symbols as you like, and **any `k` distinct symbols** (source or repair)
reconstruct the payload.

- Decode is fast and near-optimal.
- `redundancy` controls how many extra repair frames you emit. `0.5` means 50% more
  frames than the theoretical minimum.
- Supports optional deflate compression of the payload before framing.

Use this unless you specifically need Go interop.

### `Compat` — byte-for-byte `divan/txqr`

A Luby Transform code that replicates the original Go implementation exactly: the
same LT degree distribution, the same base64 framing, and the same `math/rand` PRNG
sequence.

- **Interops with unmodified Go txqr readers.**
- Never compressed (that would break byte-for-byte compatibility).
- Slower to decode and slightly less efficient than RaptorQ.

Pick `Compat` when the receiving end is an existing Go txqr app you cannot change.

The two schemes are **not interchangeable** — a `Fast` receiver will not decode a
`Compat` stream and vice versa. Both ends must agree.

---

## Compression

With the `compress` feature and `compressed: true`, the whole payload is
deflate-compressed *before* chunking, prefixed with `TQf1` + the original length as
4 little-endian bytes. The marker travels inside the payload, so **the receiver
needs no matching setting** — it detects and unpacks automatically.

Compression is skipped when the data cannot shrink (JPEG, ZIP, already-compressed
files). It is never applied to `Compat`.

A compressed stream is unreadable by a receiver built without the `compress`
feature.

---

## Choosing parameters

These are the knobs that actually matter in practice.

### `chunk_len` — payload bytes per frame

The QR capacity budget per frame.

| Value | Effect |
|---|---|
| Small (40–60) | Fewer data bytes per QR, so a denser-but-smaller QR version. Easier to scan at a distance or on a small screen. More frames, longer transfer. |
| Medium (100) | The txqr CLI default. Good all-rounder. |
| Large (200+) | Faster transfers, but a much denser QR that fails on a poor camera or a small display. |

**Rule of thumb:** start at 100. If the camera struggles, drop to 60 before you
touch anything else.

### `redundancy` — repair frames per source frame (`Fast` only)

How much loss you can absorb.

| Value | Meaning |
|---|---|
| `0.0` | Minimum frames. Any missed frame may stall you until the loop repeats. |
| `0.5` | 50% extra. The default; fine for a steady camera at good lighting. |
| `1.0` | Double the frames. Good for handheld, shaky, or distant capture. |
| `1.5`+ | Aggressive. Use when the channel is genuinely bad. |

Redundancy trades transfer time for robustness. Because the loop repeats anyway,
high redundancy mostly costs you *first-pass* time, not total time.

### `error_correction` — QR EC level

QR's own Reed–Solomon layer, independent of the fountain code:

| Level | Recovery | Note |
|---|---|---|
| `L` | ~7% | Most payload bytes per frame |
| `M` | ~15% | Default |
| `Q` | ~25% | Good for printed codes |
| `H` | ~30% | Most robust, least payload |

You have two independent error-correction layers stacked: QR's EC handles damage to
*an individual code*; the fountain code handles *missing codes*. Don't over-invest
in both — if the camera drops whole frames, raise `redundancy`, not the EC level.

### `fps` — animation speed

Bound by the *display*, not the protocol:

- LCD screens refresh 60–144 Hz, but a QR needs to be stable long enough to be
  captured. **8–15 fps** is the practical window.
- Too fast and a rolling-shutter camera smears frames together.
- Too slow and the transfer drags.

### `scale` / `quiet_zone` — rendering

`scale` is pixels per QR module; `quiet_zone` is the white border in modules.
The quiet zone is **not decorative** — scanners need it to find the code. Keep it
at 4 or more. Render as large as the display allows; bigger modules scan better.

---

## The transfer lifecycle

```
SENDER                                   RECEIVER
-------                                  -------
payload
  -> [compress]
  -> fountain encode  --------> frames[]
  -> QR encode each frame
  -> render frame i
  -> display  }  loop i = 0..N-1
     repeat   }       until done
                       . . . . . . . . >  capture frame
                                        -> find QR grid
                                        -> decode to bytes
                                        -> parse header
                                        -> feed fountain decoder
                                        -> progress = receivedChunks / totalChunks
                                        -> COMPLETE when decoder satisfied
                                        -> [decompress]
                                        -> payload
```

There is **no acknowledgement channel**. The sender cannot know when the receiver
finished — it just loops. In a real product you would add a return channel (a
confirmation QR on the receiver, a beep, a button) so the sender can stop.

---

## Practical limits

- **Bandwidth is genuinely low.** A QR code holds a few hundred bytes and you can
  show maybe 10 per second. Think **kilobytes per minute**, not megabytes. vqrlib
  is for keys, tokens, small documents, credentials across an air gap — not for
  moving a video.
- **Compression helps a lot** on text and JSON. Compress before you send.
- **Lighting and angle dominate.** Glare, moiré from filming a screen, and steep
  angles kill decode rates long before any protocol parameter matters.
- **Screen-to-screen beats screen-to-print** for density, but introduces moiré. If
  you get intermittent reads, increase module size (`scale`) rather than anything else.

---

## Security note

QR codes are plaintext and trivially photographable. This protocol provides
**integrity** (CRC32 in `Fast`) but **no confidentiality and no authentication**.
If the payload is sensitive, encrypt it before handing it to vqrlib, and treat the
QR display as public.
