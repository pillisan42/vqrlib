# vqrlib — pure-Java Android demo

A native **Java** Android application that drives
[`vqrlib`](https://github.com/…) over JNI: it **sends** data as a loop of
animated QR codes and **receives** data from the camera, frame by frame.

**Pure Java. No Kotlin. No Jetpack Compose.**

* Java 17 sources only — **0 `.kt` files** in the project
* **Groovy** Gradle DSL (`build.gradle`), not Kotlin DSL (`.gradle.kts`)
* No `org.jetbrains.kotlin.android` / `kotlin-android` plugin anywhere
* XML layouts + `com.google.android.material` (a Java library)
* A Gradle task (`assertNoKotlin`) **fails the build** if Kotlin ever appears

This project is independent of `../android` (the Kotlin demo) and does not
modify it. It was written against the same JNI API surface but built from
scratch.

---

## Requirements

| | |
|---|---|
| JDK | 17 (auto-detected: `C:/Program Files/Android/Android Studio/jbr`, set in `gradle.properties`) |
| Gradle | 8.9 (wrapper) |
| AGP | 8.5.2 |
| compileSdk / targetSdk | 35 |
| minSdk | 26 |
| ABIs | `arm64-v8a`, `armeabi-v7a` |
| Native lib | `../core/target/{aarch64-linux-android,armv7-linux-androideabi}/release/libvqrlib_jni.so` |

## Build

`local.properties` must point at your Android SDK:

```
sdk.dir=C\:/Users/<you>/AppData/Local/Android/Sdk
```

(and `org.gradle.java.home` in `gradle.properties` must point at a JDK 17 —
the Android Studio JBR is preconfigured.)

```bat
cd C:\P\200.DEV\vqrlib\android-java
gradlew.bat assembleDebug
```

Output: `app/build/outputs/apk/debug/app-debug.apk`

Unit tests (host JVM, no device needed):

```bat
gradlew.bat testDebugUnitTest
```

`copyNativeLibs` runs before every build and copies the two `.so` files from
the Rust workspace into `app/src/main/jniLibs/<abi>/` **byte for byte**
(they are already 16 KB-page-aligned and must not be re-aligned). A missing
artifact is a warning, not an error — the APK then simply lacks that ABI.

## Install / run

```bat
adb install -r -g app\build\outputs\apk\debug\app-debug.apk
adb shell am start -n org.vqrlib.androidjavademo/.MainActivity
```

`-g` grants the camera permission; otherwise the app asks for it at runtime
(`ActivityCompat.requestPermissions`).

---

## What the app does

### Send mode

| Control | Maps to |
|---|---|
| Payload text field | `byte[] payload` (UTF-8) |
| **Load file…** | `ACTION_OPEN_DOCUMENT` → raw bytes (≤ 16 MiB) |
| **FAST / COMPAT** | `Scheme.FAST` (RaptorQ) / `Scheme.COMPAT` (Go-compatible) |
| Chunk len | `EncodeConfig.chunkLen` (`-1` = library default) |
| Redundancy | `EncodeConfig.redundancy` (`-1` = default) |
| EC level | `EncodeConfig.ecLevel` (`default` → `null`) |
| FPS | `EncodeConfig.fps` + the render pacing |
| Scale | `EncodeConfig.scale` |
| Compressed | `EncodeConfig.compressed` (auto-disabled for COMPAT) |

**Start** renders the frame loop into the `ImageView` at the chosen fps with a
frame counter and progress bar. **Save GIF** calls `VqrLib.encodeGif(...)` and
writes the result to `Download/vqrlib/`.

### Receive mode

CameraX `ImageAnalysis` (`YUV_420_888`, `STRATEGY_KEEP_ONLY_LATEST`,
640×480 target) → Y plane → `VqrReceiver.pushGray(w, h, yBytes)`.

Live readout: frames scanned, analysis fps, frame size, `rowStride` /
`pixelStride` (and whether de-interleaving was needed), accepted frames,
skipped frames, errors, received/total chunks, and percent progress. On
completion: text preview (or hex dump for binary), byte count, and **Save
payload** (`.txt` if valid UTF-8, `.bin` otherwise).

* **Reset** — `VqrReceiver.reset()`, start a new transfer.
* **Import GIF** — `VqrLib.decodeGifFile(path, scheme)`, a no-camera path
  (the `capture` feature is compiled out on Android, but `decodeGifFile`
  lives in core and works fine).
* **Self-test** — see below.

---

## The correctness details that matter

### 1. Y-plane `rowStride`

The Y plane of a camera frame is grayscale — exactly what `pushGray` wants —
but it is almost never tightly packed: `rowStride` is usually **larger** than
the image width (alignment padding). A bulk copy shears every row and nothing
ever decodes. `YuvYPlane.extract()` copies **row by row**:

```java
for (int row = 0; row < height; row++) {
    int base = row * effRowStride;
    int dstBase = row * width;
    for (int col = 0; col < width; col++) {
        dst[dstBase + col] = src[base + col * effPixelStride];
    }
}
```

It also handles the **over-reported stride** case: when the buffer length is
already `width * height` but the plane claims a bigger `rowStride`, it falls
back to a packed stride instead of reading past the end. If the buffer is
genuinely too small it throws with a precise message rather than decoding
garbage. Covered by 9 host-side unit tests, including a realistic
640×480 / 1088-byte-stride fixture and a test that *proves* the naive bulk
copy would have been wrong.

### 2. Threading

* **Send** — one dedicated `vqr-send-loop` thread. `VqrSender` is created,
  used for every frame, and closed **on that thread**. PNG encode *and*
  `BitmapFactory.decode` happen there; only the finished `Bitmap` is posted
  to the UI. Pacing is wall-clock based (`nextTick += interval`) so a slow
  frame does not accumulate drift, and falling behind resyncs instead of
  burst-firing.
* **Receive** — one single-thread `vqr-frames` executor. The `VqrReceiver`
  handle is **confined** to it: created there, pushed into there (the
  `ImageAnalysis` analyzer is bound to that same executor), reset there, and
  closed there.
* **UI** — every callback is marshalled with `Handler.post` /
  `runOnUiThread`. The main thread never encodes, never decodes a frame, and
  never touches a JNI handle.

### 3. Handle lifecycle

`ReceiveController.stop()` unbinds the camera **first** (main thread, the
CameraX requirement), *then* queues the `receiver.close()` on the frame
executor, then `shutdown()`s it and waits up to 3 s. Because the executor is
FIFO and the analyzer runs on it, a `close()` can never overlap a
`pushGray()` still in flight. `SendController.stop()` sets the running flag
and joins the loop thread (which closes the sender in its `finally`) before
returning. `onDestroy()` stops both.

### 4. 16 KB page size

`packaging.jniLibs.useLegacyPackaging = false`. The `.so` files are copied
verbatim and packaged **Stored** (uncompressed), so the ELF page alignment
built by the Rust toolchain survives into the APK. Verified with
`zipalign -c -P 16` (exit 0).

### 5. Permissions

`CAMERA` is requested at runtime with `ActivityCompat.requestPermissions`
when Receive mode is opened; denial is reported in the UI instead of crashing.

---

## Self-test (no camera needed)

The **Self-test** button (Receive panel) exercises the exact camera receive
path without a camera:

1. `VqrSender.renderRgba(frame)`
2. wrap the luma into a **padded** plane (`rowStride = ceil(w/64)*64`)
3. `YuvYPlane.extract(w, h, plane, rowStride, 1)`
4. `VqrReceiver.pushGray(...)`
5. assert the reassembled payload equals the original 4096-byte input

It runs twice: once with a padded stride (the realistic case) and once with a
*tightly packed buffer but an over-reported stride*. Result is shown in the
result panel and logged as `SELFTEST PASS|FAIL ...`.

### adb hooks (for CI)

```bat
:: run the self-test on launch, without touching the camera
adb shell am start -W --activity-clear-task ^
  -n org.vqrlib.androidjavademo/.MainActivity --ez selftest true --es scheme FAST

:: open Receive mode directly
adb shell am start -W --activity-clear-task ^
  -n org.vqrlib.androidjavademo/.MainActivity --es mode receive
```

---

## Verification (actual results)

Environment: Windows, JDK 17.0.6 (Android Studio JBR), Gradle 8.9, AGP 8.5.2,
build-tools 37.0.0, test device **Pixel 6** (`1A231FDF6008XC`, Android API 37,
`arm64-v8a`).

| # | Check | Result |
|---|---|---|
| 1 | `gradlew clean assembleDebug` | **BUILD SUCCESSFUL** (43 tasks) |
| 2 | APK path / size | `app/build/outputs/apk/debug/app-debug.apk` — **10,102,871 bytes** (9.6 MiB) |
| 3 | `lib/arm64-v8a/libvqrlib_jni.so` present | **yes** — 1,984,552 B, `Stored` (0% compressed) |
| 3 | `lib/armeabi-v7a/libvqrlib_jni.so` present | **yes** — 1,447,056 B, `Stored` (0% compressed) |
| 4 | `zipalign.exe -c -P 16 4 <apk>` | **exit code 0** |
| 5 | `zipalign.exe -c 4 <apk>` | **exit code 0** |
| 6 | `.so` md5 identical to the Rust artifacts | **yes** (`e43b28dc…` arm64, `d3a17b2e…` armv7) — nothing re-aligned |
| 7 | Kotlin sources in project (`*.kt` / `*.kts`) | **0** |
| 8 | Kotlin Gradle plugins applied | **0** (`assertNoKotlin` runs on every build and passes) |
| 9 | `gradlew testDebugUnitTest` | **9 tests, 0 failures, 0 errors, 0 skipped** |
| 10 | Install on device | `Success` |
| 11 | Launch | `ResumedActivity: org.vqrlib.androidjavademo/.MainActivity`, no crash |
| 12 | Native library loads | `I vqrlib-java-demo: vqrlib native version: vqrlib-jni 0.1.0` |
| 13 | Send mode runs | `send start: EncodeConfig{scheme=FAST, … fps=10} payload=678B`; QR rendered in the `ImageView`; consecutive screenshots of the QR region differ and cycle → multi-frame loop at 10 fps |
| 14 | Save GIF on device | `Download/vqrlib/vqrlib-20261203-030934.gif`, **8,715 bytes**, valid `GIF89a` |
| 15 | Device GIF → host decode (`VqrLib.decodeGifFile`) | **678 bytes / 676 chars recovered**, matches the device text field exactly |
| 16 | Camera + `ImageAnalysis` on device | camera opened, `ImageAnalysis … ACTIVE`; analyzer delivered frames: `frame 1: 640x480 rowStride=640 pixelStride=1 rotation=90` … `frame 390` (~15 fps sustained) |
| 17 | **Self-test FAST** | `SELFTEST PASS scheme=FAST frames=68 294x294 paddedRowStride=320 payload=4096B elapsed=1124ms` |
| 18 | **Self-test COMPAT** | `SELFTEST PASS scheme=COMPAT frames=116 318x318 paddedRowStride=320 payload=4096B elapsed=1878ms` |

### Notes on the numbers

* The Pixel 6 reports `rowStride = 640` for a 640×480 analysis frame, i.e.
  already packed at that resolution. The **padded** path (which is what most
  HALs hand over) is exercised by the self-test (`rowStride = 320` for a
  294 px image) and by the unit tests (640×480 with a 1088-byte stride).
* `PushResult` from the JNI binding has only `SKIPPED / ACCEPTED / COMPLETE`,
  so the UI reports one combined counter
  **"skipped (no QR / foreign)"** — the binding cannot distinguish a frame
  with no QR from a QR belonging to another transfer. (The Dart binding
  exposes `missedFrames` / `foreignFrames`; the JNI one does not.)

### Not verified on a device

* **A live two-phone optical transfer** (this app sending on one phone and the
  same app receiving off the other's camera). Only one device was available.
  The equivalent path is covered by the self-test (render → padded luma →
  `pushGray` → reassembly) and by the GIF encode/decode round trip, but the
  real optical channel (focus, motion blur, screen refresh beating, angle)
  was not exercised.
* **`armeabi-v7a` runtime.** The ABI is packaged and zipalign-clean, but the
  test device is `arm64-v8a`; the 32-bit library was not executed.
* **API 26–28 file saving.** Those levels fall back to the app-specific
  external directory + `MediaScannerConnection`; the device is API 37, so
  the `MediaStore` path is what was actually exercised.
* **Release build** (`assembleRelease`) — unsigned, not built or tested.

---

## Project layout

```
android-java/
├── build.gradle                 # root: plugin versions + the assertNoKotlin guard
├── settings.gradle              # Groovy DSL (no .kts anywhere)
├── gradle.properties            # JDK 17 (Android Studio JBR), AndroidX
├── local.properties             # sdk.dir
├── gradlew / gradlew.bat / gradle/wrapper/     # Gradle 8.9
└── app/
    ├── build.gradle             # com.android.application, Java 17, copyNativeLibs
    └── src/
        ├── main/
        │   ├── AndroidManifest.xml            # CAMERA permission, portrait, launcher
        │   ├── java/org/vqrlib/              # the vqrlib Java binding (copied in,
        │   │                                 #   self-contained: VqrLib, VqrSender,
        │   │                                 #   VqrReceiver, EncodeConfig, Scheme,
        │   │                                 #   EcLevel, PushResult, NativeLoader…)
        │   ├── java/org/vqrlib/androidjavademo/
        │   │   ├── MainActivity.java         # UI wiring, mode switch, permissions, hooks
        │   │   ├── SendController.java       # sender thread, fps pacing, handle ownership
        │   │   ├── ReceiveController.java    # CameraX + handle-confined receiver
        │   │   ├── YuvYPlane.java          # stride-correct Y-plane extraction
        │   │   ├── SelfTest.java           # no-camera receive-path self-test
        │   │   └── FileSaver.java          # MediaStore / file saves, cache copies
        │   ├── jniLibs/
        │   │   ├── arm64-v8a/libvqrlib_jni.so
        │   │   └── armeabi-v7a/libvqrlib_jni.so
        │   └── res/
        │       ├── drawable/ic_launcher.xml
        │       ├── layout/activity_main.xml
        │       ├── layout/panel_send.xml
        │       ├── layout/panel_receive.xml
        │       ├── values/strings.xml
        │       └── values/themes.xml         # Theme.Material3.Light.NoActionBar
        └── test/java/org/vqrlib/androidjavademo/
            └── YuvYPlaneTest.java           # 9 host-side stride tests
```

## Known limitations

* `VqrCapture` is present in the copied binding but **does not work on
  Android** — the `capture` feature is compiled out of the `.so`. The camera
  is owned by the app and frames are pushed in via `pushGray`.
* COMPAT + compression is not offered: compression breaks the byte-exactness
  the COMPAT scheme exists to guarantee, so the checkbox is disabled when
  COMPAT is selected.
* The send loop runs forever; there is no ack channel from the receiver.
* `androidx.appcompat` / Material / CameraX are Kotlin-authored libraries, so
  `kotlin-stdlib` appears in the APK's dex as a **transitive runtime
  dependency of AndroidX**. This project contains no Kotlin source and applies
  no Kotlin plugin; dropping AppCompat/Material entirely is the only way to
  remove that transitive dependency, at the cost of the Material UI.
