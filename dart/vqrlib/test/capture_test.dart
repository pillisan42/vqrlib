/// Tests for the capture sources (file-backed, plus camera enumeration).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'helpers.dart';

void main() {
  late Directory tmp;
  late File gif;
  final text = 'capture-from-file round trip 1234567890';
  late List<int> payload;

  setUpAll(() {
    loadLib();
    payload = utf8.encode(text);
    tmp = tempDir('cap');
    gif = File('${tmp.path}/transfer.gif')
      ..writeAsBytesSync(VqrLib.encodeGif(payload,
          config: const EncodeConfig(chunkLen: 40, fps: 10, scale: 6)));
  });

  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('file capture yields frames and completes a transfer', () {
    final cap = VqrCapture.file(gif.path);
    expect(cap.kind, CaptureKind.file);
    expect(cap.description, isNotEmpty);

    final rx = VqrReceiver(scheme: Scheme.fast);
    var frames = 0;
    var nulls = 0;
    while (frames < 500 && nulls < 30) {
      final frame = cap.nextGray();
      if (frame == null) {
        // "Nothing new right now" — the normal polling answer. The file source
        // paces frames at the encoded fps, so back off a little between polls.
        nulls++;
        sleep(const Duration(milliseconds: 20));
        continue;
      }
      nulls = 0;
      frames++;
      expect(frame.bytes.length, frame.width * frame.height);
      rx.pushGray(frame.width, frame.height, frame.bytes);
      if (rx.isComplete) break;
    }
    expect(frames, greaterThan(0), reason: 'file source produced no frames');
    expect(rx.isComplete, isTrue, reason: 'transfer did not complete');
    expect(utf8.decode(rx.takeData()!), text);

    cap.dispose();
    rx.dispose();
  });

  test('VqrCapture.open(CaptureKind.file) works via the enum too', () {
    final cap = VqrCapture.open(CaptureKind.file, arg: gif.path);
    final frame = cap.nextGray();
    expect(frame, isNotNull);
    cap.dispose();
  });

  test('opening a missing file throws VqrException', () {
    expect(
      () => VqrCapture.file('${tmp.path}/does-not-exist.gif'),
      throwsA(isA<VqrException>()),
    );
  });

  test('listCameras returns a list without throwing', () {
    final cams = VqrCapture.listCameras();
    expect(cams, isA<List<String>>());
    print('webcams: $cams');
  });

  test('clipboard source opens (or throws cleanly if unavailable)', () {
    try {
      final cap = VqrCapture.clipboard();
      expect(cap.description, isNotEmpty);
      // A single poll must not crash; null is a valid answer.
      cap.nextGray();
      cap.dispose();
    } on VqrException catch (e) {
      print('clipboard unavailable: ${e.nativeMessage ?? e.message}');
    }
  });
}
