/// Real round-trip tests against the built Rust cdylib.
///
/// These exercise the actual native library (no mocks): payload -> sender ->
/// QR/wire frames -> receiver -> payload.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:test/test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'helpers.dart';

void main() {
  setUpAll(() {
    final lib = loadLib();
    print('native library: ${lib.libraryPath}');
    print('native version: ${lib.version}');
    print('capture compiled in: ${lib.captureCompiledIn}');
  });

  group('library', () {
    test('reports a version', () {
      expect(loadLib().version, isNotEmpty);
    });

    test('scheme names come from the native library', () {
      final ffi = loadLib().ffi;
      expect(ffi.vqr_scheme_name(0).cast<Utf8>().toDartString(), 'fast');
      expect(ffi.vqr_scheme_name(1).cast<Utf8>().toDartString(), 'compat');
    });

    test('encode-config defaults come from the native library', () {
      final cfg = withEncodeConfigStruct((p) {
        loadLib().ffi.vqr_encode_config_default(p);
        return EncodeConfig.fromNativeStruct(p.ref);
      });
      expect(cfg.chunkLen, greaterThan(0));
      expect(cfg.fps, greaterThan(0));
      expect(cfg.scale, greaterThan(0));
      expect(cfg.quietZone, greaterThanOrEqualTo(0));
    });
  });

  group('wire round trip', () {
    test('string payload -> sender -> pushWire -> identical payload', () {
      final text = 'Hello vqrlib! The quick brown fox jumps over the lazy dog. '
          '0123456789 éüáö 日本語テスト';
      final payload = utf8.encode(text);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 48, fps: 12));

      expect(sender.payloadLen, payload.length);
      expect(sender.frameCount, greaterThan(0));
      expect(sender.loopDuration.inMilliseconds, greaterThan(0));

      final rx = VqrReceiver(scheme: Scheme.fast);
      PushResult last = PushResult.skipped;
      for (final frame in sender.wireFrames) {
        last = rx.pushWire(frame);
      }
      expect(last, PushResult.complete);
      expect(rx.isComplete, isTrue);
      expect(rx.progress, 1.0);

      final out = rx.takeData();
      expect(out, isNotNull);
      expect(utf8.decode(out!), text);

      sender.dispose();
      rx.dispose();
    });

    test('binary payload round trips byte-for-byte', () {
      final payload = pseudoPayload(2048);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 96, redundancy: 0.8));
      final rx = VqrReceiver();
      for (final f in sender.wireFrames) {
        rx.pushWire(f);
      }
      expect(rx.takeData(), equals(payload));
      sender.dispose();
      rx.dispose();
    });

    test('duplicate wire frames do not break reassembly', () {
      final payload = utf8.encode('duplicate frames should be harmless');
      final sender = VqrSender(payload, config: const EncodeConfig(chunkLen: 16));
      final rx = VqrReceiver();
      for (final f in sender.wireFrames) {
        rx.pushWire(f);
        rx.pushWire(f); // push twice
      }
      expect(utf8.decode(rx.takeData()!), 'duplicate frames should be harmless');
      sender.dispose();
      rx.dispose();
    });

    test('Scheme.compat round trip', () {
      final text = 'compat scheme: txqr (Go) compatible wire format';
      final payload = utf8.encode(text);
      final sender = VqrSender(payload,
          config: const EncodeConfig(
              scheme: Scheme.compat, chunkLen: 40, ecLevel: EcLevel.medium));
      final rx = VqrReceiver(scheme: Scheme.compat);
      PushResult last = PushResult.skipped;
      for (final f in sender.wireFrames) {
        last = rx.pushWire(f);
      }
      expect(last, PushResult.complete);
      expect(utf8.decode(rx.takeData()!), text);
      sender.dispose();
      rx.dispose();
    });

    test('compat frames are NOT accepted by a fast receiver', () {
      final sender = VqrSender(utf8.encode('cross-scheme must not complete'),
          config: const EncodeConfig(scheme: Scheme.compat, chunkLen: 40));
      final rx = VqrReceiver(scheme: Scheme.fast);
      var threw = false;
      try {
        for (final f in sender.wireFrames) {
          rx.pushWire(f);
        }
      } on VqrException catch (_) {
        // The native core rejects foreign wire bytes with a CRC error; that is
        // surfaced as a VqrException (PushResult.error) rather than silently.
        threw = true;
      }
      expect(rx.isComplete, isFalse);
      expect(threw || rx.missedFrames > 0 || rx.foreignFrames > 0, isTrue);
      sender.dispose();
      rx.dispose();
    });
  });

  group('image round trips', () {
    test('renderPng -> pushPng round trip', () {
      final payload = utf8.encode('PNG render -> PNG scan round trip');
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 40, scale: 8));
      final rx = VqrReceiver();
      PushResult last = PushResult.skipped;
      for (var i = 0; i < sender.frameCount; i++) {
        final png = sender.renderPng(i);
        expect(png.sublist(1, 4), equals([0x50, 0x4E, 0x47])); // "PNG"
        last = rx.pushPng(png);
      }
      expect(last, PushResult.complete);
      expect(utf8.decode(rx.takeData()!), 'PNG render -> PNG scan round trip');
      sender.dispose();
      rx.dispose();
    });

    test('renderRgba -> pushRgba round trip', () {
      final payload = utf8.encode('RGBA render -> RGBA scan round trip');
      final sender = VqrSender(payload, config: const EncodeConfig(chunkLen: 40));
      final rx = VqrReceiver();
      PushResult last = PushResult.skipped;
      for (var i = 0; i < sender.frameCount; i++) {
        final img = sender.renderRgba(i);
        expect(img.bytes.length, img.width * img.height * 4);
        last = rx.pushRgba(img.width, img.height, img.bytes);
      }
      expect(last, PushResult.complete);
      expect(utf8.decode(rx.takeData()!), 'RGBA render -> RGBA scan round trip');
      sender.dispose();
      rx.dispose();
    });

    test('renderGray -> pushGray round trip', () {
      final payload = utf8.encode('grayscale render -> grayscale scan');
      final sender = VqrSender(payload, config: const EncodeConfig(chunkLen: 40));
      final rx = VqrReceiver();
      PushResult last = PushResult.skipped;
      for (var i = 0; i < sender.frameCount; i++) {
        final img = sender.renderGray(i);
        expect(img.bytes.length, img.width * img.height);
        last = rx.pushGray(img.width, img.height, img.bytes);
      }
      expect(last, PushResult.complete);
      expect(utf8.decode(rx.takeData()!), 'grayscale render -> grayscale scan');
      sender.dispose();
      rx.dispose();
    });

    test('a frame with no QR code is SKIPPED, not an error', () {
      final rx = VqrReceiver();
      final blank = Uint8List(64 * 64)..fillRange(0, 64 * 64, 255);
      expect(rx.pushGray(64, 64, blank), PushResult.skipped);
      expect(rx.missedFrames, greaterThanOrEqualTo(1));
      rx.dispose();
    });

    // Stacks two rendered grayscale codes side by side (white separator),
    // mimicking a multi-channel sender screen.
    Uint8List hstackGray(List<GrayFrame> imgs, int gap) {
      final w = imgs.fold(0, (s, i) => s + i.width) + gap * (imgs.length - 1);
      final h = imgs.map((i) => i.height).reduce((a, b) => a > b ? a : b);
      final out = Uint8List(w * h)..fillRange(0, w * h, 255);
      var x0 = 0;
      for (final img in imgs) {
        for (var y = 0; y < img.height; y++) {
          final dst = y * w + x0;
          final src = y * img.width;
          out.setRange(dst, dst + img.width, img.bytes, src);
        }
        x0 += img.width + gap;
      }
      return out;
    }

    test('pushGrayMulti ingests two QR codes stacked in one frame', () {
      final payload = List<int>.generate(20000, (i) => i * 7 % 251);
      final sender =
          VqrSender(payload, config: const EncodeConfig(chunkLen: 80));
      final fc = sender.frameCount;
      expect(fc, greaterThanOrEqualTo(4));
      final a = sender.renderGray(0);
      final b = sender.renderGray(fc ~/ 2);
      final combined = hstackGray([a, b], 24);
      final w = a.width + 24 + b.width;
      final h = a.height > b.height ? a.height : b.height;

      final rx = VqrReceiver();
      final result = rx.pushGrayMulti(w, h, combined, 2);
      expect(result, isNot(PushResult.skipped));
      expect(rx.receivedChunks, 2,
          reason: 'a single push must ingest BOTH codes in the frame');
      rx.dispose();
      sender.dispose();
    });

    test('chunkLen is learned from the first ingested frame', () {
      final sender =
          VqrSender(utf8.encode('chunk size learning'), config: const EncodeConfig(chunkLen: 64));
      final rx = VqrReceiver();
      expect(rx.chunkLen, 0, reason: 'unknown before any frame');
      rx.pushWire(sender.wireFrames.first);
      expect(rx.chunkLen, 64);
      rx.dispose();
      sender.dispose();
    });

    test('pushGrayMulti with maxCodes=1 ingests only one code', () {
      final payload = List<int>.generate(20000, (i) => i * 3 % 251);
      final sender =
          VqrSender(payload, config: const EncodeConfig(chunkLen: 80));
      final fc = sender.frameCount;
      final a = sender.renderGray(0);
      final b = sender.renderGray(fc ~/ 2);
      final combined = hstackGray([a, b], 24);
      final w = a.width + 24 + b.width;
      final h = a.height > b.height ? a.height : b.height;

      final rx = VqrReceiver();
      rx.pushGrayMulti(w, h, combined, 1);
      expect(rx.receivedChunks, 1);
      rx.dispose();
      sender.dispose();
    });
  });

  group('frame loss tolerance', () {
    test('skipping frames still completes with high redundancy', () {
      final payload = pseudoPayload(600);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 40, redundancy: 3.0));
      final total = sender.frameCount;
      expect(total, greaterThan(20));

      final rx = VqrReceiver();
      var pushed = 0;
      for (var i = 0; i < total; i++) {
        if (i % 4 == 3) continue; // drop 25% of the frames
        rx.pushWire(sender.wireFrame(i));
        pushed++;
      }
      expect(rx.isComplete, isTrue,
          reason: 'completed from $pushed/$total frames');
      expect(rx.takeData(), equals(payload));
      sender.dispose();
      rx.dispose();
    });

    test('out-of-order frames still complete', () {
      final payload = pseudoPayload(400, 42);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 40, redundancy: 2.0));
      final frames = sender.wireFrames.reversed.toList(); // reverse order
      final rx = VqrReceiver();
      for (final f in frames) {
        rx.pushWire(f);
      }
      expect(rx.isComplete, isTrue);
      expect(rx.takeData(), equals(payload));
      sender.dispose();
      rx.dispose();
    });
  });

  group('gif one-shot', () {
    test('VqrLib.encodeGif -> file -> VqrLib.decodeGifFile', () {
      final text = 'one-shot GIF encode/decode round trip ✓';
      final payload = utf8.encode(text);
      final gif = VqrLib.encodeGif(payload,
          config: const EncodeConfig(chunkLen: 40, fps: 10, scale: 6));
      expect(gif, isNotEmpty);
      // GIF magic
      expect(latin1.decode(gif.sublist(0, 3)), 'GIF');

      final dir = tempDir('gif');
      final file = File('${dir.path}/transfer.gif')..writeAsBytesSync(gif);
      final out = VqrLib.decodeGifFile(file.path, scheme: Scheme.fast);
      expect(utf8.decode(out), text);
      dir.deleteSync(recursive: true);
    });

    test('decodeGifFile throws for a file with no transfer', () {
      final dir = tempDir('gifbad');
      final file = File('${dir.path}/blank.gif')
        ..writeAsBytesSync(VqrLib.encodeGif(utf8.encode('x'),
            config: const EncodeConfig(chunkLen: 40)));
      expect(
          () => VqrLib.decodeGifFile(file.path, scheme: Scheme.compat),
          throwsA(isA<VqrException>()));
      dir.deleteSync(recursive: true);
    });

    test('encodeGif rejects an empty payload', () {
      expect(() => VqrLib.encodeGif(const <int>[]),
          throwsA(isA<VqrException>()));
    });
  });

  group('receiver state', () {
    test('progress and chunk counters advance', () {
      final payload = pseudoPayload(400);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 40, redundancy: 1.0));
      final rx = VqrReceiver();
      expect(rx.progress, 0.0);
      expect(rx.takeData(), isNull); // not complete yet -> null, not a throw

      var pushed = 0;
      for (final f in sender.wireFrames) {
        rx.pushWire(f);
        pushed++;
        if (rx.isComplete) break;
      }
      expect(pushed, greaterThan(0));
      expect(rx.totalChunks, greaterThan(0));
      expect(rx.receivedChunks, greaterThan(0));
      expect(rx.progress, closeTo(1.0, 0.001));

      // reset clears everything for a new transfer.
      rx.reset();
      expect(rx.isComplete, isFalse);
      expect(rx.takeData(), isNull);
      sender.dispose();
      rx.dispose();
    });
  });

  group('vqrlib envelope (brotli + filename)', () {
    VqrReceiver pushAll(VqrSender sender) {
      final rx = VqrReceiver(scheme: Scheme.fast);
      for (final frame in sender.wireFrames) {
        if (rx.pushWire(frame) == PushResult.complete) break;
      }
      return rx;
    }

    test('brotli compresses and receiver gets payload + filename', () {
      // Highly compressible payload.
      final payload = List<int>.filled(4096, 0x41);
      final sender = VqrSender(payload,
          config: const EncodeConfig(
              chunkLen: 48, brotli: true, filename: 'quarterly report.txt'));
      expect(sender.wirePayloadLen, lessThan(sender.payloadLen),
          reason: 'brotli should shrink a run of identical bytes');

      final rx = pushAll(sender);
      expect(rx.isComplete, isTrue);
      expect(rx.takeData(), payload);
      expect(rx.filename, 'quarterly report.txt');

      sender.dispose();
      rx.dispose();
    });

    test('filename without compression round trips', () {
      final payload = utf8.encode('plain bytes, named file');
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 48, filename: 'notes.md'));
      final rx = pushAll(sender);
      expect(rx.isComplete, isTrue);
      expect(rx.takeData(), payload);
      expect(rx.filename, 'notes.md');
      sender.dispose();
      rx.dispose();
    });

    test('unicode filename survives the wire', () {
      final sender = VqrSender(utf8.encode('x'),
          config: const EncodeConfig(chunkLen: 48, filename: '报告_2026.txt'));
      final rx = pushAll(sender);
      expect(rx.filename, '报告_2026.txt');
      sender.dispose();
      rx.dispose();
    });

    test('legacy sender reports no filename', () {
      final sender =
          VqrSender(utf8.encode('legacy'), config: const EncodeConfig(chunkLen: 48));
      final rx = pushAll(sender);
      expect(rx.isComplete, isTrue);
      expect(rx.filename, isNull);
      sender.dispose();
      rx.dispose();
    });

    test('reset clears the filename', () {
      final sender = VqrSender(utf8.encode('x'),
          config: const EncodeConfig(chunkLen: 48, filename: 'a.txt'));
      final rx = pushAll(sender);
      expect(rx.filename, 'a.txt');
      rx.reset();
      expect(rx.filename, isNull);
      sender.dispose();
      rx.dispose();
    });

    test('incompressible payload still round trips with brotli on', () {
      final payload = pseudoPayload(1024);
      final sender = VqrSender(payload,
          config: const EncodeConfig(chunkLen: 48, brotli: true));
      final rx = pushAll(sender);
      expect(rx.isComplete, isTrue);
      expect(rx.takeData(), payload);
      sender.dispose();
      rx.dispose();
    });
  });
}
