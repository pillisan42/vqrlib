/// A cancellable, event-stream wrapper around a capture + receiver pair — the
/// shape Flutter apps usually want.
library;

import 'dart:async';
import 'dart:typed_data';

import 'capture.dart';
import 'encode_config.dart';
import 'errors.dart';
import 'receiver.dart';

/// An event emitted by [receiveFrom].
sealed class ReceiveEvent {
  const ReceiveEvent();

  /// Progress towards a complete transfer.
  factory ReceiveEvent.progress(
          {required double progress,
          required int totalChunks,
          required int receivedChunks,
          required int framesPushed}) = ReceiveProgress;

  /// The transfer finished; [payload] is the reassembled bytes.
  factory ReceiveEvent.completed(Uint8List payload) = ReceiveCompleted;

  /// `true` for [ReceiveCompleted].
  bool get isCompleted => this is ReceiveCompleted;

  /// The payload, only non-null for [ReceiveCompleted].
  Uint8List? get payload =>
      this is ReceiveCompleted ? (this as ReceiveCompleted).payload : null;

  /// Progress in `0.0 ..= 1.0` (1.0 for [ReceiveCompleted]).
  double get progress;
}

/// Progress update while frames are being pushed.
class ReceiveProgress extends ReceiveEvent {
  /// Creates a progress event.
  const ReceiveProgress(
      {required this.progress,
      required this.totalChunks,
      required this.receivedChunks,
      required this.framesPushed});

  /// `0.0 ..= 1.0`.
  @override
  final double progress;

  /// Total source blocks (`-1` while unknown).
  final int totalChunks;

  /// Blocks recovered so far.
  final int receivedChunks;

  /// How many frames have been offered to the receiver so far.
  final int framesPushed;

  @override
  // `progress` is the field declared above.

  @override
  String toString() => 'ReceiveProgress(${(progress * 100).toStringAsFixed(0)}%, '
      '$receivedChunks/$totalChunks chunks, $framesPushed frames pushed)';
}

/// Terminal success event carrying the reassembled payload.
class ReceiveCompleted extends ReceiveEvent {
  /// Creates the completion event.
  const ReceiveCompleted(this.payload);

  /// The fully reassembled payload.
  @override
  final Uint8List payload;

  @override
  double get progress => 1.0;

  @override
  String toString() => 'ReceiveCompleted(${payload.length} bytes)';
}

/// Polls [cap] and feeds it into a [VqrReceiver], emitting [ReceiveEvent]s.
///
/// The poll loop runs on the **current isolate** with `Timer.periodic`; it is
/// cancelled when the subscription is cancelled. On completion the stream emits
/// [ReceiveCompleted] and closes. Errors from the capture or receiver are
/// forwarded with `addError` and the stream closes.
///
/// ```dart
/// final cap = VqrCapture.open(CaptureKind.screen);
/// final rx = VqrReceiver(scheme: Scheme.fast);
/// final sub = receiveFrom(cap, receiver: rx).listen(
///   (e) => print(e),
///   onError: (Object e) => print('failed: $e'),
///   onDone: () { cap.dispose(); },
/// );
/// // later: await sub.cancel();
/// ```
///
/// The caller owns both [cap] and [receiver]; this function never disposes
/// them (so you can still read `rx.missedFrames` etc. after the stream ends).
/// If no [receiver] is supplied an internal one is created and disposed when the
/// stream closes.
Stream<ReceiveEvent> receiveFrom(
  VqrCapture cap, {
  Scheme scheme = Scheme.fast,
  VqrReceiver? receiver,
  Duration poll = const Duration(milliseconds: 80),
  Duration? timeout,
}) {
  final rx = receiver ?? VqrReceiver(scheme: scheme);
  final ownsReceiver = receiver == null;

  Timer? timer;
  Timer? deadline;
  var framesPushed = 0;
  var lastProgress = -1.0;

  late final StreamController<ReceiveEvent> controller;

  void stop() {
    timer?.cancel();
    timer = null;
    deadline?.cancel();
    deadline = null;
  }

  void complete(Uint8List? payload) {
    stop();
    if (payload == null) {
      controller.addError(VqrException(
        'The receiver reported completion but yielded no payload.',
        operation: 'receiveFrom',
      ));
    } else {
      controller.add(ReceiveCompleted(payload));
    }
    if (ownsReceiver) rx.dispose();
    controller.close();
  }

  void tick() {
    try {
      final frame = cap.nextGray();
      if (frame == null) return; // Nothing new; poll again.
      framesPushed++;
      final result = rx.pushGray(frame.width, frame.height, frame.bytes);
      if (result == PushResult.complete) {
        complete(rx.takeData());
        return;
      }
      final p = rx.progress;
      if (p != lastProgress) {
        lastProgress = p;
        controller.add(ReceiveProgress(
          progress: p,
          totalChunks: rx.totalChunks,
          receivedChunks: rx.receivedChunks,
          framesPushed: framesPushed,
        ));
      }
    } on Object catch (e, s) {
      stop();
      if (ownsReceiver) rx.dispose();
      controller.addError(e, s);
      controller.close();
    }
  }

  controller = StreamController<ReceiveEvent>(
    onListen: () {
      timer = Timer.periodic(poll, (_) => tick());
      if (timeout != null) {
        deadline = Timer(timeout, () {
          stop();
          if (ownsReceiver) rx.dispose();
          controller.addError(VqrException(
            'Timed out after ${timeout.inMilliseconds} ms waiting for a '
            'complete transfer.',
            operation: 'receiveFrom',
          ));
          controller.close();
        });
      }
    },
    onCancel: stop,
  );
  return controller.stream;
}
