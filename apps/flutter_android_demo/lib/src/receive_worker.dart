/// Receive-side worker isolate.
///
/// On Android the `camera` plugin can only deliver frames on the root (UI)
/// isolate — plugin channels do not exist on background isolates — so the
/// `CameraController` stays in the widget. Everything *expensive* about a
/// frame happens here instead:
///
///  * `extractYPlane()` — the row-by-row de-padding of the YUV_420_888 luma
///    plane, a pure-Dart loop of ~300k iterations at 640x480, and
///  * `VqrReceiver.pushGray()` — the native QR scan/decode.
///
/// The UI isolate's camera callback does nothing but hand the raw plane
/// buffer over a [SendPort]; only small results (progress, completion,
/// errors) cross back. The `VqrReceiver` handle is created on this isolate
/// and never leaves it (the bindings are single-isolate by design).
///
/// Every `pushFrame()` produces **exactly one** reply event
/// ([RecvEv.progress], [RecvEv.completed], [RecvEv.skipped] or
/// [RecvEv.error]) so the caller can keep an in-flight count and drop frames
/// instead of letting the port queue up.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

import '../yplane.dart';

/// Commands understood by the receive worker (UI -> worker).
class RecvCmd {
  static const String start = 'start';
  static const String push = 'push';
  static const String reset = 'reset';
  static const String stop = 'stop';
  static const String gifFile = 'gifFile';
  static const String shutdown = 'shutdown';

  /// Diagnostic: ask the worker for the last luma plane it actually fed to the
  /// decoder. The plugin's `CameraPreview` is NOT what the decoder sees, so this
  /// is the only way to tell a bad image apart from a good-but-unreadable one.
  static const String view = 'view';
}

/// Events emitted by the receive worker (worker -> UI).
class RecvEv {
  static const String started = 'started';
  static const String progress = 'progress';
  static const String completed = 'completed';
  static const String skipped = 'skipped';
  static const String reset = 'reset';
  static const String stopped = 'stopped';
  static const String fileDecoded = 'fileDecoded';
  static const String error = 'error';

  /// Diagnostic reply to [RecvCmd.view]: the exact grayscale bytes handed to
  /// `pushGray`, plus the geometry and the last decoder verdict.
  static const String frameView = 'frameView';
}

/// UI-side handle for the receive worker isolate.
class ReceiveWorker {
  ReceiveWorker();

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
        _events.add({'ev': RecvEv.error, 'message': 'Receive isolate error: $m'});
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

  /// Diagnostic: ask the worker for the exact luma plane it last fed to
  /// `pushGray`. Reply arrives on [events] as [RecvEv.frameView].
  ///
  /// A no-op when the worker is not running — this is a diagnostic, so it must
  /// never throw at the UI.
  void requestView() {
    final p = _toWorker;
    if (p == null) return;
    p.send(const {'cmd': RecvCmd.view});
  }

  /// Create a fresh receiver for [scheme] (drops any previous session).
  ///
  /// [maxCodes] is how many QR codes to ingest from every pushed frame
  /// (multi-channel senders flash the same loop on 2/4 codes; the decoder
  /// picks up every readable one — fountain decoding is order-agnostic).
  void start({required Scheme scheme, int maxCodes = 1}) =>
      _send({'cmd': RecvCmd.start, 'scheme': scheme.code, 'maxCodes': maxCodes});

  /// Hands one camera frame to the worker.
  ///
  /// [bytes] is the **raw** luma plane exactly as the camera plugin delivered
  /// it (padding included, or already trimmed — `extractYPlaneSafe` handles
  /// both). [rowStride] is `Plane.bytesPerRow`, [pixelStride] is
  /// `Plane.bytesPerPixel` (1 for the Y plane), [formatGroup] is
  /// `ImageFormatGroup.name` from the camera plugin.
  ///
  /// No per-pixel work happens on the caller: the row-by-row de-padding and
  /// the QR decode both run on the worker isolate.
  void pushFrame({
    required Uint8List bytes,
    required int width,
    required int height,
    required String formatGroup,
    int? rowStride,
    int? pixelStride,
    /// Codes to ingest from this frame (live-updatable; see [start]).
    int maxCodes = 1,
  }) =>
      _send({
        'cmd': RecvCmd.push,
        'bytes': bytes,
        'width': width,
        'height': height,
        'formatGroup': formatGroup,
        'rowStride': rowStride ?? width,
        'pixelStride': pixelStride ?? 1,
        'maxCodes': maxCodes,
      });

  /// Clear receiver state so it can take a brand-new transfer.
  void reset() => _send({'cmd': RecvCmd.reset});

  /// Dispose the receiver (the isolate stays up for reuse).
  void stop() => _send({'cmd': RecvCmd.stop});

  /// One-shot decode of an animated-GIF transfer (the camera-less fallback).
  ///
  /// `VqrLib.decodeGifFile` blocks for as long as the file has frames, so it
  /// runs here rather than on the UI isolate.
  void decodeGifFile({required String path, required Scheme scheme}) =>
      _send({'cmd': RecvCmd.gifFile, 'path': path, 'scheme': scheme.code});

  /// Kill the isolate and close the event stream.
  Future<void> dispose() async {
    final iso = _isolate;
    if (iso != null) {
      try {
        _toWorker?.send({'cmd': RecvCmd.shutdown});
      } on Object catch (_) {}
      // Give the worker a moment to process shutdown (which frees the native
      // receiver) before it is killed.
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

String _describeError(Object e) => e is VqrException
    ? '${e.operation ?? 'receive'}: ${e.message}'
        '${e.nativeMessage != null ? ' — ${e.nativeMessage}' : ''}'
    : '$e';

void _recvEntry(SendPort ui) {
  final cmd = ReceivePort();
  ui.send(cmd.sendPort);

  VqrReceiver? rx;
  var framesPushed = 0;

  /// Codes to ingest per pushed frame (set by the start command).
  var maxCodes = 1;

  /// Tagged onto every decode event so a test (and a log) can prove the
  /// decode ran on the worker isolate and not on the caller's.
  final isolateName = Isolate.current.debugName ?? 'vqr-receive';

  /// Last luma plane actually fed to the decoder, kept for the diagnostic view.
  GrayPlane? lastPlane;

  /// Last decoder verdict, so the diagnostic can show cause and effect together.
  String lastVerdict = 'none';

  void disposeRx() {
    try {
      rx?.dispose();
    } on Object catch (_) {
      // Idempotent dispose; nothing useful to do if it complains.
    }
    rx = null;
  }

  cmd.listen((dynamic raw) {
    final m = (raw as Map).cast<String, Object?>();
    try {
      switch (m['cmd']) {
        case RecvCmd.start:
          disposeRx();
          rx = VqrReceiver(scheme: Scheme.fromCode((m['scheme'] as int?) ?? 0));
          framesPushed = 0;
          maxCodes = (m['maxCodes'] as int?) ?? 1;
          ui.send({'ev': RecvEv.started, 'scheme': rx!.scheme.wireName});
          break;

        case RecvCmd.push:
          // A push before an explicit start still works: create the receiver
          // lazily with the scheme carried by the message.
          final r = rx ??=
              VqrReceiver(scheme: Scheme.fromCode((m['scheme'] as int?) ?? 0));
          // The UI can change the codes-per-frame count live between pushes.
          maxCodes = (m['maxCodes'] as int?) ?? maxCodes;
          final w = (m['width'] as int?) ?? 0;
          final h = (m['height'] as int?) ?? 0;
          final rowStride = (m['rowStride'] as int?) ?? w;
          final pixelStride = (m['pixelStride'] as int?) ?? 1;
          final formatGroup = (m['formatGroup'] as String?) ?? '';
          final bytes = m['bytes'] as Uint8List? ?? Uint8List(0);

          // extractYPlaneSafe tolerates both buffer layouts the camera plugin
          // hands out (padded rows, or an already-trimmed buffer that still
          // reports bytesPerRow > width) and reports *why* a frame cannot be
          // used instead of silently dropping it.
          final extracted = extractYPlaneSafe(
            formatGroup: formatGroup,
            bytes: bytes,
            width: w,
            height: h,
            rowStride: rowStride,
            pixelStride: pixelStride,
          );
          if (!extracted.ok) {
            ui.send({
              'ev': RecvEv.skipped,
              'reason': extracted.failure?.name ?? 'unknown',
              'detail': extracted.detail ?? '',
            });
            break;
          }

          // The ~300k-iteration de-padding loop and the native decode both
          // run here; the UI isolate never sees them.
          final y = extracted.plane!;
          lastPlane = y;

          framesPushed++;
          // Multi-channel senders lay codes out in a grid (2×2 for four)
          // that DEFEATS the whole-image multi-code detector — so scan a
          // grid of single-code cells instead (scanGrayGrid). The whole-frame
          // union pass runs ONLY when the grid came up completely empty: a
          // partial hit means the split is aligned, and on a 2x2 layout the
          // whole-image detector adds ~nothing while costing 2-4x.
          PushResult result = PushResult.skipped;
          if (maxCodes > 1) {
            final cols = 2;
            final rows = maxCodes == 4 ? 2 : 1;
            var wires = scanGrayGrid(y.bytes, w, h, cols: cols, rows: rows);
            if (wires.isEmpty) {
              wires = <Uint8List>[
                ...wires,
                ...scanGrayMulti(y.bytes, w, h, maxCodes: maxCodes),
              ];
            }
            for (final wire in wires) {
              result = r.pushWire(wire);
              if (result == PushResult.complete) break;
            }
          } else {
            result = r.pushGray(w, h, y.bytes);
          }
          lastVerdict = result.name;

          if (result == PushResult.complete) {
            // Sender-suggested filename, read before the payload is taken out.
            final suggestedName = r.filename;
            final payload = r.takeData();
            ui.send({
              'ev': RecvEv.completed,
              'decodeIsolate': isolateName,
              'payload': payload ?? Uint8List(0),
              'filename': suggestedName,
              'framesPushed': framesPushed,
              'totalChunks': r.totalChunks,
              'receivedChunks': r.receivedChunks,
              'missed': r.missedFrames,
              'foreign': r.foreignFrames,
            });
            break;
          }

          ui.send({
            'ev': RecvEv.progress,
            'decodeIsolate': isolateName,
            'result': result.code,
            'progress': r.progress,
            'totalChunks': r.totalChunks,
            'receivedChunks': r.receivedChunks,
            'missed': r.missedFrames,
            'foreign': r.foreignFrames,
            'framesPushed': framesPushed,
          });
          break;

        case RecvCmd.view:
          final p = lastPlane;
          if (p == null) {
            ui.send({
              'ev': RecvEv.frameView,
              'available': false,
              'detail': 'no frame has reached the decoder yet',
            });
            break;
          }
          ui.send({
            'ev': RecvEv.frameView,
            'available': true,
            'width': p.width,
            'height': p.height,
            'gray': p.bytes,
            'verdict': lastVerdict,
            'framesPushed': framesPushed,
          });
          break;

        case RecvCmd.reset:
          rx?.reset();
          framesPushed = 0;
          ui.send({'ev': RecvEv.reset});
          break;

        case RecvCmd.stop:
          disposeRx();
          ui.send({'ev': RecvEv.stopped, 'framesPushed': framesPushed});
          break;

        case RecvCmd.gifFile:
          final payload = VqrLib.decodeGifFile(
            m['path'] as String,
            scheme: Scheme.fromCode((m['scheme'] as int?) ?? 0),
          );
          ui.send({
            'ev': RecvEv.fileDecoded,
            'payload': payload,
            'path': m['path'],
          });
          break;

        case RecvCmd.shutdown:
          disposeRx();
          cmd.close();
          break;
      }
    } on Object catch (e) {
      // Never let an exception escape the isolate: report it to the UI, which
      // stops the camera stream. The receiver is kept so the user can retry.
      ui.send({'ev': RecvEv.error, 'message': _describeError(e)});
    }
  });
}
