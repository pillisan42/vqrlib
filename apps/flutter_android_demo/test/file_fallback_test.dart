import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vqrlib/vqrlib.dart';

/// Verifies the non-camera receive fallback used by ReceivePage._loadGifFile:
/// encode a real animated GIF with VqrLib.encodeGif, then decode it back with
/// VqrLib.decodeGifFile (the one-shot core path that works on Android even
/// though the Rust `capture` feature is compiled out there).
///
/// Runs on the host against the dev-tree native library; the same symbols are
/// in the Android .so.
void main() {
  late Directory tmp;

  setUpAll(() {
    // Loads libvqrlib_ffi (dev-tree DLL/.so via the package resolver).
    VqrLib.instance;
  });

  setUp(() => tmp = Directory.systemTemp.createTempSync('vqrlib_demo_'));

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('native library loads and reports itself', () {
    final lib = VqrLib.instance;
    expect(lib.version, isNotEmpty);
    debugPrint('file_fallback_test: $lib');
  });

  test('GIF round-trip: encodeGif -> file -> decodeGifFile', () {
    const message =
        'vqrlib android demo fallback path — 0123456789 abcdefghijklmnopqrstuvwxyz';
    final payload = utf8.encode(message);

    final gif = VqrLib.encodeGif(payload,
        config: const EncodeConfig(chunkLen: 40, fps: 10));
    expect(gif.length, greaterThan(1024), reason: 'GIF should not be trivial');

    final file = File('${tmp.path}/transfer.gif')..writeAsBytesSync(gif);
    final decoded = VqrLib.decodeGifFile(file.path, scheme: Scheme.fast);

    expect(utf8.decode(decoded), message);
  });

  test('decoded frames feed a receiver via pushWire (wire-level sanity)', () {
    const message = 'hello from the flutter android demo';
    final sender = VqrSender(utf8.encode(message),
        config: const EncodeConfig(chunkLen: 20, scheme: Scheme.fast));
    final rx = VqrReceiver(scheme: Scheme.fast);

    PushResult result = PushResult.skipped;
    for (final frame in sender.wireFrames) {
      result = rx.pushWire(frame);
      if (result == PushResult.complete) break;
    }
    expect(result, PushResult.complete);
    expect(utf8.decode(rx.takeData()!), message);

    sender.dispose();
    rx.dispose();
  });
}
