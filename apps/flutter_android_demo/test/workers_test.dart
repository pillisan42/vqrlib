// Tests for the two worker isolates the Android demo runs its native calls on.
// These exercise the real native library and the real isolate message protocol,
// mirroring apps/flutter_desktop_demo/test/workers_test.dart.
//
// On Android the Rust `capture` feature is compiled out, so the receive side
// is driven by pushing camera-shaped frames (raw, row-padded luma buffers)
// into the worker — exactly what `ReceivePage._onCameraFrame` does.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'package:flutter_android_demo/src/receive_worker.dart';
import 'package:flutter_android_demo/src/send_worker.dart';

const String _message =
    'worker isolate check: animated QR payload 0123456789 ABCDEFGHIJKLMNOP';

void main() {
  test('ReceiveWorker round-trips gray frames pushed across the isolate',
      () async {
    final sender = VqrSender(
      utf8.encode(_message),
      config: const EncodeConfig(
          scheme: Scheme.fast, chunkLen: 40, redundancy: 1.2, fps: 12),
    );

    final worker = ReceiveWorker();
    await worker.ensureStarted();

    final events = <Map<String, Object?>>[];
    final started = Completer<Map<String, Object?>>();
    final completed = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      events.add(e);
      if (e['ev'] == RecvEv.started && !started.isCompleted) {
        started.complete(e);
      } else if (e['ev'] == RecvEv.completed && !completed.isCompleted) {
        completed.complete(e);
      } else if (e['ev'] == RecvEv.error) {
        final m = StateError('worker error: ${e['message']}');
        if (!started.isCompleted) started.completeError(m);
        if (!completed.isCompleted) completed.completeError(m);
      }
    });

    worker.start(scheme: Scheme.fast);
    await started.future.timeout(const Duration(seconds: 15));

    // Push frames the way the camera callback does: raw bytes over the port,
    // the de-padding and the QR decode happen on the worker isolate.
    for (var i = 0; i < sender.frameCount * 4 && !completed.isCompleted; i++) {
      final g = sender.renderGray(i % sender.frameCount);
      worker.pushFrame(
        bytes: g.bytes,
        width: g.width,
        height: g.height,
        formatGroup: 'yuv420',
        rowStride: g.width,
        pixelStride: 1,
      );
    }

    final done = await completed.future.timeout(const Duration(seconds: 60));
    expect(utf8.decode(done['payload']! as Uint8List), _message);
    // The decode ran on the worker isolate, not on the pushing isolate.
    expect(done['decodeIsolate'], 'vqr-receive');
    expect(Isolate.current.debugName, isNot('vqr-receive'));
    expect(
        events.where((e) => e['ev'] == RecvEv.progress),
        isNotEmpty,
        reason: 'no progress events crossed the port');
    expect(done['framesPushed'] as int, greaterThan(0));

    await sub.cancel();
    await worker.dispose();
    sender.dispose();
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('ReceiveWorker de-pads a padded luma plane before decoding', () async {
    // The camera plugin's Y plane has bytesPerRow > width (alignment
    // padding). Push such a buffer and prove the worker's extractYPlane step
    // lines the rows back up — a sheared plane would never decode.
    const pad = 37;
    final sender = VqrSender(
      utf8.encode(_message),
      config: const EncodeConfig(
          scheme: Scheme.fast, chunkLen: 40, redundancy: 1.2, fps: 12),
    );

    final worker = ReceiveWorker();
    await worker.ensureStarted();

    final completed = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == RecvEv.completed && !completed.isCompleted) {
        completed.complete(e);
      } else if (e['ev'] == RecvEv.error && !completed.isCompleted) {
        completed.completeError(StateError('worker error: ${e['message']}'));
      }
    });

    for (var i = 0; i < sender.frameCount * 4 && !completed.isCompleted; i++) {
      final g = sender.renderGray(i % sender.frameCount);
      final stride = g.width + pad;
      final padded = Uint8List(g.height * stride);
      for (var y = 0; y < g.height; y++) {
        // Fill the whole row with garbage first so a stride bug cannot pass
        // by accident.
        padded.fillRange(y * stride, y * stride + stride, 0x5A);
        for (var x = 0; x < g.width; x++) {
          padded[y * stride + x] = g.bytes[y * g.width + x];
        }
      }
      worker.pushFrame(
        bytes: padded,
        width: g.width,
        height: g.height,
        formatGroup: 'yuv420',
        rowStride: stride,
        pixelStride: 1,
      );
    }

    final done = await completed.future.timeout(const Duration(seconds: 60));
    expect(utf8.decode(done['payload']! as Uint8List), _message);
    expect(done['decodeIsolate'], 'vqr-receive');

    await sub.cancel();
    await worker.dispose();
    sender.dispose();
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('ReceiveWorker handles an already-trimmed plane that over-reports stride',
      () async {
    // Layout B: the plugin hands over a packed width*height buffer but still
    // reports bytesPerRow > width. extractYPlaneSafe must fall back to the
    // packed stride instead of dropping every frame.
    final sender = VqrSender(
      utf8.encode(_message),
      config: const EncodeConfig(
          scheme: Scheme.fast, chunkLen: 40, redundancy: 1.2, fps: 12),
    );

    final worker = ReceiveWorker();
    await worker.ensureStarted();

    final completed = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == RecvEv.completed && !completed.isCompleted) {
        completed.complete(e);
      } else if (e['ev'] == RecvEv.error && !completed.isCompleted) {
        completed.completeError(StateError('worker error: ${e['message']}'));
      }
    });

    for (var i = 0; i < sender.frameCount * 4 && !completed.isCompleted; i++) {
      final g = sender.renderGray(i % sender.frameCount);
      worker.pushFrame(
        bytes: g.bytes, // exactly width*height bytes
        width: g.width,
        height: g.height,
        formatGroup: 'yuv420',
        rowStride: g.width + 256, // a lie the camera plugin really tells
        pixelStride: 1,
      );
    }

    final done = await completed.future.timeout(const Duration(seconds: 60));
    expect(utf8.decode(done['payload']! as Uint8List), _message);
    expect(done['decodeIsolate'], 'vqr-receive');

    await sub.cancel();
    await worker.dispose();
    sender.dispose();
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('ReceiveWorker reports a truncated frame as skipped, not as a crash',
      () async {
    final worker = ReceiveWorker();
    await worker.ensureStarted();

    final skipped = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == RecvEv.skipped && !skipped.isCompleted) {
        skipped.complete(e);
      }
    });

    worker.pushFrame(
      bytes: Uint8List(16), // far too small for the declared geometry
      width: 640,
      height: 480,
      formatGroup: 'yuv420',
      rowStride: 1088,
      pixelStride: 1,
    );

    final e = await skipped.future.timeout(const Duration(seconds: 15));
    expect(e['reason'], 'bufferTooSmall');
    expect(e['detail'], contains('needs'));

    // Still alive afterwards.
    expect(worker.isRunning, isTrue);
    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('ReceiveWorker reports a non-yuv420 stream as wrongFormat', () async {
    final worker = ReceiveWorker();
    await worker.ensureStarted();

    final skipped = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == RecvEv.skipped && !skipped.isCompleted) {
        skipped.complete(e);
      }
    });

    worker.pushFrame(
      bytes: Uint8List(64 * 64),
      width: 64,
      height: 64,
      formatGroup: 'rgb565',
      rowStride: 64,
      pixelStride: 1,
    );

    final e = await skipped.future.timeout(const Duration(seconds: 15));
    expect(e['reason'], 'wrongFormat');

    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('SendWorker encodes and pre-renders every PNG off the calling isolate',
      () async {
    final worker = SendWorker();
    await worker.ensureStarted();

    final started = Completer<Map<String, Object?>>();
    final preRendered = Completer<Map<String, Object?>>();
    final batches = <int, List<Uint8List>>{};

    final sub = worker.events.listen((e) {
      void fail() {
        final m = StateError('worker error: ${e['message']}');
        if (!started.isCompleted) started.completeError(m);
        if (!preRendered.isCompleted) preRendered.completeError(m);
      }

      switch (e['ev']) {
        case SendEv.started:
          if (!started.isCompleted) started.complete(e);
          break;
        case SendEv.frames:
          batches[e['startIndex']! as int] = (e['pngs'] as List).cast<Uint8List>();
          break;
        case SendEv.preRendered:
          if (!preRendered.isCompleted) preRendered.complete(e);
          break;
        case SendEv.error:
          fail();
          break;
      }
    });

    worker.start(
      payload: Uint8List.fromList(utf8.encode(_message)),
      config: const EncodeConfig(
          scheme: Scheme.fast, chunkLen: 40, redundancy: 1.2, fps: 25),
    );

    final s = await started.future.timeout(const Duration(seconds: 30));
    final frameCount = s['frameCount']! as int;
    expect(frameCount, greaterThan(1));
    expect(s['payloadLen'], utf8.encode(_message).length);
    // The encode + PNG renders ran on the worker isolate, not here.
    expect(s['renderIsolate'], 'vqr-send');
    expect(Isolate.current.debugName, isNot('vqr-send'));

    await preRendered.future.timeout(const Duration(seconds: 60));

    // Every frame index 0..frameCount-1 arrived exactly once, in contiguous
    // batches.
    var next = 0;
    final pngs = <Uint8List>[];
    while (next < frameCount) {
      final batch = batches[next];
      expect(batch, isNotNull, reason: 'missing batch starting at $next');
      pngs.addAll(batch!);
      next += batch.length;
    }
    expect(pngs.length, frameCount);

    // Every payload is a real PNG (0x89 'P' 'N' 'G').
    for (final png in pngs) {
      expect(png.lengthInBytes, greaterThan(100));
      expect(png[0], 0x89);
      expect(String.fromCharCodes(png.sublist(1, 4)), 'PNG');
    }

    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('SendWorker contains a failed start, frees the handle, stays usable',
      () async {
    final worker = SendWorker();
    await worker.ensureStarted();

    // An empty payload makes VqrSender throw *inside* the worker. The worker
    // must report it and dispose the half-built sender rather than leaking
    // the native handle (H-4) or dying.
    for (var attempt = 0; attempt < 5; attempt++) {
      final errored = Completer<Map<String, Object?>>();
      final sub = worker.events.listen((e) {
        if (e['ev'] == SendEv.error && !errored.isCompleted) {
          errored.complete(e);
        }
      });
      worker.start(
        payload: Uint8List(0),
        config: const EncodeConfig(scheme: Scheme.fast, chunkLen: 40),
      );
      final e = await errored.future.timeout(const Duration(seconds: 20));
      expect(e['message'], isNotEmpty);
      await sub.cancel();
    }

    expect(worker.isRunning, isTrue, reason: 'the worker must survive a failed encode');

    // ...and still be able to do real work afterwards.
    final ok = Completer<Map<String, Object?>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == SendEv.preRendered && !ok.isCompleted) {
        ok.complete(e);
      } else if (e['ev'] == SendEv.error && !ok.isCompleted) {
        ok.completeError(StateError('worker error: ${e['message']}'));
      }
    });
    worker.start(
      payload: Uint8List.fromList(utf8.encode('recovered after failures')),
      config: const EncodeConfig(scheme: Scheme.fast, chunkLen: 40, fps: 20),
    );
    final done = await ok.future.timeout(const Duration(seconds: 60));
    expect(done['ev'], SendEv.preRendered);

    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 180)));
  // Regression: after a transfer completes, the receive worker must be
  // resettable so a NEW transfer can start. The UI gated its Reset button on
  // `!_completed`, which disabled it exactly when the user needed it, while
  // the frame pump already stops on completion -- leaving the app stuck with
  // no way to begin again short of restarting the camera.
  test('receive worker resets after completing a transfer', () async {
    final w = ReceiveWorker();
    await w.ensureStarted();

    // Queue of payloads the worker reports, so each step can await the next one
    // (a plain stream.first cannot be reused).
    final got = <Completer<Uint8List>>[];
    final sub = w.events.listen((e) {
      final ev = e['ev'];
      if (ev == RecvEv.completed || ev == RecvEv.fileDecoded) {
        final p = e['payload'];
        if (p is Uint8List) {
          if (got.isEmpty) {
            got.add(Completer<Uint8List>()..complete(p));
          } else {
            got.first.complete(p);
            got.removeAt(0);
          }
        }
      } else if (ev == RecvEv.error) {
        final msg = 'worker error: ${e['detail'] ?? e}';
        if (got.isEmpty) {
          got.add(Completer<Uint8List>()..completeError(msg));
        } else {
          got.first.completeError(msg);
        }
      }
    });

    Future<Uint8List> next() {
      final c = Completer<Uint8List>();
      got.add(c);
      return c.future.timeout(const Duration(seconds: 30));
    }

    Uint8List makeGif(String text) {
      final s = VqrSender(
        Uint8List.fromList(utf8.encode(text)),
        config: const EncodeConfig(chunkLen: 40, fps: 12),
      );
      try {
        return s.gifBytes();
      } finally {
        s.dispose();
      }
    }

    final a = File('${r'${System.tempDir.path}'}w_reset_a.gif')
      ..writeAsBytesSync(makeGif('FIRST-PAYLOAD'));
    final b = File('${r'${System.tempDir.path}'}w_reset_b.gif')
      ..writeAsBytesSync(makeGif('SECOND-PAYLOAD'));

    w.decodeGifFile(path: a.path, scheme: Scheme.fast);
    expect(utf8.decode(await next()), 'FIRST-PAYLOAD');

    // The reset the UI must be able to perform after completion.
    w.reset();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    w.decodeGifFile(path: b.path, scheme: Scheme.fast);
    expect(
      utf8.decode(await next()),
      'SECOND-PAYLOAD',
      reason: 'worker did not reset cleanly after completing a transfer',
    );

    await sub.cancel();
    await w.dispose();
  });
}
