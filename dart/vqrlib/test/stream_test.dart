/// Tests for the cancellable stream API (`receiveFrom`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'helpers.dart';

void main() {
  late Directory tmp;
  late File gif;
  const text = 'stream API round trip over a file capture';
  late List<int> payload;

  setUpAll(() {
    loadLib();
    payload = utf8.encode(text);
    tmp = tempDir('stream');
    gif = File('${tmp.path}/s.gif')
      ..writeAsBytesSync(VqrLib.encodeGif(payload,
          config: const EncodeConfig(chunkLen: 40, fps: 10, scale: 6)));
  });

  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('receiveFrom emits progress then completed(payload)', () async {
    final cap = VqrCapture.file(gif.path);
    final rx = VqrReceiver(scheme: Scheme.fast);
    final events = <ReceiveEvent>[];

    await receiveFrom(cap,
            receiver: rx, poll: const Duration(milliseconds: 5))
        .take(1000)
        .forEach(events.add);

    expect(events.whereType<ReceiveProgress>(), isNotEmpty);
    final done = events.whereType<ReceiveCompleted>().toList();
    expect(done, hasLength(1));
    expect(utf8.decode(done.single.payload), text);
    expect(done.single.isCompleted, isTrue);
    expect(done.single.payload, equals(payload));

    cap.dispose();
    rx.dispose();
  });

  test('cancelling the subscription stops the poll loop', () async {
    final cap = VqrCapture.file(gif.path);
    var done = false;
    final sub = receiveFrom(cap, poll: const Duration(milliseconds: 5))
        .listen((_) {}, onDone: () => done = true);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    await sub.cancel();
    expect(sub.isPaused, isFalse);
    expect(done, isFalse); // cancel is not onDone
    cap.dispose();
  });

  test('the timeout parameter produces an error event instead of hanging', () async {
    // A fast-scheme GIF can never complete on a compat receiver: the stream must
    // surface the timeout as an error rather than hanging forever.
    final cap = VqrCapture.file(gif.path);
    Object? error;
    var completed = false;
    final done = Completer<void>();
    receiveFrom(cap,
            scheme: Scheme.compat,
            poll: const Duration(milliseconds: 5),
            timeout: const Duration(milliseconds: 300))
        .listen((e) {
          if (e.isCompleted) completed = true;
        }, onError: (Object e) {
          error = e;
          if (!done.isCompleted) done.complete();
        }, onDone: () {
          if (!done.isCompleted) done.complete();
        });

    await done.future.timeout(const Duration(seconds: 5));
    expect(completed, isFalse);
    expect(error, isA<VqrException>());
    print('timeout surfaced as: $error');
    cap.dispose();
  });
}
