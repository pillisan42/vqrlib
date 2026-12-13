/// High-level sender: payload bytes → animated QR frames.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'buffers.dart';
import 'encode_config.dart';
import 'errors.dart';
import 'generated/vqr_bindings.g.dart' as gen;
import 'images.dart';
import 'native_lib.dart';

/// A prepared QR transfer.
///
/// Build one from any payload; the sender chunks the payload, fountain-encodes
/// it and QR-encodes every frame up-front, then serves frames on demand in any
/// order.
///
/// ```dart
/// final cfg = EncodeConfig(chunkLen: 80, scheme: Scheme.fast, fps: 12);
/// final sender = VqrSender('hello vqrlib'.codeUnits, config: cfg);
/// print(sender.frameCount);          // number of QR frames in the loop
/// print(sender.loopDuration);        // Duration of one loop
/// final png = sender.renderPng(0);   // PNG bytes for frame 0
/// sender.dispose();
/// ```
///
/// **Ownership:** the underlying Rust handle belongs to the isolate that created
/// it. Never pass a `VqrSender` between isolates. Call [dispose] exactly once
/// (it is idempotent); using a disposed sender throws [VqrDisposedException]
/// rather than crashing.
class VqrSender {
  /// Encodes [payload] into a transfer.
  ///
  /// [config] selects chunk size, scheme, redundancy, EC level, render scale
  /// and fps; `null` fields take the library defaults.
  ///
  /// Throws [VqrException] when the payload is empty or the native encoder
  /// rejects the configuration.
  VqrSender(List<int> payload,
      {EncodeConfig config = EncodeConfig.defaults, VqrLib? lib})
      : _ffi = (lib ?? VqrLib.instance).ffi {
    final bytes = Uint8List.fromList(payload);
    if (bytes.isEmpty) {
      throw const VqrException('Payload is empty; nothing to send.',
          operation: 'VqrSender.new');
    }
    clearNativeError(_ffi);
    final handle = withEncodeConfigStruct((cfg) {
      config.applyTo(cfg);
      return withNativeBytes(
          bytes, (ptr) => _ffi.vqr_sender_new(ptr, bytes.length, cfg));
    });
    if (handle == nullptr) {
      throw VqrException('Could not create the sender.',
          nativeMessage: lastNativeError(_ffi), operation: 'VqrSender.new');
    }
    _handle = handle;
    payloadLen = bytes.length;
  }

  final gen.VqrNative _ffi;
  Pointer<gen.VqrSender>? _handle;

  /// Size of the original payload in bytes (set at construction).
  late final int payloadLen;

  /// `true` once [dispose] has run.
  bool get isDisposed => _handle == null;

  Pointer<gen.VqrSender> _ref([String? op]) {
    final h = _handle;
    if (h == null) throw VqrDisposedException('VqrSender', op);
    return h;
  }

  /// Number of QR frames in the animation.
  int get frameCount {
    final v = _ffi.vqr_sender_frame_count(_ref('frameCount'));
    if (v < 0) {
      throw VqrException('vqr_sender_frame_count failed.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.frameCount');
    }
    return v;
  }

  /// Bytes the frames carry after compression (<= [payloadLen] when the payload
  /// compresses).
  int get wirePayloadLen {
    final v = _ffi.vqr_sender_wire_payload_len(_ref('wirePayloadLen'));
    if (v < 0) {
      throw VqrException('vqr_sender_wire_payload_len failed.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.wirePayloadLen');
    }
    return v;
  }

  /// Seconds for one full loop of the animation, or `null` if unknown.
  double? get loopDurationSeconds {
    final v = _ffi.vqr_sender_loop_duration_secs(_ref('loopDurationSeconds'));
    return v < 0 ? null : v;
  }

  /// [loopDurationSeconds] as a [Duration].
  Duration get loopDuration => Duration(
      milliseconds: ((loopDurationSeconds ?? 0) * 1000).round());

  /// Protocol bytes for frame [index]
  /// (`"blockCode/chunkLen/total|payload"`).
  ///
  /// These are what you feed to `VqrReceiver.pushWire` — no QR decoding needed.
  ///
  /// Throws [RangeError] for an out-of-range index.
  Uint8List wireFrame(int index) {
    RangeError.checkValueInInterval(index, 0, frameCount - 1, 'index');
    final frame = callOutLen(
        _ffi, (outLen) => _ffi.vqr_sender_wire_frame(_ref('wireFrame'), index, outLen));
    if (frame == null) {
      throw VqrException('No wire frame at index $index.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.wireFrame');
    }
    return frame;
  }

  /// All frames' protocol bytes, in order.
  List<Uint8List> get wireFrames =>
      List<Uint8List>.generate(frameCount, wireFrame, growable: false);

  /// RGBA8888 render of frame [index].
  RgbaImage renderRgba(int index) {
    RangeError.checkValueInInterval(index, 0, frameCount - 1, 'index');
    final img = callOutWhLen(_ffi,
        (w, h, len) => _ffi.vqr_sender_render_rgba(_ref('renderRgba'), index, w, h, len));
    if (img == null) {
      throw VqrException('Could not render frame $index as RGBA.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.renderRgba');
    }
    return RgbaImage(img.width, img.height, img.bytes);
  }

  /// Grayscale render of frame [index].
  GrayFrame renderGray(int index) {
    RangeError.checkValueInInterval(index, 0, frameCount - 1, 'index');
    final img = callOutWhLen(_ffi,
        (w, h, len) => _ffi.vqr_sender_render_gray(_ref('renderGray'), index, w, h, len));
    if (img == null) {
      throw VqrException('Could not render frame $index as grayscale.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.renderGray');
    }
    return GrayFrame(img.width, img.height, img.bytes);
  }

  /// PNG bytes for frame [index].
  Uint8List renderPng(int index) {
    RangeError.checkValueInInterval(index, 0, frameCount - 1, 'index');
    final png = callOutLen(_ffi,
        (outLen) => _ffi.vqr_sender_render_png(_ref('renderPng'), index, outLen));
    if (png == null) {
      throw VqrException('Could not render frame $index as PNG.',
          nativeMessage: lastNativeError(_ffi),
          operation: 'VqrSender.renderPng');
    }
    return png;
  }

  /// The whole transfer as one looping animated GIF.
  Uint8List gifBytes() {
    final gif = callOutLen(
        _ffi, (outLen) => _ffi.vqr_sender_gif(_ref('gifBytes'), outLen));
    if (gif == null) {
      throw VqrException('Could not render the transfer as a GIF.',
          nativeMessage: lastNativeError(_ffi), operation: 'VqrSender.gifBytes');
    }
    return gif;
  }

  /// Releases the native sender. Idempotent.
  void dispose() {
    final h = _handle;
    if (h != null) {
      _handle = null;
      _ffi.vqr_sender_free(h);
    }
  }

  @override
  String toString() => 'VqrSender(payload: $payloadLen bytes, '
      'frames: ${isDisposed ? "disposed" : frameCount})';
}
