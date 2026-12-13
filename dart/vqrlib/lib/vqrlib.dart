/// Dart bindings for **vqrlib** — device-to-device data transfer over animated
/// QR codes.
///
/// The heavy lifting (fountain coding, QR encoding/decoding, GIF encoding,
/// screen/clipboard/webcam capture) happens in a Rust core exposed through a
/// small, stable C ABI (`vqrlib_ffi`). This package wraps that ABI in a safe,
/// idiomatic, null-safe Dart API:
///
/// * [VqrSender] — payload bytes → QR frames (wire bytes, PNG, RGBA, GIF).
/// * [VqrReceiver] — QR frames / images → reassembled payload.
/// * [VqrCapture] — webcam / screen / clipboard / file frame sources.
/// * [receiveFrom] — a cancellable `Stream<ReceiveEvent>` combining the two.
/// * [VqrLib] — native library resolution plus one-shot helpers
///   ([VqrLib.encodeGif], [VqrLib.decodeGifFile]).
///
/// ## 30-second example
///
/// ```dart
/// import 'package:vqrlib/vqrlib.dart';
///
/// void main() {
///   final payload = 'Hello from Dart over a QR code!'.codeUnits;
///   final sender = VqrSender(payload,
///       config: const EncodeConfig(chunkLen: 60, fps: 12));
///
///   final rx = VqrReceiver(scheme: Scheme.fast);
///   for (final frame in sender.wireFrames) {
///     if (rx.pushWire(frame) == PushResult.complete) break;
///   }
///
///   print(String.fromCharCodes(rx.takeData()!)); // Hello from Dart over a QR code!
///   sender.dispose();
///   rx.dispose();
/// }
/// ```
///
/// ## Memory and threading rules
///
/// Every buffer returned by the native library is `malloc`'d in Rust and freed
/// with `vqr_free()` — this package does that for you, in `finally` blocks, so
/// Dart code never sees a raw pointer it has to release. Handles are
/// **single-threaded**: keep a sender / receiver / capture on the isolate that
/// created it, and call `dispose()` exactly once (all `dispose()`s are
/// idempotent; use-after-dispose throws [VqrDisposedException] rather than
/// crashing).
///
/// See `doc/API.md`, `doc/ARCHITECTURE.md`, `doc/BINDING.md` and `doc/BUILD.md`
/// in this package for the full documentation set.
library;

export 'src/buffers.dart';
export 'src/capture.dart' show VqrCapture;
export 'src/encode_config.dart'
    show Scheme, EcLevel, QrBackend, PushResult, CaptureKind, EncodeConfig;
export 'src/errors.dart' show VqrException, VqrDisposedException, VqrLibraryNotFoundException;
export 'src/images.dart' show GrayFrame, RgbaImage;
export 'src/native_lib.dart' show VqrLib;
export 'src/receiver.dart' show VqrReceiver, scanGrayGrid, scanGrayMulti;
export 'src/sender.dart' show VqrSender;
export 'src/stream_api.dart' show ReceiveEvent, ReceiveProgress, ReceiveCompleted, receiveFrom;
export 'src/generated/vqr_bindings.g.dart' show VqrNative;
