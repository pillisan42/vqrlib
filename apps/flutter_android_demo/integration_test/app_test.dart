import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Flutter 3.50 deprecates flutter/material.dart in favour of
// package:material_ui (which the desktop demo already uses). Migrating this
// app's widget layer is a separate change; until then the deprecation is
// silenced per-import so `flutter analyze` stays clean.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'package:flutter_android_demo/main.dart';
import 'package:flutter_android_demo/yplane.dart';

/// On-device (emulator) verification of the vqrlib Flutter demo:
///  1. libvqrlib_ffi.so loads from the APK's jniLibs via dart:ffi.
///  2. VqrSender renders distinct frames (the animation is real).
///  3. A full pushGray round-trip on-device (same API the camera path uses).
///  4. The non-camera fallback: encodeGif -> file -> decodeGifFile.
///  5. UI: Send mode animates; Receive mode starts the camera and scans frames.
void main() {
  // Running under `flutter test integration_test/...` installs the
  // IntegrationTestWidgetsFlutterBinding automatically.

  test('native lib loads from APK jniLibs', () {
    final lib = VqrLib.instance;
    expect(lib.version, isNot('unknown'));
    debugPrint('SELFTEST native: $lib');
    // The Android build has capture compiled out by design.
    debugPrint('SELFTEST captureCompiledIn: ${lib.captureCompiledIn}');
  });

  test('sender renders distinct frames (animation data)', () {
    final sender = VqrSender(utf8.encode('on-device animation check'),
        config: const EncodeConfig(chunkLen: 40, fps: 12));
    expect(sender.frameCount, greaterThan(1));
    final f0 = sender.renderPng(0);
    var allSame = true;
    for (var i = 1; i < sender.frameCount; i++) {
      if (!listEquals(f0, sender.renderPng(i))) {
        allSame = false;
        break;
      }
    }
    expect(allSame, isFalse, reason: 'frames must differ for an animation');
    debugPrint(
        'SELFTEST sender: ${sender.frameCount} frames, loop ${sender.loopDuration.inMilliseconds} ms');
    sender.dispose();
  });

  test('pushGray round-trip on device (camera-path API)', () {
    const message = 'round trip through pushGray on the emulator';
    final sender = VqrSender(utf8.encode(message),
        config: const EncodeConfig(chunkLen: 40, scheme: Scheme.fast));
    final rx = VqrReceiver(scheme: Scheme.fast);

    // Feed grayscale frames exactly like the camera path does.
    PushResult result = PushResult.skipped;
    var pushed = 0;
    for (var i = 0; i < sender.frameCount * 3 && !rx.isComplete; i++) {
      final g = sender.renderGray(i % sender.frameCount);
      result = rx.pushGray(g.width, g.height, g.bytes);
      pushed++;
    }
    expect(result, PushResult.complete);
    expect(utf8.decode(rx.takeData()!), message);
    debugPrint('SELFTEST pushGray: complete after $pushed frames');

    // Also prove the Y-plane extractor round-trips a padded buffer on device.
    final w = 16, h = 8, stride = 24;
    final buf = Uint8List(h * stride);
    buf.fillRange(0, buf.length, 0xAA);
    for (var r = 0; r < h; r++) {
      for (var c = 0; c < w; c++) {
        buf[r * stride + c] = (r * 16 + c) % 256;
      }
    }
    final y = extractYPlane(
        bytes: buf, width: w, height: h, rowStride: stride, pixelStride: 1);
    expect(y.length, w * h);
    for (var r = 0; r < h; r++) {
      for (var c = 0; c < w; c++) {
        expect(y[r * w + c], (r * 16 + c) % 256);
      }
    }

    sender.dispose();
    rx.dispose();
  });

  test('GIF file fallback: encodeGif -> file -> decodeGifFile', () async {
    const message = 'file-fallback decode on the emulator';
    final gif = VqrLib.encodeGif(utf8.encode(message),
        config: const EncodeConfig(chunkLen: 40, fps: 10));
    final dir = Directory.systemTemp.createTempSync('vqrdemo_');
    final file = File('${dir.path}/t.gif')..writeAsBytesSync(gif);
    try {
      final payload = VqrLib.decodeGifFile(file.path, scheme: Scheme.fast);
      expect(utf8.decode(payload), message);
      debugPrint('SELFTEST gif fallback: OK (${payload.length} bytes)');
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  testWidgets('Send UI animates frames', (t) async {
    await t.pumpWidget(const VqrDemoApp());
    await t.pumpAndSettle();

    // Start the default send session.
    await t.tap(find.text('Start'));
    await t.pumpAndSettle();

    String? frameText() {
      final m = find.textContaining(RegExp(r'^Frame \d+ / \d+$')).evaluate();
      return m.isEmpty ? null : (m.single.widget as Text).data;
    }

    final first = frameText();
    expect(first, isNotNull);
    debugPrint('SELFTEST send UI frame at t0: $first');

    // At 12 fps the frame index must advance; a headless emulator can stall,
    // so poll for up to ~20 s of real time.
    String? last;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await t.pump();
      last = frameText();
      if (i % 4 == 3) debugPrint('SELFTEST send UI sample ${i * 500}ms: $last');
      if (last != null && last != first) break;
    }
    debugPrint('SELFTEST send UI frame later: $last');
    expect(last, isNotNull);
    expect(last == first, isFalse, reason: 'frame counter should have advanced');

    await t.tap(find.text('Stop'));
    await t.pumpAndSettle();
    expect(find.textContaining(RegExp(r'^Frame \d+ / \d+$')), findsNothing);
  }, skip: false);

  testWidgets('Receive UI starts camera and scans frames', (t) async {
    await t.pumpWidget(const VqrDemoApp());
    await t.pumpAndSettle();

    await t.tap(find.text('Receive'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Start camera'));
    await t.pumpAndSettle();
    await t.tap(find.text('Start camera'));

    // Emulator camera init (first CameraX warmup) can take >10 s; poll for
    // up to 30 s until frames start being scanned.
    List<String> scanned = const [];
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      await t.pump();
      scanned = find
          .textContaining(RegExp(r'frames scanned: \d+'))
          .evaluate()
          .map((e) => (e.widget as Text).data!)
          .toList();
      final n = int.tryParse(scanned.firstOrNull?.split(': ').last ?? '0') ?? 0;
      if (n > 0) break;
    }
    await t.pumpAndSettle();

    final allTexts = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().toList();
    debugPrint('SELFTEST receive UI all texts: $allTexts');

    debugPrint('SELFTEST receive UI: $scanned');
    if (scanned.isEmpty) {
      // Camera may be unavailable on this emulator; report, don't fake it.
      final status = find
          .textContaining(RegExp(r'Camera|permission'))
          .evaluate()
          .map((e) => (e.widget as Text).data!)
          .toList();
      debugPrint('SELFTEST receive UI: no frame counter; status texts: $status');
      fail('camera produced no frames: $status');
    }
    final n = int.parse(scanned.first.split(': ').last);
    expect(n, greaterThan(0));

    if (find.text('Stop camera').evaluate().isNotEmpty) {
      await t.ensureVisible(find.text('Stop camera'));
      await t.tap(find.text('Stop camera'));
      await t.pumpAndSettle();
    }
  });
}

bool listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
