/// High-level receiver: QR frames / images → reassembled payload.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'buffers.dart';
import 'encode_config.dart';
import 'errors.dart';
import 'generated/vqr_bindings.g.dart' as gen;
import 'native_lib.dart';

/// Reassembles a transfer from QR frames pushed into it.
///
/// Frames may arrive in any order, more than once, or not at all — the fountain
/// code sorts that out. Push whatever you have as often as you have it:
///
/// ```dart
/// final rx = VqrReceiver(scheme: Scheme.fast);
/// for (final frame in sender.wireFrames) {
///   final result = rx.pushWire(frame);
///   if (result == PushResult.complete) break;
/// }
/// final payload = rx.takeData()!;
/// rx.dispose();
/// ```
///
/// **Ownership:** single-isolate, single-threaded. Dispose exactly once; using a
/// disposed receiver throws [VqrDisposedException] instead of crashing.
class VqrReceiver {
  /// Creates a receiver for [scheme] (must match the sender's scheme).
  ///
  /// Throws [VqrException] if the native receiver could not be created.
  VqrReceiver({Scheme scheme = Scheme.fast, VqrLib? lib})
      : _ffi = (lib ?? VqrLib.instance).ffi {
    _scheme = scheme;
    clearNativeError(_ffi);
    final handle = _ffi.vqr_receiver_new(scheme.code);
    if (handle == nullptr) {
      throw VqrException('Could not create the receiver.',
          nativeMessage: lastNativeError(_ffi), operation: 'VqrReceiver.new');
    }
    _handle = handle;
  }

  final gen.VqrNative _ffi;
  Pointer<gen.VqrReceiver>? _handle;

  /// The scheme this receiver decodes.
  Scheme get scheme => _scheme;
  Scheme _scheme = Scheme.fast;

  /// `true` once [dispose] has run.
  bool get isDisposed => _handle == null;

  Pointer<gen.VqrReceiver> _ref([String? op]) {
    final h = _handle;
    if (h == null) throw VqrDisposedException('VqrReceiver', op);
    return h;
  }

  PushResult _push(int code, String op) {
    if (code == PushResult.error.code) {
      throw VqrException('$op failed.',
          nativeMessage: lastNativeError(_ffi), operation: op);
    }
    return PushResult.fromCode(code);
  }

  /// Feeds already-extracted protocol bytes (see `VqrSender.wireFrame`).
  PushResult pushWire(List<int> frame) {
    final bytes = Uint8List.fromList(frame);
    final code = withNativeBytes(
        bytes, (ptr) => _ffi.vqr_receiver_push_wire(_ref('pushWire'), ptr, bytes.length));
    return _push(code, 'VqrReceiver.pushWire');
  }

  /// Scans an 8-bit grayscale image ([width] x [height], row-major) for a QR
  /// code and feeds it.
  PushResult pushGray(int width, int height, Uint8List pixels) {
    final bytes = Uint8List.fromList(pixels);
    final code = withNativeBytes(bytes,
        (ptr) => _ffi.vqr_receiver_push_gray(
            _ref('pushGray'), width, height, ptr, bytes.length));
    return _push(code, 'VqrReceiver.pushGray');
  }

  /// Scans an 8-bit grayscale image for up to [maxCodes] QR codes and feeds
  /// every readable one into the transfer.
  ///
  /// Multi-channel senders flash the same (phase-shifted) animation on
  /// several QR codes at once, so one camera frame can contain any of them;
  /// fountain decoding is order-agnostic, so ingesting all of them speeds the
  /// transfer up. Unreadable/foreign codes are skipped individually.
  ///
  /// Returns [PushResult.complete] as soon as any code completes the
  /// transfer. [maxCodes] is clamped to >= 1.
  PushResult pushGrayMulti(
      int width, int height, Uint8List pixels, int maxCodes) {
    final bytes = Uint8List.fromList(pixels);
    final code = withNativeBytes(bytes,
        (ptr) => _ffi.vqr_receiver_push_gray_multi(
            _ref('pushGrayMulti'),
            width,
            height,
            ptr,
            bytes.length,
            maxCodes < 1 ? 1 : maxCodes));
    return _push(code, 'VqrReceiver.pushGrayMulti');
  }

  /// Scans an RGBA8888 image ([width] x [height]) for a QR code and feeds it.
  PushResult pushRgba(int width, int height, Uint8List pixels) {
    final bytes = Uint8List.fromList(pixels);
    final code = withNativeBytes(bytes,
        (ptr) => _ffi.vqr_receiver_push_rgba(
            _ref('pushRgba'), width, height, ptr, bytes.length));
    return _push(code, 'VqrReceiver.pushRgba');
  }

  /// Scans an in-memory PNG/JPEG for a QR code and feeds it.
  PushResult pushPng(Uint8List bytes) {
    final data = Uint8List.fromList(bytes);
    final code = withNativeBytes(
        data, (ptr) => _ffi.vqr_receiver_push_png(_ref('pushPng'), ptr, data.length));
    return _push(code, 'VqrReceiver.pushPng');
  }

  /// Whether the payload has been fully reassembled.
  bool get isComplete =>
      _ffi.vqr_receiver_is_complete(_ref('isComplete')) != 0;

  /// Reassembly progress in `0.0 ..= 1.0` (`0.0` when nothing is known yet).
  double get progress {
    final v = _ffi.vqr_receiver_progress(_ref('progress'));
    if (v < 0) return 0.0;
    return v > 1.0 ? 1.0 : v;
  }

  /// Total source blocks, once known (`-1` while unknown).
  int get totalChunks => _ffi.vqr_receiver_total_chunks(_ref('totalChunks'));

  /// Source blocks recovered so far (`-1` on error).
  int get receivedChunks =>
      _ffi.vqr_receiver_received_chunks(_ref('receivedChunks'));

  /// Payload bytes carried by each wire frame, learned from the header of
  /// the first ingested vqrlib frame. `0` until a frame arrives — or when
  /// the loaded native library predates this export. Use it to turn
  /// frame/chunk rates into byte rates (KB/s).
  int get chunkLen {
    try {
      final v = _ffi.vqr_receiver_chunk_len(_ref('chunkLen'));
      return v < 0 ? 0 : v;
    } on Object {
      return 0;
    }
  }

  /// Frames offered that contained no readable QR code.
  int get missedFrames =>
      _ffi.vqr_receiver_missed_frames(_ref('missedFrames'));

  /// QR frames that belonged to something other than a vqrlib transfer.
  int get foreignFrames =>
      _ffi.vqr_receiver_foreign_frames(_ref('foreignFrames'));

  /// The filename the sender suggested, once complete — or `null` when the
  /// transfer carried none. Use it to pre-fill save dialogs with the original
  /// name. Only meaningful after [isComplete]; stays valid until [reset] or the
  /// next completed transfer.
  ///
  /// Degrades to `null` when the loaded native library predates the
  /// filename exports (an app built against a stale `.so` must not crash at
  /// the end of an otherwise successful transfer).
  String? get filename {
    try {
      final len = _ffi.vqr_receiver_filename_len(_ref('filename'));
      if (len <= 0) return null;
      final ptr = _ffi.vqr_receiver_filename_bytes(_ref('filename'));
      if (ptr == nullptr) return null;
      return utf8.decode(ptr.asTypedList(len), allowMalformed: true);
    } on Object {
      // Missing symbol (old native lib) or handle issue: no usable name.
      return null;
    }
  }

  /// The last error message reported by the native library on this thread, or
  /// `null` when there is none.
  String? get lastError => lastNativeError(_ffi);

  /// Takes the completed payload out of the receiver.
  ///
  /// Returns `null` when the transfer is not complete yet (this is *not* an
  /// error — keep pushing frames).
  Uint8List? takeData() {
    if (!isComplete) return null;
    final out = calloc<Size>(1);
    try {
      final bytes =
          takeBytes(_ffi, _ffi.vqr_receiver_take_data(_ref('takeData'), out), out.value);
      return bytes;
    } finally {
      calloc.free(out);
      // `take_data` sets a "not complete" error when it has nothing; clear it so
      // it does not pollute later error reads.
      clearNativeError(_ffi);
    }
  }

  /// Clears all state so this receiver can take a brand-new transfer.
  void reset() {
    _ffi.vqr_receiver_reset(_ref('reset'));
    clearNativeError(_ffi);
  }

  /// Releases the native receiver. Idempotent.
  void dispose() {
    final h = _handle;
    if (h != null) {
      _handle = null;
      _ffi.vqr_receiver_free(h);
    }
  }

  @override
  String toString() => 'VqrReceiver(scheme: ${_scheme.wireName}, '
      'progress: ${(progress * 100).toStringAsFixed(0)}%, '
      'chunks: ${receivedChunks < 0 ? "?" : receivedChunks}/'
      '${totalChunks < 0 ? "?" : totalChunks})';
}

/// Scans an 8-bit grayscale image and returns the wire frames of every QR
/// code detected AND decoded in it (up to [maxCodes]) — **detection only**:
/// no receiver state is touched, so this is a pure function of the image.
///
/// This is the detection half of [VqrReceiver.pushGrayMulti], extracted so
/// the expensive scan can run in parallel across frames (one call per camera
/// frame in a pool of isolates) while ingestion stays sequential on a single
/// receiver — fountain decoding is order-agnostic, so frames scanned out of
/// order still count:
///
/// ```dart
/// for (final frame in scanGrayMulti(gray, w, h, maxCodes: 4)) {
///   if (rx.pushWire(frame) == PushResult.complete) break;
/// }
/// ```
///
/// [pixels] is row-major, `width * height` bytes, one byte per pixel.
/// Returns an empty list when the image holds no decodable vqrlib-agnostic
/// QR codes (foreign codes are included here — filtering is the receiver's
/// job via [VqrReceiver.pushWire]).
List<Uint8List> scanGrayMulti(Uint8List pixels, int width, int height,
    {int maxCodes = 1, VqrLib? lib}) {
  final ffi = (lib ?? VqrLib.instance).ffi;
  clearNativeError(ffi);
  final bytes = Uint8List.fromList(pixels);
  final outLen = calloc<Size>(1);
  try {
    final ptr = withNativeBytes(
        bytes,
        (p) => ffi.vqr_scan_gray_multi(width, height, p, bytes.length,
            maxCodes < 1 ? 1 : maxCodes, outLen));
    if (ptr == nullptr) {
      throw VqrException('scanGrayMulti',
          nativeMessage: lastNativeError(ffi) ?? 'unknown error');
    }
    final packed = takeBytes(ffi, ptr, outLen.value);
    if (packed == null || packed.isEmpty) return const <Uint8List>[];
    // Unpack the [u32 len][frame bytes]... sequence the native side wrote
    // (little-endian, parsed byte-wise so host endianness is irrelevant).
    final out = <Uint8List>[];
    var off = 0;
    while (off + 4 <= packed.length) {
      final len = packed[off] |
          (packed[off + 1] << 8) |
          (packed[off + 2] << 16) |
          (packed[off + 3] << 24);
      off += 4;
      if (len == 0 || off + len > packed.length) break;
      out.add(Uint8List.sublistView(packed, off, off + len));
      off += len;
    }
    return out;
  } finally {
    calloc.free(outLen);
  }
}

/// Layout-aware sibling of [scanGrayMulti]: splits the image into a
/// `cols` x `rows` grid at the midlines, scans every cell as a single-code
/// image and returns the union of wire frames found.
///
/// Multi-channel senders that lay codes out in a grid (2x2 for four
/// channels) defeat the whole-image multi-code detector, while per-cell
/// single-code scans recover all of them — verified for grids with split
/// misalignment up to ~±40 px. Cells are independent: one bad cell never
/// loses the others.
///
/// [pixels] is row-major, `width * height` bytes, one byte per pixel.
List<Uint8List> scanGrayGrid(Uint8List pixels, int width, int height,
    {int cols = 2, int rows = 2, int maxPerCell = 1, VqrLib? lib}) {
  final ffi = (lib ?? VqrLib.instance).ffi;
  clearNativeError(ffi);
  final bytes = Uint8List.fromList(pixels);
  final outLen = calloc<Size>(1);
  try {
    final ptr = withNativeBytes(
        bytes,
        (p) => ffi.vqr_scan_gray_grid(width, height, p, bytes.length,
            cols < 1 ? 1 : cols, rows < 1 ? 1 : rows, maxPerCell < 1 ? 1 : maxPerCell, outLen));
    if (ptr == nullptr) {
      throw VqrException('scanGrayGrid',
          nativeMessage: lastNativeError(ffi) ?? 'unknown error');
    }
    final packed = takeBytes(ffi, ptr, outLen.value);
    if (packed == null || packed.isEmpty) return const <Uint8List>[];
    // Unpack the [u32 len][frame bytes]... sequence (little-endian, parsed
    // byte-wise so host endianness is irrelevant).
    final out = <Uint8List>[];
    var off = 0;
    while (off + 4 <= packed.length) {
      final len = packed[off] |
          (packed[off + 1] << 8) |
          (packed[off + 2] << 16) |
          (packed[off + 3] << 24);
      off += 4;
      if (len == 0 || off + len > packed.length) break;
      out.add(Uint8List.sublistView(packed, off, off + len));
      off += len;
    }
    return out;
  } finally {
    calloc.free(outLen);
  }
}
