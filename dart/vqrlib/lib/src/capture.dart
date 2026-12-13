/// Frame sources: webcam, screen, clipboard, and files.
library;

import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'buffers.dart';
import 'encode_config.dart';
import 'errors.dart';
import 'generated/vqr_bindings.g.dart' as gen;
import 'images.dart';
import 'native_lib.dart';

/// A live (or file-backed) source of grayscale frames.
///
/// ```dart
/// final cap = VqrCapture.open(CaptureKind.screen);
/// while (true) {
///   final frame = cap.nextGray();
///   if (frame == null) {
///     // Nothing new *right now* — this is normal, poll again later.
///     await Future<void>.delayed(const Duration(milliseconds: 50));
///     continue;
///   }
///   receiver.pushGray(frame.width, frame.height, frame.bytes);
/// }
/// ```
///
/// **Ownership:** single-isolate. The device (camera / screen) is held open until
/// [dispose]. Dispose exactly once.
class VqrCapture {
  VqrCapture._(this._ffi, this._handle, this.kind);

  final gen.VqrNative _ffi;
  Pointer<gen.VqrCapture>? _handle;

  /// What kind of source this is.
  final CaptureKind kind;

  /// `true` once [dispose] has run.
  bool get isDisposed => _handle == null;

  Pointer<gen.VqrCapture> _ref([String? op]) {
    final h = _handle;
    if (h == null) throw VqrDisposedException('VqrCapture', op);
    return h;
  }

  /// Opens a capture source.
  ///
  /// [arg] is kind-specific:
  /// * [CaptureKind.webcam] — device index as a decimal string, or `null` for
  ///   the default camera.
  /// * [CaptureKind.screen] — monitor index as a decimal string, or `null` for
  ///   the primary monitor.
  /// * [CaptureKind.file] — path to a GIF / still image / directory of images.
  /// * [CaptureKind.clipboard] — ignored.
  ///
  /// [width]/[height] are the requested capture size; `0` means "source
  /// default".
  ///
  /// Throws [VqrException] when the source cannot be opened (including on
  /// Android builds where capture is compiled out).
  static VqrCapture open(
    CaptureKind kind, {
    String? arg,
    int width = 0,
    int height = 0,
    VqrLib? lib,
  }) {
    final ffi = (lib ?? VqrLib.instance).ffi;
    clearNativeError(ffi);
    final handle = arg == null
        ? ffi.vqr_capture_open(kind.code, nullptr, width, height)
        : withNativeString(
            arg,
            (cArg) => ffi.vqr_capture_open(kind.code, cArg.cast<Char>(), width, height));
    if (handle == nullptr) {
      throw VqrException('Could not open the ${kind.name} capture source.',
          nativeMessage: lastNativeError(ffi), operation: 'VqrCapture.open');
    }
    return VqrCapture._(ffi, handle, kind);
  }

  /// Opens the default (or [index]th) webcam.
  factory VqrCapture.webcam({int? index, VqrLib? lib}) => VqrCapture.open(
        CaptureKind.webcam,
        arg: index?.toString(),
        lib: lib,
      );

  /// Opens a screen/monitor capture ([monitor] `0` = primary).
  factory VqrCapture.screen({int? monitor, VqrLib? lib}) => VqrCapture.open(
        CaptureKind.screen,
        arg: monitor?.toString(),
        lib: lib,
      );

  /// Opens the system clipboard as a frame source.
  factory VqrCapture.clipboard({VqrLib? lib}) =>
      VqrCapture.open(CaptureKind.clipboard, lib: lib);

  /// Opens a GIF / still image / directory of images at [path].
  factory VqrCapture.file(String path, {VqrLib? lib}) =>
      VqrCapture.open(CaptureKind.file, arg: path, lib: lib);

  /// Pulls the next grayscale frame.
  ///
  /// Returns `null` when there is **nothing new right now** — that is the normal
  /// polling result, not a failure (the binding distinguishes it from a real
  /// error by clearing the thread-local error slot before the call).
  ///
  /// Throws [VqrException] on a genuine failure (device gone, capture error).
  GrayFrame? nextGray() {
    clearNativeError(_ffi);
    final out = calloc<Int32>(1);
    final outH = calloc<Int32>(1);
    final outLen = calloc<Size>(1);
    try {
      final ptr =
          _ffi.vqr_capture_next_gray(_ref('nextGray'), out, outH, outLen);
      if (ptr == nullptr) {
        final err = lastNativeError(_ffi);
        if (err != null) {
          throw VqrException('Capture failed.',
              nativeMessage: err, operation: 'VqrCapture.nextGray');
        }
        return null; // Nothing new. Poll again.
      }
      final bytes = takeBytes(_ffi, ptr, outLen.value);
      if (bytes == null) return null;
      return GrayFrame(out.value, outH.value, bytes);
    } finally {
      calloc.free(outLen);
      calloc.free(outH);
      calloc.free(out);
    }
  }

  /// Human-readable description of the source (e.g. `"screen:primary"`).
  String get description {
    final s = callOutLen(
        _ffi, (outLen) => _ffi.vqr_capture_description(_ref('description'), outLen));
    if (s == null) {
      throw VqrException('Could not read the capture description.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrCapture.description');
    }
    return utf8.decode(s, allowMalformed: true);
  }

  /// Lists available webcam identifiers (one per line in the native result).
  ///
  /// Returns an empty list when no cameras are available. Throws
  /// [VqrException] when capture is not compiled into the library build.
  static List<String> listCameras({VqrLib? lib}) {
    final ffi = (lib ?? VqrLib.instance).ffi;
    clearNativeError(ffi);
    final out = calloc<Size>(1);
    try {
      final ptr = ffi.vqr_capture_list_cameras(out);
      if (ptr == nullptr) {
        final err = lastNativeError(ffi);
        if (err != null) {
          throw VqrException('Could not list cameras.',
              nativeMessage: err, operation: 'VqrCapture.listCameras');
        }
        // NULL with no error means "no cameras found" (the native side returns an
        // empty buffer, which the ABI reports as NULL).
        return const <String>[];
      }
      final text = takeString(ffi, ptr, out.value) ?? '';
      return text
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList(growable: false);
    } finally {
      calloc.free(out);
      clearNativeError(ffi);
    }
  }

  /// Closes the source and releases the device. Idempotent.
  void dispose() {
    final h = _handle;
    if (h != null) {
      _handle = null;
      _ffi.vqr_capture_close(h);
    }
  }

  @override
  String toString() =>
      'VqrCapture(${kind.name}${isDisposed ? ", disposed" : ""})';
}
