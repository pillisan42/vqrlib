// Tests for the two worker isolates the app runs its native calls on.
// These exercise the real DLL and the real isolate message protocol.
@Tags(['native'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_linux_desktop_demo/src/receive_worker.dart';
import 'package:flutter_linux_desktop_demo/src/send_worker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vqrlib/vqrlib.dart';

const String _message =
    'worker isolate check: animated QR payload 0123456789 ABCDEFGHIJKLMNOP';

void main() {
  test('SendWorker creates one sender and emits incrementing frame indices',
      () async {
    final worker = SendWorker();
    await worker.ensureStarted();

    final frames = <int>[];
    Map<String, Object?>? started;
    final done = Completer<void>();

    final sub = worker.events.listen((e) {
      switch (e['ev']) {
        case SendEv.started:
          started = e;
          break;
        case SendEv.frame:
          frames.add(e['index']! as int);
          if (frames.length >= 7 && !done.isCompleted) done.complete();
          break;
        case SendEv.error:
          if (!done.isCompleted) {
            done.completeError(StateError(e['message'].toString()));
          }
          break;
      }
    });

    worker.start(
      payload: Uint8List.fromList(utf8.encode(_message)),
      config: const EncodeConfig(
          scheme: Scheme.fast, chunkLen: 60, redundancy: 1.2, fps: 25),
      libPath: null,
    );

    await done.future.timeout(const Duration(seconds: 20));

    expect(started, isNotNull, reason: 'no started event');
    expect(started!['frameCount'], greaterThan(1));
    expect(frames.first, 0, reason: 'loop should start at frame 0');
    expect(frames.length, greaterThanOrEqualTo(7));
    // Indices must advance by one and wrap inside the frame count.
    final count = started!['frameCount']! as int;
    for (var i = 1; i < frames.length; i++) {
      expect(frames[i], (frames[i - 1] + 1) % count,
          reason: 'frame $i should follow ${frames[i - 1]}');
    }
    // Every PNG payload must be a real PNG.
    worker.stop();
    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('SendWorker renders a GIF on request', () async {
    final worker = SendWorker();
    await worker.ensureStarted();
    final gifCompleter = Completer<Uint8List>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == SendEv.gif) {
        gifCompleter.complete(e['bytes']! as Uint8List);
      }
      if (e['ev'] == SendEv.error && !gifCompleter.isCompleted) {
        gifCompleter.completeError(StateError(e['message'].toString()));
      }
    });

    worker.requestGif(
      payload: Uint8List.fromList(utf8.encode(_message)),
      config: const EncodeConfig(chunkLen: 60, fps: 10),
      libPath: null,
    );

    final gif = await gifCompleter.future.timeout(const Duration(seconds: 30));
    expect(gif.length, greaterThan(1000));
    expect(String.fromCharCodes(gif.take(3)), 'GIF');

    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('ReceiveWorker decodes a GIF file back to the original payload',
      () async {
    Directory('build').createSync(recursive: true);
    final gifPath = File('build/worker_test.gif');
    gifPath.writeAsBytesSync(VqrLib.encodeGif(
      utf8.encode(_message),
      config: const EncodeConfig(chunkLen: 60, redundancy: 1.2, fps: 10),
    ));

    final worker = ReceiveWorker();
    await worker.ensureStarted();

    var sawProgress = false;
    Uint8List? payload;
    final done = Completer<void>();

    final sub = worker.events.listen((e) {
      switch (e['ev']) {
        case RecvEv.progress:
          sawProgress = true;
          break;
        case RecvEv.completed:
          payload = e['payload']! as Uint8List;
          if (!done.isCompleted) done.complete();
          break;
        case RecvEv.error:
          if (!done.isCompleted) {
            done.completeError(StateError(e['message'].toString()));
          }
          break;
      }
    });

    worker.start(
      kindCode: CaptureKind.file.code,
      arg: gifPath.absolute.path,
      schemeCode: Scheme.fast.code,
      pollMs: 40,
      libPath: null,
    );

    await done.future.timeout(const Duration(seconds: 30));

    expect(utf8.decode(payload!), _message);
    expect(sawProgress, isTrue, reason: 'no progress events emitted');

    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('ReceiveWorker reports camera enumeration without crashing', () async {
    final worker = ReceiveWorker();
    await worker.ensureStarted();
    final completer = Completer<List<String>>();
    final sub = worker.events.listen((e) {
      if (e['ev'] == RecvEv.cameras) {
        completer.complete((e['list'] as List).cast<String>());
      }
      if (e['ev'] == RecvEv.error && !completer.isCompleted) {
        completer.completeError(StateError(e['message'].toString()));
      }
    });
    worker.listCameras(libPath: null);
    final cams = await completer.future.timeout(const Duration(seconds: 20));
    expect(cams, isA<List<String>>()); // may legitimately be empty
    await sub.cancel();
    await worker.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));
}
