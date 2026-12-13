/// Send-side worker isolate.
///
/// Every native call (encoding the transfer, rendering each QR frame, building
/// the GIF) happens here so the Flutter UI isolate never blocks. The
/// `VqrSender` handle is created ONCE per Start and reused for every frame of
/// the loop; it is disposed when the loop stops.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

/// Commands understood by the send worker (UI -> worker).
class SendCmd {
  static const start = 'start';
  static const stop = 'stop';
  static const gif = 'gif';
  static const shutdown = 'shutdown';
}

/// Events emitted by the send worker (worker -> UI).
class SendEv {
  static const ready = 'ready';
  static const started = 'started';
  static const frame = 'frame';
  static const stopped = 'stopped';
  static const gif = 'gif';
  static const error = 'error';
}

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

    final exitPort = ReceivePort();
    _subs.add(
      exitPort.listen((dynamic code) {
        _events.add({'ev': 'exit', 'code': code});
      }),
    );

    _isolate = await Isolate.spawn(
      _sendEntry,
      _BootArgs(uiPort.sendPort),
      debugName: 'vqr-send',
      errorsAreFatal: false,
      onError: errPort.sendPort,
      onExit: exitPort.sendPort,
    );
    await ready.future;
  }

  void _send(Map<String, Object?> msg) {
    final p = _toWorker;
    if (p == null) throw StateError('Send worker not started');
    p.send(msg);
  }

  /// Encode [payload] and start looping frames at [config]'s fps.
  ///
  /// [channels] > 1 plays phase-shifted copies of the loop side by side:
  /// each tick delivers the PNGs for all channels (channel k shows frame
  /// `i + k·frameCount/channels`), so a multi-QR receiver sees more coverage
  /// per camera frame.
  void start({
    required Uint8List payload,
    required EncodeConfig config,
    required String? libPath,
    int channels = 1,
  }) {
    _send({
      'cmd': SendCmd.start,
      'payload': payload,
      'scheme': config.scheme?.code ?? 0,
      'chunkLen': config.chunkLen ?? 0,
      'redundancy': config.redundancy ?? 0.5,
      'ecLevel': config.ecLevel?.code ?? 1,
      'scale': config.scale ?? 0,
      'quietZone': config.quietZone ?? 4,
      'fps': config.fps ?? 12,
      'brotli': config.brotli ?? false,
      'filename': config.filename,
      'libPath': libPath,
      'qrBackend': config.qrBackend?.code ?? 0,
      'channels': channels,
    });
  }

  /// Stop the loop and free the sender.
  void stop() => _send({'cmd': SendCmd.stop});

  /// Ask for a standalone animated GIF of the current payload/config.
  void requestGif({
    required Uint8List payload,
    required EncodeConfig config,
    required String? libPath,
  }) {
    _send({
      'cmd': SendCmd.gif,
      'payload': payload,
      'scheme': config.scheme?.code ?? 0,
      'chunkLen': config.chunkLen ?? 0,
      'redundancy': config.redundancy ?? 0.5,
      'ecLevel': config.ecLevel?.code ?? 1,
      'scale': config.scale ?? 0,
      'quietZone': config.quietZone ?? 4,
      'fps': config.fps ?? 12,
      'brotli': config.brotli ?? false,
      'filename': config.filename,
      'libPath': libPath,
      'qrBackend': config.qrBackend?.code ?? 0,
    });
  }

  /// Kill the isolate and close the event stream.
  Future<void> dispose() async {
    final iso = _isolate;
    if (iso != null) {
      try {
        _toWorker?.send({'cmd': SendCmd.shutdown});
      } on Object catch (_) {}
      // Give the worker a moment to process the shutdown message (which frees
      // the native sender) before it is killed.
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

class _BootArgs {
  _BootArgs(this.ui);
  final SendPort ui;
}

EncodeConfig _cfgFrom(Map<String, Object?> m) => EncodeConfig(
  scheme: Scheme.fromCode((m['scheme'] as int?) ?? 0),
  chunkLen: (m['chunkLen'] as int?) ?? 0,
  redundancy: (m['redundancy'] as num?)?.toDouble() ?? 0.5,
  ecLevel: EcLevel.fromCode((m['ecLevel'] as int?) ?? 1),
  scale: (m['scale'] as int?) ?? 0,
  quietZone: (m['quietZone'] as int?) ?? 4,
  fps: (m['fps'] as int?) ?? 12,
  brotli: m['brotli'] as bool? ?? false,
  filename: m['filename'] as String?,
  qrBackend: QrBackend.fromCode((m['qrBackend'] as int?) ?? 0),
);

void _sendEntry(_BootArgs args) {
  final cmd = ReceivePort();
  args.ui.send(cmd.sendPort);

  VqrSender? sender;
  Timer? timer;
  int index = 0;
  String? appliedLib;

  void applyLib(String? p) {
    if (p != null && p.isNotEmpty && p != appliedLib) {
      VqrLib.useLibrary(path: p);
      appliedLib = p;
    }
  }

  void stopLoop() {
    timer?.cancel();
    timer = null;
    sender?.dispose();
    sender = null;
    index = 0;
    args.ui.send({'ev': SendEv.stopped});
  }

  cmd.listen((dynamic raw) {
    final m = (raw as Map).cast<String, Object?>();
    try {
      switch (m['cmd']) {
        case SendCmd.start:
          timer?.cancel();
          sender?.dispose();
          applyLib(m['libPath'] as String?);
          final payload = (m['payload'] as Uint8List).asUnmodifiableView();
          final cfg = _cfgFrom(m);
          sender = VqrSender(payload, config: cfg);
          final s = sender!;
          final fps = (m['fps'] as int?) ?? 12;
          final periodMs = (1000 / fps).clamp(15, 1000).round(); // >=15 ms so a 60 fps pick really runs at 60
          index = 0;
          args.ui.send({
            'ev': SendEv.started,
            'frameCount': s.frameCount,
            'loopDurationMs': s.loopDuration.inMilliseconds,
            'wirePayloadLen': s.wirePayloadLen,
            'payloadLen': s.payloadLen,
            'periodMs': periodMs,
          });
          final channels = (m['channels'] as int?) ?? 1;
          timer = Timer.periodic(Duration(milliseconds: periodMs), (_) {
            final sn = sender;
            if (sn == null) return;
            try {
              // One PNG per channel: channel k is phase-shifted by
              // k·frameCount/channels frames. With channels == 1 this is
              // exactly the old single-frame behaviour.
              final fc = s.frameCount;
              final pngs = <Uint8List>[];
              for (var k = 0; k < channels; k++) {
                pngs.add(sn.renderPng((index + (fc * k) ~/ channels) % fc));
              }
              args.ui.send({'ev': SendEv.frame, 'index': index, 'pngs': pngs});
              index = (index + 1) % fc;
            } on Object catch (e) {
              timer?.cancel();
              timer = null;
              args.ui.send({
                'ev': SendEv.error,
                'message': 'Frame render failed: $e',
              });
            }
          });
          break;

        case SendCmd.stop:
          stopLoop();
          break;

        case SendCmd.gif:
          applyLib(m['libPath'] as String?);
          final gif = VqrLib.encodeGif(
            m['payload'] as Uint8List,
            config: _cfgFrom(m),
          );
          args.ui.send({'ev': SendEv.gif, 'bytes': gif});
          break;

        case SendCmd.shutdown:
          timer?.cancel();
          sender?.dispose();
          cmd.close();
          break;
      }
    } on Object catch (e) {
      args.ui.send({
        'ev': SendEv.error,
        'message': e is VqrException
            ? '${e.operation ?? "send"}: ${e.message}${e.nativeMessage != null ? ' — ${e.nativeMessage}' : ''}'
            : '$e',
      });
    }
  });
}
