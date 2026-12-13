# javafx-demo/tools — self-test harness

Everything here supports verification of the concurrency / FX-thread fixes in
`src/main/java/demo/VqrDemoApp.java`. Nothing in this directory ships in the
runtime path except `demo.SelfTest`, which is inert unless the JVM is started
with `-Ddemo.selftest=<mode>`.

## Files

| File | What it is |
|---|---|
| `VqrDemoApp.java.baseline-before-fix` | Verbatim copy of the demo **before** the C-1 / H-5 / L-13 / L-14 fixes. Kept so the "before" numbers can be re-measured. Not compiled (outside `src/`). |
| `run-selftest.ps1` | Launches the built demo with `-Ddemo.selftest=...` and forwards the tunables. |
| `../src/main/java/demo/SelfTest.java` | The harness itself (compiled with the demo). |

## Running

```powershell
cd C:\P\200.DEV\vqrlib\java
powershell -ExecutionPolicy Bypass -File build.ps1
cd javafx-demo\tools
powershell -ExecutionPolicy Bypass -File run-selftest.ps1 -mode all -iters 20
```

Requires a desktop session (it drives the real JavaFX window) and the prebuilt
`core/target/release/vqrlib_jni.dll` (override with `$env:vqrlibDll`).
Exit code: `0` = all selected modes passed, `1` = a mode failed, `2` = harness error.

## Modes

| Mode | Verifies | What it asserts |
|---|---|---|
| `race` | C-1 | 20+ real `startReceiving()` → delay → `stopReceiving()` cycles on SCREEN capture without a JVM crash; reports each stop's duration. |
| `raceprobe` | C-1 (evidence) | Replays the **old buggy** shutdown (interrupt + free on the caller thread) against the real native library and counts how many frees landed while the worker was inside `nativeNextGray`/`nativePushGray`. |
| `jank` | H-5 | FX-thread gap while a large send encodes. Pre-fix the gap equals the encode time; post-fix it stays in the low ms. |
| `gifjank` | H-5 | Same, through `SendPane.encodeGifAsync(File)`. |
| `gifjankfx` | H-5 (control) | Runs the GIF encode **on the FX thread** (what the old `saveGif()` did) to quantify the freeze. |
| `complete` | L-13, reset safety | Receives a GIF to COMPLETE, then asserts the frame counters stop moving, the payload matches, and Reset works both idle and while a worker is live. |
| `cancelrace` | H-5 cancel path | Repeated `startPlayback()` → 15 ms → `stopPlayback()` while the encode is in flight; asserts no crash and no orphan session left animating. |
| `shots` | AtlantaFX restyle (visual) | Drives the **real** header controls — `themeBox` (theme picker) and the Send/Receive `ToggleLabel`s — through six states (Send/Primer Light, Send/Dracula, Receive idle, Receive mid-transfer/Nord Dark, Receive COMPLETE/Cupertino Light, Send with the frame loop playing). Each state writes `stepNN-<label>.ready` into `-Ddemo.shot.dir` and blocks until the capture script writes `stepNN.ack`, so an external screenshotter can grab the window while the state is held. Not part of `all`. |

### Screenshotting the `shots` mode

The app cannot screenshot itself (no `javafx.swing` jar here), so the capture side
runs out-of-process. Start the capture loop first, then the app:

```powershell
# 1. capture loop (waits for the .ready markers, screenshots the window, acks)
Start-Process powershell -ArgumentList '-ExecutionPolicy','Bypass','-File','capture-loop.ps1','-Steps','6','-Dir',"$env:TEMP\vqrshots\c1"

# 2. the app, told where to drop the markers
$env:JAVA_TOOL_OPTIONS = "-Ddemo.shot.dir=$env:TEMP\vqrshots\c1"
powershell -ExecutionPolicy Bypass -File run-selftest.ps1 -mode shots
```

`capture-loop.ps1` / `capture-window.ps1` are the harness scripts used for the
run below (kept outside the repo; they need `System.Drawing` + Win32
`GetWindowRect`/`CopyFromScreen`, not JavaFX).

## Tunables (`-D...`)

* `demo.selftest.iters` — iterations for race / raceprobe / cancelrace (default 12)
* `demo.selftest.hold`  — ms between start and stop (default 120)
* `demo.selftest.kb`    — payload size in KiB (default 20)
* `demo.selftest.maxjank` — max acceptable FX-thread gap in ms (default 250)

## Measured on this machine (2026-12-03, 3 monitors, Zulu 21.0.3)

| Measurement | Before | After |
|---|---|---|
| `startPlayback()` blocking the FX thread, 20 KB | 504 ms | 8–11 ms |
| max FX-thread gap during send encode | 504.1 ms | 16–20 ms |
| max FX-thread gap during GIF save (1.1 MB) | 409–446 ms (inline) | 2.6–2.8 ms (async) |
| buggy-pattern frees overlapping a live native call | 20/20 | n/a (pattern removed) |
| start/stop race cycles, crashes | 12 `IllegalStateException` per run + freed-handle decode errors every iteration | 0 exceptions in 120 cycles |
| `stopReceiving()` wall time | 0–718 ms (racy) | 16–175 ms (bounded, joins the worker) |

## AtlantaFX restyle verification (2026-12-03)

Runtime theme switching, driven through the real header `ComboBox` in
`shots` mode; the user-agent stylesheet reported by the running JVM, plus the
mean window colour of the matching screenshot:

| Step | Theme applied (`Application.getUserAgentStylesheet()`) | mean RGB | header RGB |
|---|---|---|---|
| 1 Send | `/atlantafx/base/theme/primer-light.css` | (241,242,243) | (240,241,243) |
| 2 Send | `/atlantafx/base/theme/dracula.css` | (117,118,127) | (34,35,43) |
| 3 Receive | `/atlantafx/base/theme/primer-light.css` | (243,244,246) | (240,241,243) |
| 4 Receive (live) | `/atlantafx/base/theme/nord-dark.css` | (68,73,84) | (42,47,56) |
| 5 Receive (COMPLETE) | `/atlantafx/base/theme/cupertino-light.css` | (230,231,233) | (236,236,240) |
| 6 Send (playing) | `/atlantafx/base/theme/primer-light.css` | (215,216,217) | (240,241,243) |

The QR stage is verified by pixel content, not by eye: dark-module fraction in
the preview region is **0.0 %** before playback (step 1) and **25.7 %** with the
frame loop running (step 6, `frame 19 / 26`).

Note: the screenshots exist but were **not visually inspected** — the model that
produced this restyle cannot view images. The numbers above are the evidence; a
human should still eyeball `$TEMP\vqrshots\cycle3\*.png`.
