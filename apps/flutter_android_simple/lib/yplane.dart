import 'dart:typed_data';

/// Result of extracting a Y (luma) plane from a YUV_420_888 frame.
class GrayPlane {
  const GrayPlane(this.width, this.height, this.bytes);

  final int width;
  final int height;
  final Uint8List bytes;

  bool get valid => bytes.length == width * height;
}

/// Extracts the Y (luma) plane of a YUV_420_888 frame as an unpadded,
/// row-major `width * height` [Uint8List].
///
/// The camera plugin hands us planes whose `rowStride` is usually LARGER than
/// the image width (alignment padding), and whose `pixelStride` is 1 for the Y
/// plane but may be > 1 for U/V. A bulk copy of the raw buffer would shear
/// every row by the padding amount and the QR decoder would never see a valid
/// code — so we MUST copy row-by-row:
///
/// ```dart
/// out[row * width + col] = buf[row * rowStride + col * pixelStride];
/// ```
///
/// [bytes] is the raw plane buffer (e.g. `CameraImage.planes[0].bytes`),
/// [rowStride] bytes between the start of consecutive rows, and
/// [pixelStride] bytes between consecutive pixels within a row.
Uint8List extractYPlane({
  required Uint8List bytes,
  required int width,
  required int height,
  required int rowStride,
  required int pixelStride,
}) {
  if (rowStride < 0 || pixelStride <= 0) {
    throw ArgumentError.value(rowStride, 'rowStride', 'must be >= 0');
  }
  if (pixelStride < 1) {
    throw ArgumentError.value(pixelStride, 'pixelStride', 'must be >= 1');
  }
  // Stride safety: some devices report bytesPerRow > width on an already
  // trimmed buffer. If the reported stride doesn't fit the buffer but the
  // packed one does, use the packed stride instead of throwing.
  var stride = rowStride;
  if (bytes.length < (height - 1) * stride + width &&
      bytes.length >= width * height) {
    stride = width;
  }

  final out = Uint8List(width * height);
  if (pixelStride == 1) {
    // Fast path: contiguous per-row memcpy (setRange) instead of a
    // per-byte Dart loop — several times faster at 1080p, which matters
    // because this runs on EVERY camera frame inside the detector isolates.
    for (var row = 0; row < height; row++) {
      final srcRow = row * stride;
      final dst = row * width;
      out.setRange(dst, dst + width, bytes, srcRow);
    }
    return out;
  }
  for (var row = 0; row < height; row++) {
    final srcRow = row * stride;
    var dst = row * width;
    for (var col = 0; col < width; col++) {
      out[dst++] = bytes[srcRow + col * pixelStride];
    }
  }
  return out;
}

/// Convenience: wraps [extractYPlane] in a [GrayPlane].
GrayPlane extractYPlaneAs({
  required Uint8List bytes,
  required int width,
  required int height,
  required int rowStride,
  required int pixelStride,
}) =>
    GrayPlane(width, height, extractYPlane(
      bytes: bytes,
      width: width,
      height: height,
      rowStride: rowStride,
      pixelStride: pixelStride,
    ));

/// Why a frame could not be turned into a decodable luma plane.
///
/// The previous implementation returned `null` for every failure, which made a
/// total decode failure indistinguishable from "the camera just sees nothing".
/// These reasons exist so the UI can say *what* is wrong instead of hanging on
/// "Scanning…" forever.
enum YFailure {
  /// The stream is not YUV420 — we cannot take a Y plane from it at all.
  wrongFormat,

  /// The plane buffer is shorter than the plane geometry implies.
  bufferTooSmall,

  /// `bytesPerPixel` on the Y plane was something other than 1, which we cannot
  /// handle without knowing the actual layout.
  unsupportedPixelStride,
}

class YExtract {
  const YExtract.ok(GrayPlane this.plane) : failure = null, detail = null;
  const YExtract.fail(YFailure this.failure, String this.detail) : plane = null;

  final GrayPlane? plane;
  final YFailure? failure;
  final String? detail;

  bool get ok => plane != null;
}

/// Robust Y-plane extraction that tolerates BOTH buffer layouts the camera plugin
/// can hand us.
///
/// There are two real layouts, and which one you get depends on plugin version
/// and device:
///
/// **A. Padded** — `bytes.length == rowStride * height`, with `rowStride > width`
/// alignment padding at the end of each row. Row-by-row copy with the stride.
///
/// **B. Trimmed** — `bytes.length == width * height`, i.e. the plugin already
/// removed the padding, but it *still reports* `bytesPerRow > width`.
///
/// The old code only handled (A): its guard
/// `buf.length >= (height-1)*rowStride + width*pixelStride` fails on layout (B)
/// for every single frame, so **nothing was ever pushed to the decoder** and the
/// UI sat on "Scanning…" indefinitely. When the reported stride does not fit the
/// buffer, fall back to a packed stride of `width * pixelStride` if that fits.
///
/// Never silently drop a frame: on failure, [YExtract.detail] carries the actual
/// numbers so they can be shown in the UI.
YExtract extractYPlaneSafe({
  required String formatGroup,
  required Uint8List bytes,
  required int width,
  required int height,
  required int rowStride,
  required int pixelStride,
}) {
  if (formatGroup != 'yuv420') {
    return const YExtract.fail(
      YFailure.wrongFormat,
      'camera stream is not yuv420, so there is no Y plane to read',
    );
  }
  if (width <= 0 || height <= 0) {
    return YExtract.fail(
      YFailure.bufferTooSmall,
      'degenerate frame size ${width}x$height',
    );
  }
  if (pixelStride != 1) {
    return YExtract.fail(
      YFailure.unsupportedPixelStride,
      'Y plane bytesPerPixel is $pixelStride, expected 1',
    );
  }

  final paddedNeeded = (height - 1) * rowStride + width * pixelStride;
  final packedStride = width * pixelStride;
  final packedNeeded = packedStride * height;

  int effectiveStride;
  if (rowStride >= packedStride && bytes.length >= paddedNeeded) {
    // Layout A: honour the reported stride.
    effectiveStride = rowStride;
  } else if (bytes.length >= packedNeeded) {
    // Layout B: the buffer is already packed; the reported stride is a lie
    // (or describes a buffer we were not given). Use the packed stride.
    effectiveStride = packedStride;
  } else {
    return YExtract.fail(
      YFailure.bufferTooSmall,
      'Y plane has ${bytes.length} bytes but needs >=$paddedNeeded '
      '(${width}x$height, rowStride=$rowStride, pixelStride=$pixelStride); '
      'packed would need $packedNeeded',
    );
  }

  final out = Uint8List(width * height);
  for (var row = 0; row < height; row++) {
    final srcRow = row * effectiveStride;
    var dst = row * width;
    for (var col = 0; col < width; col++) {
      out[dst++] = bytes[srcRow + col];
    }
  }
  return YExtract.ok(GrayPlane(width, height, out));
}
