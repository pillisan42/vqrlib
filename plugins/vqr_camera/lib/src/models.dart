import 'dart:typed_data';

/// Camera + scan configuration for [VqrCameraController.start].
class VqrCameraConfig {
  const VqrCameraConfig({
    this.width = 1920,
    this.height = 1080,
    this.fps = 60,
    this.channels = 4,
    this.scheme = 2,
    this.scanThreads = 3,
  });

  /// Requested analysis resolution (best effort; the device picks the closest
  /// supported one). 1920x1080 is the sweet spot for Medium density; High
  /// density codes need more pixels per module.
  final int width;
  final int height;

  /// Requested AE target fps (best effort, applied via Camera2Interop's
  /// CONTROL_AE_TARGET_FPS_RANGE; devices fall back to their nearest
  /// supported rate). 0 = don't request.
  final int fps;

  /// Number of QR channels the sender uses: 1, 2 or 4. Drives the native grid
  /// split (4 -> 2x2, 2 -> one row, 1 -> none).
  final int channels;

  /// Transfer scheme: 1 = compat, 2 = fast (RaptorQ).
  final int scheme;

  /// Number of native scan worker threads.
  final int scanThreads;

  Map<String, Object?> toMap() => <String, Object?>{
    'width': width,
    'height': height,
    'fps': fps,
    'channels': channels,
    'scheme': scheme,
    'scanThreads': scanThreads,
  };
}

/// One diagnostics tick from the native pipeline (every ~250 ms).
class VqrCameraStats {
  const VqrCameraStats({
    this.received = 0,
    this.total = 0,
    this.progress = 0,
    this.newChunks = 0,
    this.camFps = 0,
    this.scanFps = 0,
    this.avgScanMs = 0,
    this.gridPerScan = 0,
    this.unionPerScan = 0,
    this.frames = 0,
    this.drops = 0,
    this.missed = 0,
    this.foreign = 0,
    this.chunkLen = 0,
    this.res = '',
    this.previewQuarterTurns = -1,
  });

  factory VqrCameraStats.fromMap(Map<Object?, Object?> m) => VqrCameraStats(
    received: _asInt(m['received']),
    total: _asInt(m['total']),
    progress: _asDouble(m['progress']),
    newChunks: _asInt(m['newChunks']),
    camFps: _asDouble(m['camFps']),
    scanFps: _asDouble(m['scanFps']),
    avgScanMs: _asDouble(m['avgScanMs']),
    gridPerScan: _asDouble(m['gridPerScan']),
    unionPerScan: _asDouble(m['unionPerScan']),
    frames: _asInt(m['frames']),
    drops: _asInt(m['drops']),
    missed: _asInt(m['missed']),
    foreign: _asInt(m['foreign']),
    chunkLen: _asInt(m['chunkLen']),
    res: (m['res'] as String?) ?? '',
    previewQuarterTurns: _asInt(m['previewQuarterTurns']),
  );

  /// Quarter turns (clockwise, 0-3) the preview texture needs rotated to
  /// display upright; -1 when unknown. SurfaceProducer buffers arrive in
  /// sensor orientation, so Dart must rotate them.
  final int previewQuarterTurns;

  /// Chunks received so far (deduplicated).
  final int received;
  /// Chunks in the transfer (0 until the first wire arrives).
  final int total;
  /// 0..1 completion fraction.
  final double progress;
  /// New chunks since the previous tick (the receive rate).
  final int newChunks;
  /// Camera frames delivered per second.
  final double camFps;
  /// Scans completed per second.
  final double scanFps;
  /// Average native scan time in ms.
  final double avgScanMs;
  /// Codes per scan found by the grid split.
  final double gridPerScan;
  /// Codes per scan found by the whole-frame union pass.
  final double unionPerScan;
  /// Cumulative camera frames delivered.
  final int frames;
  /// Cumulative frames dropped (scan pool saturated).
  final int drops;
  /// Receiver: frames missed (gaps in the chunk sequence).
  final int missed;
  /// Receiver: foreign QR codes seen (other transfers).
  final int foreign;
  /// Wire chunk size in bytes (0 until the first wire arrives).
  final int chunkLen;
  /// Actual analysis resolution the camera delivers (e.g. "1920x1080").
  final String res;

  static int _asInt(Object? v) => v is int ? v : (v is num ? v.round() : 0);
  static double _asDouble(Object? v) =>
      v is double ? v : (v is num ? v.toDouble() : 0.0);
}

/// A completed transfer: the decoded payload + the sender's filename.
class VqrCompletion {
  const VqrCompletion({required this.payload, required this.filename});

  final Uint8List payload;
  final String filename;
}