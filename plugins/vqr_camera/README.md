# vqr_camera

High-performance camera receiver plugin for vqrlib transfers on Android.

**The idea**: the `camera` plugin's per-frame Java→Dart pixel copy caps image
analysis at ~30fps (flutter/flutter#198219). This plugin moves the decode into
the native pipeline instead:

```
CameraX ImageAnalysis (YUV, best-effort 60fps via CONTROL_AE_TARGET_FPS_RANGE)
  → Analyzer: copy Y plane into a pooled buffer, close the proxy IMMEDIATELY
    (the camera pipeline is never blocked by decoding)
  → scan pool (N threads): vqrlib Rust `scan_gray_grid`/`scan_gray_multi`
    via JNI (stateless, parallel-safe)
  → single ingest thread: Rust `Receiver` (fountain session)
  → Dart: only KB-sized events (diagnostics @4Hz, completion + payload)
```

No raw pixels ever cross to Dart. The Rust half lives in
`core/vqrlib-camera` (crate `vqrlib-camera`, cdylib `libvqrlib_camera.so`);
build it with `scripts/build-rust.ps1` — the plugin's gradle `preBuild` copies
fresh `.so` files into `jniLibs/<abi>/` automatically.

## Usage (see `apps/flutter_android_simple` for the full integration)

```dart
final controller = VqrCameraController(
  VqrCameraConfig(width: 1920, height: 1080, fps: 60, channels: 4),
);
// 1. start (the preview is a Flutter Texture — no platform view)
await controller.start();
// 2. mount the preview (ordinary render object; positions like any widget)
SizedBox.expand(child: controller.previewWidget());
// 3. listen
controller.statsStream.listen((s) { /* cam fps, scan fps, drops, progress */ });
controller.completionStream.listen((c) { /* c.payload, c.filename */ });
// 4. tap-to-focus on the code (widget-local tap coords + widget size)
// GestureDetector(onTapUp: (d) => controller.focusAt(
//     d.localPosition.dx, d.localPosition.dy, d.size.width, d.size.height));
// 5. teardown
await controller.stop();
```

`channels` drives the native grid split (4 → 2×2, 2 → one row, 1 → none),
mirroring the sender's layout; a whole-frame union pass runs as fallback when
the grid comes up short (e.g. an old row-layout sender).

## Layout

- `android/src/main/kotlin/org/vqrlib/camera/` — plugin (method/event
  channels), session (CameraX lifecycle, SurfaceProducer preview texture,
  Y-plane copy, scan pool, ingest, diagnostics, tap-to-focus), JNI
  declarations.
- `lib/` — Dart API (`VqrCameraController`, `VqrCameraConfig`,
  `VqrCameraStats`, `VqrCompletion`).
- Rust: `core/vqrlib-camera` (workspace crate).

Android-only for now (the host apps' desktop receivers use other capture
paths).