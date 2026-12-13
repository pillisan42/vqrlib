# vqrlib — Java / JavaFX integration guide

Step-by-step: add vqrlib to a Java application (desktop JavaFX, Swing, or plain JVM) and transfer data over animated QR codes.

---

## 0. What you are wiring together

```
your Java code
   └─ org.vqrlib.*           plain Java binding (no deps)
        └─ JNI
             └─ vqrlib_jni   native lib (Rust)
                  └─ txqr     fountain codes + qrcode/rqrr/gif
```

The binding is plain Java — no Maven, no Gradle required. It is a jar plus a native DLL/SO.

---

## 1. Get the library

```powershell
cd vqrlib
./core/../scripts/build-rust.ps1        # builds the Rust natives
cd java
./build.ps1                            # compiles binding + test + JavaFX demo
```

Outputs:

| Artifact | Path |
|---|---|
| Java binding jar | `java/out/vqrlib-java.jar` |
| Windows JNI lib | `core/target/release/vqrlib_jni.dll` |
| Android arm64 | `core/target/aarch64-linux-android/release/libvqrlib_jni.so` |
| Android armv7 | `core/target/armv7-linux-androideabi/release/libvqrlib_jni.so` |

Add `vqrlib-java.jar` to your classpath. That is the only Java dependency.

---

## 2. Load the native library

`NativeLoader.load()` finds `vqrlib_jni` via, in order:

1. `-Dvqrlib.library=C:\abs\path\to\vqrlib_jni.dll` — explicit file
2. `-Dvqrlib.library.path=C:\dir` — library name inside a directory
3. `System.loadLibrary("vqrlib_jni")` via `java.library.path`
4. relative to CWD / the jar: `vqrlib_jni.dll`, `core/target/release/vqrlib_jni.dll`, `lib/`, `out/`

```java
// Explicit — most reliable during development:
System.setProperty("vqrlib.library",
    "C:/P/200.DEV/vqrlib/core/target/release/vqrlib_jni.dll");

// Or just put the DLL next to your jar / in CWD and:
NativeLoader.load();
```

> **Note the property names.** It is `vqrlib.library` (a file) and
> `vqrlib.library.path` (a directory). If loading fails, the thrown
> `VqrException` lists every path it tried — read that list rather than guessing.

`load()` is idempotent — call it as often as you like. Every `VqrSender` / `VqrReceiver` constructor calls it for you, so in practice you can ignore it unless discovery fails.

---

## 3. Send

```java
import org.vqrlib.*;

byte[] payload = "air-gapped secret".getBytes(StandardCharsets.UTF_8);

EncodeConfig cfg = new EncodeConfig()
        .scheme(Scheme.FAST)
        .chunkLen(80)
        .redundancy(1.0f)
        .ecLevel(EcLevel.Q)
        .fps(12)
        .scale(8)
        .quietZone(4);

try (VqrSender sender = new VqrSender(payload, cfg)) {
    int n = sender.frameCount();
    System.out.println(sender.loopDurationSecs() + "s per loop");

    for (int i = 0; i < n; i++) {
        display(sender.renderPng(i));     // BufferedImage-friendly PNG bytes
    }
}
```

### Ready-made configs

| Factory | Meaning |
|---|---|
| `EncodeConfig.defaults()` | everything unspecified — library defaults |
| `EncodeConfig.goCompatible(chunkLen)` | `COMPAT` scheme, no compression — readable by unmodified Go `divan/txqr` |
| `EncodeConfig.robust()` | redundancy 2.0, EC level H — harsh conditions |

Any field left at `UNSPECIFIED` (`-1`) falls through to the library default.

### Render formats

| Method | Returns |
|---|---|
| `renderPng(i)` | PNG bytes |
| `renderRgba(i)` | `RgbaImage` (width, height, pixels) |
| `wireFrame(i)` | raw protocol bytes — skip QR entirely |
| `gifBytes()` | whole animated GIF, one shot |

---

## 4. Receive

### 4a. From a capture source (desktop)

```java
try (VqrReceiver rx = new VqrReceiver(Scheme.FAST);
     VqrCapture cap = VqrCapture.open(CaptureKind.SCREEN, "0", 0, 0)) {

    while (!rx.isComplete()) {
        GrayFrame f = cap.nextGray();       // null = nothing new, NOT an error
        if (f == null) continue;

        PushResult r = rx.pushGray(f.width(), f.height(), f.pixels());
        System.out.printf("%.1f%%  %d/%d  missed=%d foreign=%d%n",
                rx.progress() * 100, rx.receivedChunks(), rx.totalChunks(),
                rx.missedFrames(), rx.foreignFrames());
    }
    byte[] payload = rx.takeData();
}
```

Capture kinds: `WEBCAM`, `SCREEN`, `CLIPBOARD`, `FILE`.
Enumerate cameras with `VqrCapture.listCameras()`.

`nextGray()` returning `null` means **"nothing new"** — never treat it as an error.

### 4b. Pushing frames yourself (Android / custom capture)

```java
rx.pushGray(width, height, yBytes);   // grayscale frame
rx.pushRgba(width, height, rgba);
rx.pushWire(protocolBytes);
rx.pushPng(pngBytes);
```

---

## 5. Threading — the rules that matter

This is where Java integrations break. **JNI handles are single-threaded.**

### Rule 1 — never free a handle on a different thread than used it

**Wrong** (this was a real use-after-free in the demo):

```java
running.set(false);
worker.shutdownNow();      // only INTERRUPTS
worker = null;
receiver.close();          // frees on the UI thread while the worker is
                         // still inside nativePushGray  ->  heap corruption
```

`shutdownNow()` interrupts, but a native screen grab or decode **is not interruptible**. The worker can be mid-dereference when the UI thread frees the same `Box`.

**Right** — free on the owning thread via the same single-thread executor:

```java
final VqrCapture cap = capture;  capture = null;
final VqrReceiver rx = receiver; receiver = null;
final ExecutorService w = worker; worker = null;

if (w == null) {
    closeNative(cap, rx);            // UI thread owns them, safe
    return;
}
w.submit(() -> closeNative(cap, rx));  // freed on the WORKER thread
w.shutdown();                        // FIFO: close runs after the in-flight task
if (!w.awaitTermination(3, TimeUnit.SECONDS)) {
    // Deliberately do NOT free from the UI thread. Leak until the stuck
    // native call returns and the queued close runs.
    System.err.println("worker stuck; not freeing (would be use-after-free)");
}
```

FIFO ordering on a single-thread executor guarantees the close runs **after** the in-flight capture returns — so the freeing thread is the using thread, with no dependency on the timeout. And leaking beats corrupting.

### Rule 2 — same rule for `reset()`

`receiver.reset()` from the UI thread while a worker is inside `pushGray` is the same bug class. Stop and join the worker first.

### Rule 3 — never encode on the UI thread

`new VqrSender(...)` plus a loop of `renderPng(i)` is hundreds of native encodes. On JavaFX that is a **500 ms hard freeze** for a 20 KB payload. Use a `Task`:

```java
Task<VqrSender> task = new Task<>() {
    @Override protected VqrSender call() {
        VqrSender s = new VqrSender(payload, cfg);
        frames.clear();
        for (int i = 0; i < s.frameCount(); i++) {
            frames.add(new Image(new ByteArrayInputStream(s.renderPng(i))));
        }
        return s;
    }
};
task.setOnSucceeded(e -> startTimeline(task.getValue()));
new Thread(task).start();
```

Measured on the demo: **504 ms blocked → 8–11 ms** to return, max UI gap 16–20 ms.

### Rule 4 — all UI mutation on the UI thread

JavaFX: `Platform.runLater(...)`. Swing: `SwingUtilities.invokeLater(...)`. Setting a label from a worker thread throws `IllegalStateException` on JavaFX.

---

## 6. JavaFX specifics

### Displaying frames

```java
Image img = new Image(new ByteArrayInputStream(sender.renderPng(i)));
imageView.setImage(img);
```

Pre-decode **all** frames off the FX thread (see Rule 3), then drive playback with a `javafx.animation.Timeline` at your configured FPS. Do not call native code from the `Timeline` handler.

### GIF save

```java
Task<Void> save = new Task<>() {
    @Override protected Void call() throws Exception {
        byte[] gif = VqrLib.encodeGif(payload, cfg);   // ~1.4 MB, slow
        Files.write(target, gif);
        return null;
    }
};
new Thread(save).start();
```

Never call `VqrLib.encodeGif` on the FX thread — it froze the demo for 409–450 ms.

---

## 7. Android (Java, no Kotlin)

The `capture` feature is **compiled out** of Android builds. `VqrCapture` does not work there. The app owns the camera and pushes frames in.

```java
// CameraX ImageAnalysis callback, on a background executor:
ImageProxy.ImagePlane y = image.getPlanes()[0];
ByteBuffer buf = y.getBuffer();
int rowStride = y.getRowStride();
int pixelStride = y.getPixelStride();
int w = image.getWidth(), h = image.getHeight();

byte[] out = new byte[w * h];
for (int row = 0; row < h; row++) {
    for (int col = 0; col < w; col++) {
        out[row * w + col] = buf.get(row * rowStride + col * pixelStride);
    }
}
receiver.pushGray(w, h, out);
```

**You must copy row-by-row.** The Y plane's `rowStride` is usually larger than the width; a bulk copy shears every row and nothing ever decodes. Also handle the case where the buffer is already packed (`length == w*h`) but `rowStride` is over-reported — fall back to a packed stride.

**16 KB page size.** Android 15+ requires every `LOAD` segment aligned to 16384. NDK r27 defaults to 4 KB, so `core/.cargo/config.toml` forces it. Verify:

```powershell
& "$env:LOCALAPPDATA/Android/Sdk/build-tools/37.0.0/zipalign.exe" -c -P 16 4 app-debug.apk
echo $LASTEXITCODE      # 0 = good
```

Use `useLegacyPackaging = false`.

---

## 8. Result codes

`PushResult` from every `push*`:

| Code | Meaning |
|---|---|
| `SKIPPED` (0) | nothing usable in this frame — no QR, foreign QR, or a contained decoder panic. **Keep going.** |
| `ACCEPTED` (1) | vqrlib frame ingested, transfer incomplete |
| `COMPLETE` (2) | transfer finished — call `takeData()` |
| `ERROR` (-1) | the native call itself failed; see `VqrException` |

Counters:

```java
rx.progress();         // 0.0 .. 1.0, based on recovered blocks
rx.receivedChunks();
rx.totalChunks();
rx.missedFrames();     // frames with no QR in them
rx.foreignFrames();    // QR found but not a vqrlib frame
rx.isComplete();
```

---

## 9. Schemes — both ends must agree

| | `Scheme.FAST` (default) | `Scheme.COMPAT` |
|---|---|---|
| Code | RaptorQ (RFC 6330) | Luby Transform |
| Interop | vqrlib only | **unmodified Go `divan/txqr` readers** |
| Speed | fast decode | slower decode |

**A mismatch does not work.** It used to panic (`range end index 40 out of range for slice of length 28`); now it is contained and reported as `SKIPPED` — but a COMPAT QR still cannot be decoded by a FAST receiver. If nothing decodes, check the scheme on **both** ends first.

---

## 10. Tuning

| Knob | Effect |
|---|---|
| `chunkLen` | bytes per QR. Bigger = fewer frames but harder to scan. 60–120 good |
| `redundancy` | extra frames. 0.5 = fast/clean, 2.0+ = harsh |
| `ecLevel` | QR error correction; `H` survives most damage, shrinks payload most |
| `fps` | match the display; 10–15 usually plenty |
| `scale` / `quietZone` | module size / border — raise if scanning is marginal |

Lighting and viewing angle dominate decode rate long before any of these.

---

## 11. Troubleshooting

| Symptom | Cause |
|---|---|
| `UnsatisfiedLinkError` / `Could not load native vqrlib library` | DLL/SO not found — set `-Dvqrlib.library=<abs path>` (the exception lists every path it tried) |
| JVM crash / SIGSEGV on Stop | use-after-free — see §5 Rule 1 |
| `IllegalStateException: Not on FX application thread` | UI mutation from a worker — use `Platform.runLater` |
| UI freezes on Send / Save GIF | native encode on the UI thread — use `Task` |
| Nothing decodes, `missedFrames` rising | no QR in frame: too small, blurry, out of frame |
| Nothing decodes, `foreignFrames` rising | scheme mismatch, or someone else's QR |
| Sheared image | row stride ignored — §7 |
| Android won't start (page size) | 16 KB alignment — §7 |

---

## 12. Know the limits

- **Bandwidth is low.** Kilobytes per minute — keys, tokens, small documents across an air gap.
- **No acknowledgement channel.** The sender loops forever and cannot know the receiver finished.
- **QR is plaintext and photographable.** Integrity only — **not confidentiality, not authentication**. Encrypt sensitive payloads yourself.
