# vqrlib — Flutter desktop demo (Windows)

Send / Receive animated-QR transfers with the `vqrlib` Dart package
(`../../dart/vqrlib`) on top of the prebuilt Rust core
(`../../core/target/release/vqrlib_ffi.dll`).

Owned directory: `apps/flutter_desktop_demo/` — nothing outside it is touched.

---

## Run

```powershell
cd C:\P\200.DEV\vqrlib\apps\flutter_desktop_demo
flutter pub get
flutter run -d windows                 # debug
flutter build windows --release        # release exe
```

Release binary: `build\windows\x64\runner\Release\flutter_desktop_demo.exe`
(the build copies `vqrlib_ffi.dll` next to the exe — see
`windows/runner/CMakeLists.txt`, override with `-DVQRLIB_FFI_DLL=...`).

If the native library cannot be found, set `VQRLIB_LIBRARY=<path to dll>` or use
the **“Locate library”** button in the app's status bar. The resolved
version / path / capture availability is always shown in that status bar.

### Command-line flags

| flag | effect |
|---|---|
| `--file=<path.gif>` | preloads a GIF into the Receive panel's file source |
| `--source=file\|screen\|clipboard\|webcam` | preselects the capture source |
| `--auto-receive` | starts the receive loop immediately on launch |
| `--auto-send` | starts the send loop immediately on launch |

The auto flags exist so the release binary can be smoke-tested from a console:
they log to stdout (`[vqr] send: frame 2/5`, `[vqr] receive: COMPLETE 83 bytes …`).

---

## Architecture

```
lib/
  main.dart                 app shell, Send/Receive toggle, native status bar
  src/native_bootstrap.dart VqrLib probing / “locate DLL” support
  src/send_panel.dart       Send UI (payload, encoder controls, QR display)
  src/receive_panel.dart    Receive UI (source picker, preview, progress, result)
  src/send_worker.dart      worker isolate: VqrSender + frame loop + GIF encode
  src/receive_worker.dart   worker isolate: VqrCapture + VqrReceiver poll loop
tool/e2e_check.dart         CLI end-to-end check of the package paths used here
```

**The UI isolate never calls into the native library.** Every `VqrSender`,
`VqrReceiver` and `VqrCapture` handle lives on a dedicated worker isolate and
talks to the UI over a `SendPort` with plain `Map<String, Object?>` messages.
The send loop creates its `VqrSender` **once per Start** and reuses that handle
for every frame; it is disposed on Stop. The receive poll loop mirrors
`receiveFrom()`'s semantics (`nextGray() == null` means “nothing new, poll
again”, never an error) but is hand-rolled because the panel also needs every
raw frame for the live preview and `VqrCapture` is a concrete handle that
cannot be wrapped. Preview frames are downscaled to ≤520 px wide and capped at
~15 fps on the worker before crossing the port.

---

## Verification (what was actually run)

| check | result |
|---|---|
| `flutter pub get` | OK |
| `flutter analyze` | **No issues found** |
| `flutter build windows --release` | OK — `build\windows\x64\runner\Release\flutter_desktop_demo.exe` (80 KB exe + 20.3 MB `flutter_windows.dll` + 1.8 MB `vqrlib_ffi.dll`, ~22 MB total in `Release\`) |
| `flutter test` (8 tests) | all pass |
| release exe launches | OK, stays running, no exceptions (only the Impeller backend notice) |
| release exe decodes a GIF (Receive → File) | OK — `--file=build\tool_check.gif --auto-receive` logged `COMPLETE 83 bytes :: vqrlib end-to-end check — the quick brown fox jumps over the lazy dog. 0123456789` |
| release exe animates Send | OK — `--auto-send` logged `frame 1/2`, `frame 2/2`, … cycling at the configured fps |
| package-level round trip | `dart run tool/e2e_check.dart` → GIF encode → file capture → `receiveFrom` → identical payload |

### Tests

* `test/workers_test.dart` (real DLL, real isolates)
  * `SendWorker` emits frame indices that advance and wrap from one sender handle
  * `SendWorker` renders a valid animated GIF on request
  * `ReceiveWorker` decodes a GIF file back to the exact payload and emits progress
  * `ReceiveWorker.listCameras()` returns without crashing (empty on this machine)
* `test/widget_test.dart` (real widgets, real isolates)
  * app boots with Send / Receive segments
  * **Send mode animates**: the `n / total` frame counter advances
  * **Receive mode decodes a GIF** and the completion panel shows the payload,
    the byte count and a Save button
  * live preview `RawImage` appears from captured frames

### Not verified (and why)

* **Webcam source**: `VqrCapture.listCameras()` returns `[]` on this machine —
  no camera hardware. The code path (device index → `CaptureKind.webcam`) is
  exercised only as far as enumeration.
* **Screen source**: opens correctly (`screen: \\.\DISPLAY2 (3840x2160)`,
  frames delivered at 1600×900) but **no QR was ever detected** — every frame
  reported `missed`, and after ~15 s the capture died with
  `capture error: screen capture failed: Descripteur non valide (0x80070006)`.
  Most likely the captured display is not the one the app window is drawn on in
  this headless/VM environment. The app handled the failure correctly (error
  surfaced in the UI, polling stopped, process alive). **Possible native-layer
  bug to look at: the screen capture handle going invalid after ~15 s.**
* **Clipboard source**: opens (`clipboard: system clipboard images`) but
  `nextGray()` returned nothing new for a 270×270 GIF frame and a 270×270
  bitmap placed on the clipboard from PowerShell — no frames delivered, so the
  decode path was not exercised. Unverified in this environment.
* **File dialogs** (`Save GIF`, `Save to file`, `Load file`, `Choose`):
  `file_picker` needs real user interaction; the byte-producing side
  (`VqrLib.encodeGif` / payload bytes) is covered by the worker tests, the
  dialog wiring is not.
