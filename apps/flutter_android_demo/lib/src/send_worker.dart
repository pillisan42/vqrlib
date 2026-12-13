/// Send-side worker isolate.
///
/// `VqrSender(payload, ...)` (fountain-encode the whole payload) and
/// `sender.renderPng(i)` (one native PNG encode per frame) are synchronous
/// native calls. Done on the UI isolate, a ~300-frame transfer means one
/// ~0.4 s encode plus ~300 PNG encodes inside a single frame — an ANR-class
/// stall on a phone.
///
/// All of it runs here. The UI isolate only receives the finished PNG bytes
/// in batches and blits them.
///
/// Handle discipline (H-4): the `VqrSender` is assigned to the isolate-local
/// `sender` **before** any frame is rendered, and every failure path between
/// construction and stop disposes it, so a mid-render failure can never leak
/// the native handle. The handle itself never crosses the isolate boundary.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

/// Commands understood by the send worker (UI -> worker).
class SendCmd {
  static const String start = 'start';
  static const String stop = 'stop';
  static const String shutdown = 'shutdown';
}

/// Events emitted by the send worker (worker -> UI).
class SendEv {
  /// The payload was encoded; [frameCount] PNG frames are about to follow.
  static const String started = 'started';

  /// A batch of pre-rendered PNGs: `startIndex` + `pngs`.
  static const String frames = 'frames';

  /// Every frame has been rendered; the loop can start.
  static const String preRendered = 'preRendered';

  static const String stopped = 'stopped';
  static const String error = 'error';
}

/// UI-side handle for the send worker isolate.
class SendWorker {
  SendWorker();

  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();
  ReceivePort? _uiPort;
  SendPort? _toWorker;
  Isolate? _isolate;
  final List<StreamSubscription<Object?>> _subs = [];

  /// Worker -> UI event stream.
  Stream<Map<String, Object?>> get events => _events.stream;

  /// Whether the worker isolate is alive.
  bool get isRunning => _isolate != null;

  /// Spawn the worker isolate (idempotent).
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
        _events.add({'ev': SendEv.error, 'message': 'Send isolate error: $m'});
      }),
    );

    _isolate = await Isolate.spawn(
      _sendEntry,
      uiPort.sendPort,
      debugName: 'vqr-send',
      errorsAreFatal: false,
      onError: errPort.sendPort,
    );
    await ready.future;
  }

  void _send(Map<String, Object?> msg) {
    final p = _toWorker;
    if (p == null) throw StateError('Send worker not started');
    p.send(msg);
  }

  /// Encode [payload] with [config] and pre-render every frame as a PNG.
  void start({required Uint8List payload, required EncodeConfig config}) =>
      _send({
        'cmd': SendCmd.start,
        'payload': payload,
        'scheme': config.scheme?.code ?? 0,
        'chunkLen': config.chunkLen ?? 0,
        'redundancy': config.redundancy ?? -1.0,
        'compressed': config.compressed == null
            ? -1
            : (config.compressed! ? 1 : 0),
        'brotli': config.brotli ?? false,
        'filename': config.filename,
        'ecLevel': config.ecLevel?.code ?? -1,
        'scale': config.scale ?? 0,
        'quietZone': config.quietZone ?? -1,
        'fps': config.fps ?? 12,
        'qrBackend': config.qrBackend?.code ?? 0,
      });

  /// Stop the session and free the native sender.
  void stop() => _send({'cmd': SendCmd.stop});

  /// Kill the isolate and close the event stream.
  Future<void> dispose() async {
    final iso = _isolate;
    if (iso != null) {
      try {
        _toWorker?.send({'cmd': SendCmd.shutdown});
      } on Object catch (_) {}
      // Give the worker a moment to process shutdown (which frees the native
      // sender) before it is killed.
      await Future<void>.delayed(const Duration(milliseconds: 60));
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

EncodeConfig _cfgFrom(Map<String, Object?> m) => EncodeConfig(
      scheme: Scheme.fromCode((m['scheme'] as int?) ?? 0),
      chunkLen: (m['chunkLen'] as int?) ?? 0,
      redundancy: (m['redundancy'] as num?)?.toDouble() ?? -1.0,
      compressed: switch ((m['compressed'] as int?) ?? -1) {
        -1 => null,
        0 => false,
        _ => true,
      },
      brotli: m['brotli'] as bool? ?? false,
      filename: m['filename'] as String?,
      ecLevel: EcLevel.fromCode((m['ecLevel'] as int?) ?? -1),
      scale: (m['scale'] as int?) ?? 0,
      quietZone: (m['quietZone'] as int?) ?? -1,
      fps: (m['fps'] as int?) ?? 12,
      qrBackend: QrBackend.fromCode((m['qrBackend'] as int?) ?? 0),
    );

/// PNG frames handed back per message. Keeps each isolate message ~100 KB
/// instead of one multi-megabyte blob.
const int _renderBatch = 24;

void _sendEntry(SendPort ui) {
  final cmd = ReceivePort();
  ui.send(cmd.sendPort);

  VqrSender? sender;

  /// Tagged onto every render event so a test (and a log) can prove the
  /// encode/render ran on the worker isolate and not on the caller's.
  final isolateName = Isolate.current.debugName ?? 'vqr-send';

  void disposeSender() {
    try {
      sender?.dispose();
    } on Object catch (_) {
      // Idempotent dispose; nothing useful to do if it complains.
    }
    sender = null;
  }

  cmd.listen((dynamic raw) {
    final m = (raw as Map).cast<String, Object?>();
    try {
      switch (m['cmd']) {
        case SendCmd.start:
          disposeSender();
          final payload = m['payload'] as Uint8List? ?? Uint8List(0);
          final config = _cfgFrom(m);

          // Assigned to `sender` *before* anything is rendered: from this
          // point on, every error path below still has the handle and frees
          // it, so a failure mid-render cannot leak it.
          sender = VqrSender(payload, config: config);
          final s = sender!;
          final frameCount = s.frameCount;

          ui.send({
            'ev': SendEv.started,
            'renderIsolate': isolateName,
            'frameCount': frameCount,
            'loopDurationMs': s.loopDuration.inMilliseconds,
            'payloadLen': s.payloadLen,
            'wirePayloadLen': s.wirePayloadLen,
          });

          try {
            final batch = <Uint8List>[];
            for (var i = 0; i < frameCount; i++) {
              batch.add(s.renderPng(i));
              if (batch.length >= _renderBatch) {
                ui.send({
                  'ev': SendEv.frames,
                  'renderIsolate': isolateName,
                  'startIndex': i + 1 - batch.length,
                  'pngs': batch,
                });
                batch.clear();
              }
            }
            if (batch.isNotEmpty) {
              ui.send({
                'ev': SendEv.frames,
                'renderIsolate': isolateName,
                'startIndex': frameCount - batch.length,
                'pngs': batch,
              });
            }
          } on Object catch (e) {
            // H-4: the sender exists at this point — free it, then report.
            disposeSender();
            ui.send({
              'ev': SendEv.error,
              'message': 'Frame render failed: ${_describeError(e)}',
            });
            break;
          }

          ui.send({'ev': SendEv.preRendered, 'frameCount': frameCount});
          break;

        case SendCmd.stop:
          disposeSender();
          ui.send({'ev': SendEv.stopped});
          break;

        case SendCmd.shutdown:
          disposeSender();
          cmd.close();
          break;
      }
    } on Object catch (e) {
      // Construction (or anything else) blew up: never leave the handle behind.
      disposeSender();
      ui.send({'ev': SendEv.error, 'message': _describeError(e)});
    }
  });
}

String _describeError(Object e) => e is VqrException
    ? '${e.operation ?? 'send'}: ${e.message}'
        '${e.nativeMessage != null ? ' — ${e.nativeMessage}' : ''}'
    : '$e';
