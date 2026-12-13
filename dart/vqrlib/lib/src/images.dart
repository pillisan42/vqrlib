/// Plain Dart image value types used by the sender renderers and the capture
/// sources.
library;

import 'dart:typed_data';

/// An 8-bit grayscale image (one byte per pixel, row-major, no padding).
///
/// This is the format every `vqr_receiver_push_gray` / `vqr_capture_next_gray`
/// call works with.
class GrayFrame {
  /// Wraps grayscale pixel data.
  const GrayFrame(this.width, this.height, this.bytes);

  /// Width in pixels.
  final int width;

  /// Height in pixels.
  final int height;

  /// `width * height` bytes, row-major, top-left origin.
  final Uint8List bytes;

  /// Number of bytes per pixel (always 1).
  static const int bytesPerPixel = 1;

  /// A defensive copy of this frame.
  GrayFrame copy() => GrayFrame(width, height, Uint8List.fromList(bytes));

  @override
  String toString() => 'GrayFrame(${width}x$height, ${bytes.length} bytes)';
}

/// An RGBA8888 image (4 bytes per pixel, row-major, no padding).
class RgbaImage {
  /// Wraps RGBA8888 pixel data.
  const RgbaImage(this.width, this.height, this.bytes);

  /// Width in pixels.
  final int width;

  /// Height in pixels.
  final int height;

  /// `width * height * 4` bytes, R,G,B,A per pixel, row-major.
  final Uint8List bytes;

  /// Number of bytes per pixel (always 4).
  static const int bytesPerPixel = 4;

  /// A defensive copy of this image.
  RgbaImage copy() => RgbaImage(width, height, Uint8List.fromList(bytes));

  /// Converts to an 8-bit [GrayFrame] using Rec. 709 luma weights.
  GrayFrame toGray() {
    final out = Uint8List(width * height);
    for (var i = 0, j = 0; i < out.length; i++, j += 4) {
      final r = bytes[j], g = bytes[j + 1], b = bytes[j + 2];
      out[i] = (0.2126 * r + 0.7152 * g + 0.0722 * b).round();
    }
    return GrayFrame(width, height, out);
  }

  @override
  String toString() => 'RgbaImage(${width}x$height, ${bytes.length} bytes)';
}
