import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';

/// Controller for the native vqrlib camera pipeline.
///
/// Lifecycle:
/// 1. [start] — opens the camera; the preview arrives as a [Texture].
/// 2. Put [previewWidget] in the widget tree (an ordinary render object —
///    it positions correctly inside Center/AspectRatio; no platform view).
/// 3. Listen to [statsStream] / [completionStream].
/// 4. [newSession] after a completed transfer, [stop] when done.
class VqrCameraController {
  VqrCameraController([this.config = const VqrCameraConfig()]);

  final VqrCameraConfig config;

  static const MethodChannel _method = MethodChannel('org.vqrlib.camera/method');
  static const EventChannel _events = EventChannel('org.vqrlib.camera/events');

  final StreamController<VqrCameraStats> _stats =
      StreamController<VqrCameraStats>.broadcast();
  final StreamController<VqrCompletion> _completion =
      StreamController<VqrCompletion>.broadcast();

  StreamSubscription<dynamic>? _eventsSub;
  bool _started = false;
  int? _textureId;
  int _previewQuarterTurns = 1;

  /// The camera preview widget: a [Texture] fed by the native CameraX
  /// preview (SurfaceProducer). Texture-backed previews are ordinary Flutter
  /// render objects, so Center/AspectRatio/clipping position them correctly —
  /// hybrid-composition PlatformViews have a long history of being misplaced.
  /// Returns an empty box until [start] has handed back the texture id.
  ///
  /// SurfaceProducer buffers arrive in SENSOR orientation (the camera
  /// transform is not applied to them — same finding as the camera plugin),
  /// so the texture is rotated Dart-side by [previewQuarterTurns] (native
  /// computes it from sensor + display rotation). The inner AspectRatio(4/3)
  /// matches the forced 4:3 preview surface so the image is never stretched;
  /// after the quarter turn it fills the caller's 3/4 portrait box.
  Widget previewWidget() {
    final id = _textureId;
    if (id == null) return const SizedBox.shrink();
    return RotatedBox(
      quarterTurns: _previewQuarterTurns,
      child: AspectRatio(
        aspectRatio: 4 / 3,
        child: Texture(textureId: id),
      ),
    );
  }

  /// Tap-to-focus on the native preview: (x, y) are tap coordinates in the
  /// preview widget's space and (w, h) its size. CameraX converts them to
  /// sensor space (display-rotation aware), so pass the raw widget-local
  /// coordinates.
  Future<void> focusAt(double x, double y, double w, double h) async {
    await _method.invokeMethod<void>('focus', {
      'x': x,
      'y': y,
      'w': w,
      'h': h,
    });
  }

  /// Opens the camera and starts scanning.
  Future<void> start() async {
    if (_started) return;
    _eventsSub ??= _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object e) => debugPrint('vqr_camera event error: $e'),
    );
    final res =
        await _method.invokeMethod<Map<Object?, Object?>>('open', config.toMap());
    _textureId = res?['textureId'] as int?;
    _started = true;
  }

  /// Creates a fresh receive session (call after [completionStream] fires to
  /// receive the next transfer).
  Future<void> newSession() => _method.invokeMethod<bool>('newSession');

  /// Closes the camera and releases the session.
  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    _textureId = null;
    try {
      await _method.invokeMethod<bool>('close');
    } finally {
      await _eventsSub?.cancel();
      _eventsSub = null;
    }
  }

  Future<void> dispose() async {
    await stop();
    await _stats.close();
    await _completion.close();
  }

  /// Diagnostics ticks (~4 Hz): camera/scan fps, chunk progress, drops.
  Stream<VqrCameraStats> get statsStream => _stats.stream;

  /// Fires once per completed transfer.
  Stream<VqrCompletion> get completionStream => _completion.stream;

  void _onEvent(dynamic event) {
    if (event is! Map) return;
    switch (event['event']) {
      case 'stats':
        final stats = VqrCameraStats.fromMap(event);
        if (stats.previewQuarterTurns >= 0 &&
            stats.previewQuarterTurns <= 3) {
          _previewQuarterTurns = stats.previewQuarterTurns;
        }
        _stats.add(stats);
      case 'complete':
        final payload = event['payload'];
        _completion.add(
          VqrCompletion(
            payload: payload is Uint8List ? payload : Uint8List(0),
            filename: (event['filename'] as String?) ?? '',
          ),
        );
      case 'error':
        debugPrint('vqr_camera error: ${event['message']}');
    }
  }
}