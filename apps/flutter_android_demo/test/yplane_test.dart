import 'dart:typed_data';

import 'package:flutter_android_demo/yplane.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a synthetic Y plane where pixel (row, col) == (row * 10 + col)
/// (mod 256 — it is a byte buffer) and every padding byte is set to 0xAA so
/// any shearing / bulk-copy bug is immediately visible.
Uint8List makePaddedYBuffer({
  required int width,
  required int height,
  required int rowStride,
}) {
  final buf = Uint8List(height * rowStride);
  for (var i = 0; i < buf.length; i++) {
    buf[i] = 0xAA; // padding sentinel
  }
  for (var row = 0; row < height; row++) {
    for (var col = 0; col < width; col++) {
      buf[row * rowStride + col] = (row * 10 + col) % 256;
    }
  }
  return buf;
}

void main() {
  group('extractYPlane', () {
    test('rowStride == width: identity copy', () {
      final (w, h) = (4, 3);
      final buf = makePaddedYBuffer(width: w, height: h, rowStride: w);
      final out = extractYPlane(
          bytes: buf, width: w, height: h, rowStride: w, pixelStride: 1);
      expect(out.length, w * h);
      for (var row = 0; row < h; row++) {
        for (var col = 0; col < w; col++) {
          expect(out[row * w + col], row * 10 + col);
        }
      }
    });

    test('rowStride > width: padding must be stripped, no row shear', () {
      // The classic camera case: e.g. a 640px-wide frame with a 720-byte
      // (or 1088-byte) row stride. Use a big gap to make any bug obvious.
      const w = 5;
      const h = 4;
      const rowStride = 13; // > width, not even a multiple of it
      final buf = makePaddedYBuffer(width: w, height: h, rowStride: rowStride);
      final out = extractYPlane(
          bytes: buf, width: w, height: h, rowStride: rowStride, pixelStride: 1);
      expect(out.length, w * h);
      for (var row = 0; row < h; row++) {
        for (var col = 0; col < w; col++) {
          final got = out[row * w + col];
          // A bulk copy of plane.bytes would yield the 0xAA padding sentinel
          // or a shifted pixel here.
          expect(got, row * 10 + col,
              reason: 'pixel ($row,$col) sheared or hit padding');
        }
      }
    });

    test('pixelStride > 1 (planar U/V style layout)', () {
      const w = 3;
      const h = 2;
      final rowStride = w * 2 + 4; // stride in BYTES, with padding on top
      final buf = Uint8List(h * rowStride);
      buf.fillRange(0, buf.length, 0xFF);
      for (var row = 0; row < h; row++) {
        for (var col = 0; col < w; col++) {
          buf[row * rowStride + col * 2] = row * 10 + col; // even bytes
        }
      }
      final out = extractYPlane(
          bytes: buf, width: w, height: h, rowStride: rowStride, pixelStride: 2);
      for (var row = 0; row < h; row++) {
        for (var col = 0; col < w; col++) {
          expect(out[row * w + col], row * 10 + col);
        }
      }
    });

    test('realistic camera shape: 640x480 with 1088-byte stride', () {
      // Android YUV_420_888 commonly pads a 640-wide row to 1088 bytes.
      const w = 640;
      const h = 480;
      const rowStride = 1088;
      final buf = makePaddedYBuffer(width: w, height: h, rowStride: rowStride);
      final out = extractYPlane(
          bytes: buf, width: w, height: h, rowStride: rowStride, pixelStride: 1);
      expect(out.length, w * h);
      // Spot-check the last pixel of every 64th row (where shear would show).
      for (var row = 0; row < h; row += 64) {
        expect(out[row * w + w - 1], (row * 10 + (w - 1)) % 256);
      }
    });

    test('extractYPlaneAs returns a valid GrayPlane', () {
      final (w, h, rowStride) = (4, 3, 8);
      final buf = makePaddedYBuffer(width: w, height: h, rowStride: rowStride);
      final plane = extractYPlaneAs(
          bytes: buf, width: w, height: h, rowStride: rowStride, pixelStride: 1);
      expect(plane.width, w);
      expect(plane.height, h);
      expect(plane.valid, isTrue);
    });

    test('rejects invalid strides', () {
      final buf = Uint8List(16);
      expect(
        () => extractYPlane(
            bytes: buf, width: 4, height: 4, rowStride: -1, pixelStride: 1),
        throwsArgumentError,
      );
      expect(
        () => extractYPlane(
            bytes: buf, width: 4, height: 4, rowStride: 4, pixelStride: 0),
        throwsArgumentError,
      );
    });
  });
  // --- robust extraction (see extractYPlaneSafe) ---
  group('extractYPlaneSafe', () {
    // Build a plane where pixel value = row*16 + col, so any shear is obvious.
    Uint8List paddedPlane(int w, int h, int stride) {
      final b = Uint8List(stride * h);
      for (var r = 0; r < h; r++) {
        for (var c = 0; c < w; c++) {
          b[r * stride + c] = (r * 16 + c) & 0xFF;
        }
        // leave stride padding as 0 to prove we skip it
      }
      return b;
    }

    Uint8List packed(int w, int h) {
      final b = Uint8List(w * h);
      for (var r = 0; r < h; r++) {
        for (var c = 0; c < w; c++) {
          b[r * w + c] = (r * 16 + c) & 0xFF;
        }
      }
      return b;
    }

    bool matches(Uint8List out, int w, int h) {
      for (var r = 0; r < h; r++) {
        for (var c = 0; c < w; c++) {
          if (out[r * w + c] != ((r * 16 + c) & 0xFF)) return false;
        }
      }
      return true;
    }

    test('layout A: padded buffer honours the reported rowStride', () {
      const w = 64, h = 48, stride = 96; // 32 bytes of padding per row
      final r = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: paddedPlane(w, h, stride),
        width: w,
        height: h,
        rowStride: stride,
        pixelStride: 1,
      );
      expect(r.ok, isTrue, reason: r.detail ?? '');
      expect(matches(r.plane!.bytes, w, h), isTrue,
          reason: 'rows must not be sheared by the padding');
    });

    // THE REGRESSION THIS FIX IS ABOUT.
    test('layout B: trimmed buffer with an over-reported rowStride still extracts',
        () {
      const w = 64, h = 48, reportedStride = 96;
      // Buffer is already packed to w*h, but the plugin still reports stride 96.
      // The old guard required (h-1)*96 + 64 = 4672 bytes and we only have 3072,
      // so every frame was silently dropped and nothing ever decoded.
      final r = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: packed(w, h),
        width: w,
        height: h,
        rowStride: reportedStride,
        pixelStride: 1,
      );
      expect(r.ok, isTrue, reason: r.detail ?? '');
      expect(r.plane!.bytes.length, w * h);
      expect(matches(r.plane!.bytes, w, h), isTrue,
          reason: 'packed layout must map 1:1 with no shear');
    });

    test('realistic camera frame: 640x480 with 1088-byte stride, trimmed variant',
        () {
      const w = 640, h = 480, stride = 1088;
      final a = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: paddedPlane(w, h, stride),
        width: w,
        height: h,
        rowStride: stride,
        pixelStride: 1,
      );
      expect(a.ok, isTrue, reason: a.detail ?? '');
      expect(matches(a.plane!.bytes, w, h), isTrue);

      final b = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: packed(w, h),
        width: w,
        height: h,
        rowStride: stride,
        pixelStride: 1,
      );
      expect(b.ok, isTrue, reason: b.detail ?? '');
      expect(matches(b.plane!.bytes, w, h), isTrue);
    });

    test('non-yuv420 reports wrongFormat instead of silently dropping', () {
      final r = extractYPlaneSafe(
        formatGroup: 'jpeg',
        bytes: packed(8, 8),
        width: 8,
        height: 8,
        rowStride: 8,
        pixelStride: 1,
      );
      expect(r.ok, isFalse);
      expect(r.failure, YFailure.wrongFormat);
      expect(r.detail, isNotNull);
    });

    test('genuinely short buffer reports bufferTooSmall with the real numbers', () {
      final r = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: Uint8List(100),
        width: 64,
        height: 48,
        rowStride: 96,
        pixelStride: 1,
      );
      expect(r.ok, isFalse);
      expect(r.failure, YFailure.bufferTooSmall);
      expect(r.detail, contains('100'));
    });

    test('Y plane with bytesPerPixel != 1 is reported, not guessed', () {
      final r = extractYPlaneSafe(
        formatGroup: 'yuv420',
        bytes: packed(8, 8),
        width: 8,
        height: 8,
        rowStride: 8,
        pixelStride: 2,
      );
      expect(r.ok, isFalse);
      expect(r.failure, YFailure.unsupportedPixelStride);
    });
  });

}
