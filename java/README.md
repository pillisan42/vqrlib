# vqrlib — Java bindings & JavaFX demo

Java 21 binding library (`org.vqrlib`) over the prebuilt Rust JNI library
`core/target/release/vqrlib_jni.dll`, plus a single-window **JavaFX desktop
demo** with **Send** and **Receive** modes.

```
java/
├── vqrlib-java/          # the binding library (pure Java, no deps)
│   └── src/main/java/org/vqrlib/
│       ├── VqrLib.java         # version(), encodeGif(), decodeGifFile()
│       ├── VqrSender.java      # payload -> loopable QR frames (AutoCloseable)
│       ├── VqrReceiver.java    # frames -> reassembled payload (AutoCloseable)
│       ├── VqrCapture.java     # webcam/screen/clipboard/file capture source
│       ├── EncodeConfig.java   # builder: scheme, chunkLen, redundancy, EC, fps...
│       ├── Scheme/EcLevel/PushResult/CaptureKind  (enums)
│       ├── RgbaImage / GrayFrame                    (records)
│       ├── NativeLoader.java   # robust DLL loading, lists every path tried
│       └── VqrException.java
├── javafx-demo/          # the demo app (demo.VqrDemoApp)
├── lib/javafx/           # JavaFX 21.0.4 jars (Maven Central, -win = classes+dlls)
├── lib/javafx-natives/   # extracted JavaFX .dll files
├── out/                  # build output (created by build.ps1)
├── build.ps1             # compile everything + jar the binding
├── run-demo.ps1          # launch the JavaFX demo
└── run-test.ps1          # headless round-trip test (no display needed)
```

## Quick start

```powershell
cd C:\P\200.DEV\vqrlib\java
powershell -ExecutionPolicy Bypass -File build.ps1      # compile + jar
powershell -ExecutionPolicy Bypass -File run-test.ps1   # headless round-trip test
powershell -ExecutionPolicy Bypass -File run-demo.ps1   # launch the demo window
```

Requires: JDK 21 (auto-detected from `JAVA_HOME`, `C:\Program Files\Zulu\zulu-21`,
or `C:\Program Files\Java\jdk-21`) and the Rust build at
`core/target/release/vqrlib_jni.dll`. Override the DLL location with
`$env:vqrlibDll = "C:\path\to\vqrlib_jni.dll"`.

## Native library loading

`NativeLoader` (invoked lazily by every class) tries, in order:

1. `-Dvqrlib.library=<absolute path to vqrlib_jni.dll>`
2. `-Dvqrlib.library.path=<directory containing it>`
3. `System.loadLibrary("vqrlib_jni")` (i.e. `java.library.path`)
4. Well-known relative paths (working dir, `core/target/release`, next to the jar)

On failure it throws a `VqrException` listing **every** path attempted and why
each failed — never a bare `UnsatisfiedLinkError`.

## Plain javac invocations (no PowerShell)

```bat
set JDK=C:\Program Files\Zulu\zulu-21\bin
set MODPATH=lib\javafx\javafx-base-21.0.4-win.jar;lib\javafx\javafx-graphics-21.0.4-win.jar;lib\javafx\javafx-controls-21.0.4-win.jar

:: binding library
%JDK%\javac -d out\vqrlib-java vqrlib-java\src\main\java\org\vqrlib\*.java

:: headless test
%JDK%\javac -cp out\vqrlib-java -d out\test vqrlib-java\src\test\java\VqrRoundTripTest.java
%JDK%\java  "-Dvqrlib.library=C:\P\200.DEV\vqrlib\core\target\release\vqrlib_jni.dll" ^
    -cp "out\vqrlib-java;out\test" VqrRoundTripTest

:: JavaFX demo (note: the -win jars contain both classes and native dlls)
%JDK%\javac --module-path %MODPATH% --add-modules javafx.controls,javafx.graphics,javafx.base ^
    -cp out\vqrlib-java -d out\demo javafx-demo\src\main\java\demo\VqrDemoApp.java
%JDK%\java  "-Dvqrlib.library=C:\P\200.DEV\vqrlib\core\target\release\vqrlib_jni.dll" ^
    --module-path %MODPATH% --add-modules javafx.controls,javafx.graphics,javafx.base ^
    -cp "out\vqrlib-java;out\demo" demo.VqrDemoApp
```

> The plain (non-`-win`) `javafx-*-21.0.4.jar` files on Maven Central are empty
> placeholders; the real classes ship in the `-win` classifier jars, which is
> why those are what goes on `--module-path`.

## API notes

```java
// Send: build a loopable QR video of a payload
try (VqrSender tx = new VqrSender(payload, EncodeConfig.goCompatible(80))) {
    int n = tx.frameCount();
    byte[] png = tx.renderPng(i);        // push straight into a receiver
    RgbaImage img = tx.renderRgba(i);    // width/height/rgba record
    byte[] gif = VqrLib.encodeGif(payload, cfg);
}

// Receive: feed frames until complete
try (VqrReceiver rx = new VqrReceiver(Scheme.FAST)) {
    while (!rx.isComplete()) {
        PushResult r = rx.pushGray(w, h, pixels);   // or pushWire/pushRgba/pushPng
        // r == SKIPPED is normal (no QR in frame); progress() gives 0..1
    }
    byte[] data = rx.takeData();
}

// Capture: poll a source; nextGray() == null means "nothing new", NOT an error
try (VqrCapture cap = VqrCapture.open(CaptureKind.WEBCAM, deviceId, 0, 0)) {
    GrayFrame f = cap.nextGray();
}
```

- `EncodeConfig` sentinels: `chunkLen <= 0`, `redundancy < 0`, `ecLevel == null`,
  `scale <= 0`, `quietZone < 0`, `fps <= 0` all mean "library default".
- Schemes: `FAST` (RaptorQ) / `COMPAT` (Go-compatible). EC levels: L/M/Q/H.
- All handles are `AutoCloseable`; using a closed handle throws `VqrException`.

## Demo app

**Send mode** — payload text area (+ load file), scheme/chunk-len/redundancy/EC/
fps/scale options, frame loop playback at the configured fps, live
frame-index + wire-size readout, **Save GIF**. The loop runs forever; there is
no ack channel from the receiver.

**Receive mode** — four selectable sources:

| Source    | Picker                    | Poll rate |
|-----------|---------------------------|-----------|
| Webcam    | `VqrCapture.listCameras()`| ~30 fps   |
| Screen    | monitor index             | ~30 fps   |
| Clipboard | (pasted / PrintScreen img)| ~4 fps    |
| File      | `.gif` file chooser       | 100 ms    |

Capture + decode run on a single background thread; UI updates are marshalled
with `Platform.runLater`. Shows live preview, progress bar, scanned/accepted/
missed frame counters, chunk counts, and a completion panel (text preview, byte
count, save-to-file). **Reset** starts a new transfer.

## Verified

- `javac` compiles binding + test + demo with zero errors (JDK 21.0.3 Zulu).
- `VqrRoundTripTest`: 225 checks — version, wire round-trip (FAST + COMPAT),
  PNG and RGBA round-trips, GIF encode/decode round-trips (both schemes),
  receiver reset, camera listing. All PASS.
- `FileSourceTest`: GIF → `VqrCapture(FILE)` → `pushGray` loop → payload match. PASS.
- `run-demo.ps1` launches the window ("vqrlib JavaFX demo") with no exception.
