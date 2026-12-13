/// Receive-side worker isolate.
///
/// `VqrCapture.nextGray()` + `VqrReceiver.pushGray()` are synchronous native
/// calls that can each take tens of milliseconds (screen capture + QR decode).
/// Running the poll loop here keeps the Flutter UI isolate at 60fps.
///
/// Note on `receiveFrom()`: the package stream API is a perfect fit for a
/// decode-only pipeline, but this panel also needs every raw frame for the live
/// preview, and `VqrCapture` is a concrete handle (not a wrapper-able source).
/// So this is a hand-rolled `Timer.periodic` poll with exactly the same
/// semantics as `receiveFrom` (null frame = "nothing new", progress events on
/// change, terminal completion event, cancel stops the timer).
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

class RecvCmd {
  static const start = 'start';
  static const stop = 'stop';
  static const reset = 'reset';
  static const cameras = 'cameras';
  static const shutdown = 'shutdown';
}

class RecvEv {
  static const started = 'started';
  static const stopped = 'stopped';
  static const reset = 'reset';
  static const progress = 'progress';
  static const frame = 'frame';
  static const completed = 'completed';
  static const cameras = 'cameras';
  static const error = 'error';
}

class ReceiveWorker {
  ReceiveWorker();

  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();
  ReceivePort? _uiPort;
  SendPort? _toWorker;
  Isolate? _isolate;
  final List<StreamSubscription<Object?>> _subs = [];

  Stream<Map<String, Object?>> get events => _events.stream;

  Future<void> ensureStarted() async {
    if (_isolate != null) return;
    final uiPort = ReceivePort();
    _uiPort = uiPort;
    final ready = Completer<void>();

    _subs.add(
      uiPort.listen((dynamic msg) {
        if (msg is SendPort) {
          _toWorker = msg;
          if (!ready.isCompleted) ready.complete();
          return;
        }
        if (msg is Map<String, Object?>) _events.add(msg);
      }),
    );

    final errPort = ReceivePort();
    _subs.add(
      errPort.listen((dynamic m) {
        _events.add({
          'ev': RecvEv.error,
          'message': 'Receive isolate error: $m',
        });
      }),
    );

    _isolate = await Isolate.spawn(
      _recvEntry,
      uiPort.sendPort,
      debugName: 'vqr-receive',
      errorsAreFatal: false,
      onError: errPort.sendPort,
    );
    await ready.future;
  }

  void _send(Map<String, Object?> msg) {
    final p = _toWorker;
    if (p == null) throw StateError('Receive worker not started');
    p.send(msg);
  }

  /// [maxCodes] is how many QR codes to ingest from every captured frame
  /// (multi-channel senders flash the same loop on 2/4 codes; fountain
  /// decoding is order-agnostic).
  void start({
    required int kindCode,
    String? arg,
    required int schemeCode,
    required int pollMs,
    required String? libPath,
    int maxCodes = 1,
  }) => _send({
    'cmd': RecvCmd.start,
    'kind': kindCode,
    'arg': arg,
    'scheme': schemeCode,
    'pollMs': pollMs,
    'libPath': libPath,
    'maxCodes': maxCodes,
  });

  void stop() => _send({'cmd': RecvCmd.stop});
  void reset() => _send({'cmd': RecvCmd.reset});
  void listCameras({required String? libPath}) =>
      _send({'cmd': RecvCmd.cameras, 'libPath': libPath});

  Future<void> dispose() async {
    final iso = _isolate;
    if (iso != null) {
      try {
        _toWorker?.send({'cmd': RecvCmd.shutdown});
      } on Object catch (_) {}
      // Give the worker a moment to process the shutdown message (which
      // releases the capture device) before it is killed.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      iso.kill(priority: Isolate.beforeNextEvent);
      _isolate = null;
    }
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _uiPort?.close();
    _uiPort = null;
    _toWorker = null;
    await _events.close();
  }
}

/// Downscale 8-bit gray to RGBA8888 at most [maxWidth] px wide (nearest
/// neighbour). Only used for the on-screen preview — the receiver always gets
/// the full-resolution frame.
Uint8List _grayPreviewRgba(GrayFrame f, int maxWidth) {
  final step = f.width > maxWidth ? f.width / maxWidth : 1.0;
  final w = (f.width / step).floor().clamp(1, f.width);
  final h = (f.height / step).floor().clamp(1, f.height);
  final out = Uint8List(w * h * 4);
  var o = 0;
  for (var y = 0; y < h; y++) {
    final rowStart = (y * step).floor() * f.width;
    for (var x = 0; x < w; x++) {
      final v = f.bytes[rowStart + (x * step).floor()];
      out[o++] = v;
      out[o++] = v;
      out[o++] = v;
      out[o++] = 255;
    }
  }
  return out;
}

void _recvEntry(SendPort ui) {
  final cmd = ReceivePort();
  ui.send(cmd.sendPort);

  VqrCapture? cap;
  VqrReceiver? rx;
  Timer? timer;
  String? appliedLib;
  var framesPushed = 0;

  /// Codes to ingest per captured frame (set by the start command).
  var maxCodes = 1;
  var lastPreview = DateTime.fromMillisecondsSinceEpoch(0);
  const minPreviewGap = Duration(milliseconds: 66); // ~15 fps preview cap

  void applyLib(String? p) {
    if (p != null && p.isNotEmpty && p != appliedLib) {
      VqrLib.useLibrary(path: p);
      appliedLib = p;
    }
  }

  void closeCapture() {
    try {
      cap?.dispose();
    } on Object catch (_) {}
    cap = null;
  }

  void stopTimer() {
    timer?.cancel();
    timer = null;
  }

  void tick() {
    final c = cap;
    final r = rx;
    if (c == null || r == null) return;
    try {
      final frame = c.nextGray();
      if (frame == null) return; // Nothing new — the normal case. Keep polling.

      final now = DateTime.now();
      if (now.difference(lastPreview) >= minPreviewGap) {
        lastPreview = now;
        ui.send({
          'ev': RecvEv.frame,
          'w': frame.width,
          'h': frame.height,
          'rgba': _grayPreviewRgba(frame, 520),
          'pw': (frame.width > 520 ? 520 : frame.width),
          'ph': (frame.width > 520
              ? (520 * frame.height / frame.width).round()
              : frame.height),
        });
      }

      framesPushed++;
      // Ingestion: multi-channel senders lay codes out in a grid (2×2 for
      // four) that DEFEATS the whole-image multi-code detector — so scan a
      // grid of single-code cells instead (scanGrayGrid). If the split comes
      // up short of the expected count, also do a whole-frame pass: it
      // covers layouts that don't match the split and picks up whatever the
      // misaligned split missed. Single channel: plain whole-frame push.
      PushResult result = PushResult.skipped;
      if (maxCodes > 1) {
        final cols = 2;
        final rows = maxCodes == 4 ? 2 : 1;
        var wires = scanGrayGrid(frame.bytes, frame.width, frame.height,
            cols: cols, rows: rows);
        if (wires.length < maxCodes) {
          wires = <Uint8List>[...wires, ...scanGrayMulti(frame.bytes, frame.width, frame.height, maxCodes: maxCodes)];
        }
        for (final w in wires) {
          result = r.pushWire(w);
          if (result == PushResult.complete) break;
        }
      } else {
        result = r.pushGray(frame.width, frame.height, frame.bytes);
      }

      if (result == PushResult.complete) {
        // Read the sender-suggested filename BEFORE taking the payload out.
        final suggestedName = r.filename;
        final payload = r.takeData();
        stopTimer();
        closeCapture();
        ui.send({
          'ev': RecvEv.completed,
          'payload': payload ?? Uint8List(0),
          'filename': suggestedName,
          'framesPushed': framesPushed,
          'missed': r.missedFrames,
          'foreign': r.foreignFrames,
          'totalChunks': r.totalChunks,
        });
        return;
      }

      ui.send({
        'ev': RecvEv.progress,
        'progress': r.progress,
        'totalChunks': r.totalChunks,
        'receivedChunks': r.receivedChunks,
        'framesPushed': framesPushed,
        'missed': r.missedFrames,
        'foreign': r.foreignFrames,
      });

      // Coarse diagnostic so a stuck capture is visible in the console.
      if (framesPushed % 25 == 0) {
        // ignore: avoid_print
        print('[vqr] receive: pushed=$framesPushed lastFrame=${frame.width}x'
            '${frame.height} missed=${r.missedFrames} foreign=${r.foreignFrames} '
            'progress=${r.progress.toStringAsFixed(2)}');
      }
    } on Object catch (e) {
      stopTimer();
      closeCapture();
      ui.send({'ev': RecvEv.error, 'message': '$e'});
    }
  }

  cmd.listen((dynamic raw) {
    final m = (raw as Map).cast<String, Object?>();
    try {
      switch (m['cmd']) {
        case RecvCmd.start:
          stopTimer();
          closeCapture();
          rx?.dispose();
          applyLib(m['libPath'] as String?);
          final kind = CaptureKind.fromCode(m['kind'] as int);
          cap = VqrCapture.open(kind, arg: m['arg'] as String?);
          rx = VqrReceiver(scheme: Scheme.fromCode(m['scheme'] as int));
          framesPushed = 0;
          maxCodes = (m['maxCodes'] as int?) ?? 1;
          ui.send({
            'ev': RecvEv.started,
            'description': cap!.description,
            'kind': kind.name,
          });
          final pollMs = ((m['pollMs'] as int?) ?? 80).clamp(20, 1000);
          timer = Timer.periodic(Duration(milliseconds: pollMs), (_) => tick());
          break;

        case RecvCmd.stop:
          stopTimer();
          closeCapture();
          rx?.dispose();
          rx = null;
          ui.send({'ev': RecvEv.stopped, 'framesPushed': framesPushed});
          break;

        case RecvCmd.reset:
          stopTimer();
          closeCapture();
          rx?.dispose();
          rx = null;
          framesPushed = 0;
          ui.send({'ev': RecvEv.reset});
          break;

        case RecvCmd.cameras:
          applyLib(m['libPath'] as String?);
          ui.send({'ev': RecvEv.cameras, 'list': VqrCapture.listCameras()});
          break;

        case RecvCmd.shutdown:
          stopTimer();
          closeCapture();
          rx?.dispose();
          cmd.close();
          break;
      }
    } on Object catch (e) {
      ui.send({'ev': RecvEv.error, 'message': '$e'});
    }
  });
}
