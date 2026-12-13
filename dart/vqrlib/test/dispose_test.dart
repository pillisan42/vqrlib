/// Disposal safety: idempotent dispose, clean throw after dispose.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'helpers.dart';

void main() {
  setUpAll(loadLib);

  group('VqrSender', () {
    test('dispose is idempotent', () {
      final s = VqrSender(utf8.encode('x'));
      s.dispose();
      s.dispose();
      s.dispose();
      expect(s.isDisposed, isTrue);
    });

    test('use after dispose throws VqrDisposedException (no crash)', () {
      final s = VqrSender(utf8.encode('x'));
      s.dispose();
      expect(() => s.frameCount, throwsA(isA<VqrDisposedException>()));
      expect(() => s.wireFrame(0), throwsA(isA<VqrDisposedException>()));
      expect(() => s.renderPng(0), throwsA(isA<VqrDisposedException>()));
      expect(() => s.renderRgba(0), throwsA(isA<VqrDisposedException>()));
      expect(() => s.renderGray(0), throwsA(isA<VqrDisposedException>()));
      expect(() => s.gifBytes(), throwsA(isA<VqrDisposedException>()));
      expect(() => s.wirePayloadLen, throwsA(isA<VqrDisposedException>()));
      expect(() => s.loopDuration, throwsA(isA<VqrDisposedException>()));
    });

    test('empty payload throws before any native handle is created', () {
      expect(() => VqrSender(const <int>[]), throwsA(isA<VqrException>()));
    });

    test('out-of-range frame index throws RangeError', () {
      final s = VqrSender(utf8.encode('range check'),
          config: const EncodeConfig(chunkLen: 8));
      final n = s.frameCount;
      expect(() => s.wireFrame(n), throwsRangeError);
      expect(() => s.renderPng(-1), throwsRangeError);
      s.dispose();
    });
  });

  group('VqrReceiver', () {
    test('dispose is idempotent', () {
      final rx = VqrReceiver();
      rx.dispose();
      rx.dispose();
      expect(rx.isDisposed, isTrue);
    });

    test('use after dispose throws VqrDisposedException (no crash)', () {
      final rx = VqrReceiver();
      rx.dispose();
      expect(() => rx.pushWire([1, 2, 3]),
          throwsA(isA<VqrDisposedException>()));
      expect(() => rx.pushGray(8, 8, Uint8List(64)),
          throwsA(isA<VqrDisposedException>()));
      expect(() => rx.pushRgba(8, 8, Uint8List(256)),
          throwsA(isA<VqrDisposedException>()));
      expect(() => rx.pushPng(Uint8List(8)),
          throwsA(isA<VqrDisposedException>()));
      expect(() => rx.progress, throwsA(isA<VqrDisposedException>()));
      expect(() => rx.takeData(), throwsA(isA<VqrDisposedException>()));
      expect(() => rx.reset(), throwsA(isA<VqrDisposedException>()));
    });
  });

  group('VqrCapture', () {
    test('dispose is idempotent', () {
      final dir = tempDir('capdisp');
      final f = File('${dir.path}/t.gif')
        ..writeAsBytesSync(
            VqrLib.encodeGif(utf8.encode('a'), config: const EncodeConfig()));
      final cap = VqrCapture.file(f.path);
      cap.dispose();
      cap.dispose();
      expect(cap.isDisposed, isTrue);
      dir.deleteSync(recursive: true);
    });

    test('use after dispose throws VqrDisposedException (no crash)', () {
      final dir = tempDir('capdisp2');
      final f = File('${dir.path}/t.gif')
        ..writeAsBytesSync(
            VqrLib.encodeGif(utf8.encode('a'), config: const EncodeConfig()));
      final cap = VqrCapture.file(f.path);
      cap.dispose();
      expect(() => cap.nextGray(), throwsA(isA<VqrDisposedException>()));
      expect(() => cap.description, throwsA(isA<VqrDisposedException>()));
      dir.deleteSync(recursive: true);
    });
  });
}
