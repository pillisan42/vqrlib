/// Receive mode: scan the animated QR codes with the camera, then let the
/// user choose **where to save** the received data (system save dialog,
/// Storage Access Framework — works on Android 10+ without storage
/// permissions).
///
/// Multi-channel: the sender can flash the same phase-shifted animation on
/// 1/2/4 QR codes; the "QR codes per frame" selector ingests up to that many
/// codes from every camera frame, which speeds long transfers up.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vqrlib/vqrlib.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'warning_banner.dart';
import 'yplane.dart';

class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key});

  @override
  State<ReceivePage> createState() => _ReceivePageState();
}

class _ReceivePageState extends State<ReceivePage> {
  CameraController? _camera;
  bool _scanning = false;

  // --- detector pool (parallel scan, sequential ingest) --------------------
  // QR scanning (detect grids + decode wire frames) is a PURE function of
  // the image, so [_detectorCount] isolates scan camera frames in parallel.
  // Ingestion stays sequential: ONE [VqrReceiver] owned by the UI isolate —
  // `push_wire_frame` is microsecond fountain bookkeeping, and the receiver
  // is a single state machine that cannot be shared or merged across
  // isolates. A frame is dropped only when ALL detectors are busy.
  static const int _detectorCount = 3;
  ReceivePort? _poolOut;
  final List<SendPort?> _detectorFrames = List.filled(_detectorCount, null);
  final List<SendPort> _detectorStops = <SendPort>[];
  final List<bool> _detectorBusy = List.filled(_detectorCount, false);
  int _detectorNext = 0; // round-robin start position

  /// The single sequential fountain receiver (UI isolate).
  VqrReceiver? _rx;
  /// Delta baseline for [_ingested]: the receiver's unique-chunk counter.
  int _lastChunks = 0;
  DateTime? _lastUiUpdate;

  /// A [ _startScan] is in flight (button disabled; guards double-taps).
  bool _starting = false;

  /// The in-flight (or last) [ _teardown], awaited by [_startScan] so a new
  /// camera is never opened while the old one is still being released.
  Future<void>? _teardownPending;

  /// Number of QR codes to ingest per camera frame (1, 2 or 4). Multi-channel
  /// senders flash the same phase-shifted animation on several codes; a
  /// receiver scanning them ingests every readable code in the frame, which
  /// speeds the transfer up (fountain decoding is order-agnostic).
  int _channels = 1;

  /// Fast scan mode: high-resolution camera, every camera frame pushed to the
  /// decoder (no throttle), and multi-code ingestion on by default — the
  /// highest-throughput receiving configuration. Matches a sender in Fast
  /// mode (dense v40 codes need the extra resolution); Robust keeps the
  /// conservative ~720p + 80 ms throttle setup.
  bool _fastScan = false;

  /// Non-null while a "this will take a long time" warning should show.
  String? _warning;

  /// When the current scan started (for the long-transfer estimate).
  DateTime? _scanStart;

  /// Screen-on tracking for [ _updateWakelock].
  bool _wakelockOn = false;

  bool _saving = false;
  String _status = 'Press START SCAN, then point the camera at the sender.';
  Uint8List? _received;
  String _receivedName = 'received.bin';

  /// Simple throttle: at most one decode attempt per ~80 ms.
  DateTime? _lastPushAt;
  int _framesScanned = 0;

  /// Codes actually ingested (not blank/foreign frames) — the basis for the
  /// live data-rate estimate shown next to the frame count.
  int _ingested = 0;

  /// Diagnostics for the status line: camera frames delivered while
  /// scanning, frames dropped because all detectors were busy, accumulated
  /// detector scan time (µs), and codes found by the grid-split vs the
  /// whole-frame union pass. Together with [_framesScanned] they show
  /// WHERE the bottleneck is — capture fps, scan throughput, or decode
  /// yield — instead of leaving it to guesswork.
  int _camFrames = 0;
  int _drops = 0;
  int _scanUs = 0;
  int _gridCodes = 0;
  int _unionCodes = 0;

  /// Set in [dispose]: [ _teardownInner] must not setState on a defunct
  /// element (its final setState runs synchronously during dispose when no
  /// camera/receiver cleanup was needed).
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _teardown();
    super.dispose();
  }

  Future<void> _startScan() async {
    // Guard re-entrancy (double tap) and an already-running scan.
    if (_starting || _scanning) return;
    setState(() {
      _starting = true;
      _status = 'Requesting camera permission…';
      _received = null;
    });

    // The controller is a LOCAL until ownership is handed to [_camera] below.
    // Every failure path must dispose it, or a half-initialized controller
    // keeps the camera busy and no later START can ever initialize again.
    CameraController? controller;
    try {
      // Wait for any in-flight teardown so the camera is fully released.
      await _teardownPending;

      final perm = await Permission.camera.request();
      if (!perm.isGranted && !perm.isLimited) {
        _setStatus('Camera permission denied — cannot scan.');
        return;
      }

      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        _setStatus('No camera available on this device.');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      controller = CameraController(
        back,
        // Fast scan: 1080p for dense v40 codes; robust: ~720p is plenty.
        _fastScan ? ResolutionPreset.high : ResolutionPreset.medium,
        enableAudio: false,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        controller = null;
        return;
      }

      // Start the stream BEFORE handing ownership to [_camera]/[_scanning]:
      // [_onFrame] is gated on `_scanning` and a live receiver, so early
      // frames are ignored, and a failure here still leaves the controller
      // ours to dispose in the catch below.
      await controller.startImageStream(_onFrame);

      // One receiver for the whole session; if this throws, the catch below
      // still owns `controller` and disposes it.
      _rx = VqrReceiver(scheme: Scheme.fast);
      _startDetectors();
      _camera = controller;
      controller = null; // ownership transferred to the state
      setState(() {
        _scanning = true;
        _scanStart = DateTime.now();
        _warning = null;
        _ingested = 0;
        _framesScanned = 0;
        _camFrames = 0;
        _drops = 0;
        _scanUs = 0;
        _gridCodes = 0;
        _unionCodes = 0;
        _lastChunks = 0;
        _lastUiUpdate = null;
        _lastPushAt = null;
      });
      _updateWakelock();
      _setStatus('Scanning… point the camera at the animated QR codes.');
    } on Object catch (e) {
      _setStatus('Camera failed: $e');
      // Dispose the half-initialized controller (if any), then full cleanup.
      final zombie = controller;
      controller = null;
      if (zombie != null) {
        try {
          await zombie.dispose();
        } on Object catch (_) {}
      }
      await _teardown();
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  /// Spawns the detector pool (see [_detectorIsolate]).
  void _startDetectors() {
    _detectorFrames.setAll(0, List.filled(_detectorCount, null));
    _detectorBusy.setAll(0, List.filled(_detectorCount, false));
    _detectorNext = 0;
    _poolOut = ReceivePort()..listen(_onPoolMessage);
    for (var i = 0; i < _detectorCount; i++) {
      unawaited(Isolate.spawn(_detectorIsolate, <String, Object?>{
        'out': _poolOut!.sendPort,
        'id': i,
      }).then((_) {}).catchError((Object e) {
        _setStatus('Detector $i failed to start: $e');
      }));
    }
  }

  /// Camera callback (UI isolate): keep it CHEAP — gate, pick a free
  /// detector (round-robin), hand over the raw Y plane. A frame is dropped
  /// only when ALL detectors are busy (drop-oldest: every camera frame is a
  /// fresh view of the same animation; queued stale frames only add latency).
  void _onFrame(CameraImage image) {
    if (!_scanning || _received != null || _rx == null) return;
    _camFrames++;
    if (_detectorFrames.every((s) => s == null)) return; // pool not ready yet
    try {
      if (!_fastScan) {
        // Robust mode: at most one decode attempt per ~80 ms.
        final now = DateTime.now();
        final last = _lastPushAt;
        if (last != null && now.difference(last).inMilliseconds < 80) return;
        _lastPushAt = now;
      }

      if (image.format.group != ImageFormatGroup.yuv420 ||
          image.planes.isEmpty) {
        return;
      }
      var idx = -1;
      for (var k = 0; k < _detectorCount; k++) {
        final i = (_detectorNext + k) % _detectorCount;
        if (!_detectorBusy[i] && _detectorFrames[i] != null) {
          idx = i;
          break;
        }
      }
      if (idx < 0) {
        _drops++; // all detectors busy — drop this frame
        return;
      }
      _detectorNext = (idx + 1) % _detectorCount;
      _detectorBusy[idx] = true;
      final plane = image.planes.first; // Y (luma)
      // Grid-split geometry matching the sender's layout: 4 channels → 2×2,
      // 2 channels → one row split left/right, 1 channel → no grid.
      final gridCols = _channels == 4 ? 2 : (_channels == 2 ? 2 : 0);
      final gridRows = _channels == 4 ? 2 : (_channels == 2 ? 1 : 0);
      _detectorFrames[idx]!.send(<String, Object?>{
        'w': image.width,
        'h': image.height,
        'stride': plane.bytesPerRow,
        'ps': plane.bytesPerPixel ?? 1,
        'px': plane.bytes,
        'max': _channels,
        'cols': gridCols,
        'rows': gridRows,
      });
    } on Object catch (e) {
      for (var i = 0; i < _detectorCount; i++) {
        _detectorBusy[i] = false;
      }
      _setStatus('Frame handoff failed: $e');
    }
  }

  /// Detector → UI messages: handshake, scan results, errors.
  void _onPoolMessage(dynamic msg) {
    final m = msg as Map<Object?, Object?>;
    switch (m['type'] as String?) {
      case 'ready':
        final id = m['id'] as int;
        if (id >= 0 && id < _detectorCount) {
          _detectorFrames[id] = m['frames'] as SendPort;
          _detectorStops.add(m['stop'] as SendPort);
        }
        break;
      case 'scan':
        final id = m['id'] as int;
        if (id >= 0 && id < _detectorCount) _detectorBusy[id] = false;
        _scanUs += (m['ms'] as int?) ?? 0;
        _gridCodes += (m['grid'] as int?) ?? 0;
        _unionCodes += (m['union'] as int?) ?? 0;
        _ingestWires((m['frames'] as List<Object?>).cast<Uint8List>());
        break;
      case 'error':
        final id = m['id'] as int?;
        if (id != null && id >= 0 && id < _detectorCount) {
          _detectorBusy[id] = false;
        }
        _setStatus('Decode error: ${m['message']}');
        break;
    }
  }

  /// Sequentially ingests the wire frames one detector found. The receiver
  /// is order-agnostic, so results arriving out of scan order are fine.
  void _ingestWires(List<Uint8List> wires) {
    final rx = _rx;
    if (rx == null || _received != null) return;
    _framesScanned++;
    for (final w in wires) {
      final PushResult res;
      try {
        res = rx.pushWire(w);
      } on Object catch (e) {
        _setStatus('Decode error: $e');
        return;
      }
      // Delta of the receiver's unique-chunk counter = codes actually
      // ingested by THIS frame (duplicates don't move it).
      final chunks = rx.receivedChunks;
      if (chunks > _lastChunks) {
        _ingested += chunks - _lastChunks;
        _lastChunks = chunks;
      }
      if (res == PushResult.complete) {
        final data = rx.takeData();
        final name = rx.filename;
        _disposeReceiver();
        _onCompleteData(data, name);
        return;
      }
    }
    _updateScanStatus();
  }

  /// Throttled (~4 Hz) status refresh — a setState per camera frame froze
  /// the UI alongside the decode work itself.
  void _updateScanStatus() {
    final rx = _rx;
    if (rx == null) return;
    final now = DateTime.now();
    final last = _lastUiUpdate;
    if (last != null && now.difference(last).inMilliseconds < 250) return;
    _lastUiUpdate = now;
    if (!mounted) return;
    final p = rx.progress;
    final chunkLen = rx.chunkLen;
    final start = _scanStart;
    // Live data-rate estimate: codes ingested per second since the scan
    // started, plus the wire byte rate (codes/s × chunk size).
    String rateTxt = '';
    if (start != null) {
      final elSec = now.difference(start).inMilliseconds / 1000;
      if (elSec >= 1) {
        final kbPerSec =
            chunkLen > 0 ? _ingested * chunkLen / 1024 / elSec : null;
        // Bottleneck diagnostics: capture fps (what the camera delivers),
        // scan throughput + average scan time (detector pool capacity),
        // grid yield per scan (decode quality), and the drop rate (frames
        // discarded because all detectors were busy).
        final scans = _framesScanned;
        final camFps = _camFrames / elSec;
        final scanPerSec = scans / elSec;
        final avgMs = scans > 0 ? _scanUs / 1000 / scans : 0.0;
        final gridPerScan = scans > 0 ? _gridCodes / scans : 0.0;
        final dropPct = _camFrames > 0 ? 100.0 * _drops / _camFrames : 0.0;
        // The union pass only shows up when the grid came up empty
        // (layout mismatch or total miss) — surface its yield too.
        final unionTxt = _unionCodes > 0 && scans > 0
            ? ' · union ${(_unionCodes / scans).toStringAsFixed(1)}/scan'
            : '';
        rateTxt = ' · ≈${(_ingested / elSec).toStringAsFixed(1)} codes/s'
            '${kbPerSec != null ? ' · ≈${kbPerSec.toStringAsFixed(1)} KB/s' : ''}'
            '\n  cam ${camFps.toStringAsFixed(0)}/s · scan ${scanPerSec.toStringAsFixed(0)}/s'
            ' ${avgMs.toStringAsFixed(0)}ms · grid ${gridPerScan.toStringAsFixed(1)}/scan'
            '$unionTxt · drop ${dropPct.toStringAsFixed(0)}%';
      }
    }
    setState(() {
      _status = 'Scanning… ${(p * 100).toStringAsFixed(0)}% '
          '($_framesScanned frames$rateTxt)';
      // Long-transfer warning: once a few percent is in, extrapolate
      // the total time; past ~30 s, tell the user to keep scanning.
      if (start != null && p > 0.02 && _warning == null) {
        final elapsedSec = now.difference(start).inMilliseconds / 1000;
        final totalSec = elapsedSec / p;
        if (totalSec > 30) {
          final est = totalSec >= 60
              ? '${(totalSec / 60).toStringAsFixed(1)} min'
              : '${totalSec.round()} s';
          _warning = 'Large transfer — roughly $est total. '
              'Keep the camera steady and the phone awake.';
        }
      }
    });
  }

  /// Frees the native receiver exactly once (teardown, completion, errors).
  void _disposeReceiver() {
    final rx = _rx;
    _rx = null;
    if (rx != null) {
      try {
        rx.dispose();
      } on Object catch (_) {}
    }
  }

  /// Transfer complete: the data came straight out of the native receiver. The sender may have encoded a file name into the
  /// transfer; propose it in the save dialog (fall back to a guessed name).
  void _onCompleteData(Uint8List? data, String? suggestedRaw) {
    final suggested = _sanitizeFileName(suggestedRaw);
    if (data == null) {
      _setStatus('Transfer completed but no data was returned.');
      return;
    }
    _teardown();
    setState(() {
      _received = data;
      if (suggested != null) {
        _receivedName = suggested;
      } else {
        // Guess a friendly name: text payloads get .txt, everything else .bin.
        final asText = String.fromCharCodes(data.take(64).toList());
        final looksText = data.length < 4096 &&
            data.every((b) => b == 9 || b == 10 || b == 13 || b >= 32);
        _receivedName = looksText && asText.isNotEmpty
            ? 'received.txt'
            : 'received.bin';
      }
      _status = suggested != null
          ? 'Received ${data.length} bytes ("$suggested"). Choose where to save it.'
          : 'Received ${data.length} bytes. Choose where to save it.';
    });
    // Offer the save dialog straight away; the user picks the location.
    unawaited(_saveDialog());
  }

  /// Turn file_picker's Android return value into something meaningful.
  ///
  /// The plugin returns `Uri.path` of the SAF content URI (see
  /// FilePickerDelegate.saveFile → `finishWithSuccess(newUri.path)`), e.g.
  /// `/document/primary:Download/x.png` or the opaque `/document/58`. Only
  /// the `primary:` (external storage) form can be mapped back to a real
  /// filesystem path; opaque provider ids (Downloads `msf:…`, numeric ids,
  /// cloud providers) have no path representation at all.
  /// Full status line for a successful save. file_picker returns the SAF
  /// content URI's `Uri.path` (e.g. `/document/primary:Download/x.png` or
  /// the opaque `/document/58`); only the `primary:` (external storage)
  /// form maps back to a real filesystem path.
  static String _saveStatus(String returned) {
    final m = RegExp(r'^/document/(.+)$').firstMatch(returned);
    if (m != null) {
      final id = Uri.decodeComponent(m.group(1)!);
      if (id.startsWith('primary:')) {
        final rel = id.substring('primary:'.length);
        return 'Saved to: ${rel.isEmpty ? '/storage/emulated/0' : '/storage/emulated/0/$rel'}';
      }
      // Opaque provider id (Downloads `msf:…`, numeric ids, cloud
      // providers): SAF gives no path representation, and Flutter has no
      // content-resolver API to look the document up, so be honest about it.
      return 'Saved via the system picker — SAF does not expose the full path.';
    }
    return 'Saved to: $returned';
  }

  /// Reduce a sender-proposed path to a safe bare file name, or null.
  static String? _sanitizeFileName(String? name) {
    if (name == null || name.isEmpty) return null;
    var bare = name.split(RegExp(r'[\\/]')).last.trim();
    bare = bare.replaceAll(RegExp(r'[\u0000-\u001f<>:"|?*]'), '');
    if (bare.isEmpty || bare == '.' || bare == '..') return null;
    return bare.length > 120 ? bare.substring(bare.length - 120) : bare;
  }

  Future<void> _saveDialog() async {
    final data = _received;
    if (data == null || _saving) return;
    setState(() => _saving = true);
    try {
      // On Android 10+ this opens the system SAF dialog, so the user picks
      // the location; the plugin writes the bytes there. No storage
      // permission required.
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save received file',
        fileName: _receivedName,
        bytes: data,
      );
      if (path == null) {
        _setStatus('Save cancelled. Press SAVE FILE to try again.');
      } else {
        _setStatus(_saveStatus(path));
      }
    } on Object catch (e) {
      _setStatus('Save failed: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Stops the camera and frees the receiver. Every step is independently
  /// guarded: one failing dispose must not skip the others (a skipped
  /// [VqrReceiver.dispose] or camera release is exactly how "STOP works but
  /// START never works again" bugs are born). The future is tracked so
  /// [_startScan] can wait for the camera to be fully released.
  Future<void> _teardown() {
    final pending = _teardownInner();
    _teardownPending = pending;
    return pending;
  }

  Future<void> _teardownInner() async {
    _scanning = false;
    _scanStart = null;
    _warning = null;
    _updateWakelock();
    final camera = _camera;
    _camera = null;
    if (camera != null) {
      try {
        await camera.stopImageStream();
      } on Object catch (_) {}
      try {
        await camera.dispose();
      } on Object catch (_) {}
    }
    // Stop the detector pool and free the receiver. Every step is guarded
    // independently: one failing dispose must not skip the others.
    _disposeReceiver();
    for (final stop in _detectorStops) {
      try {
        stop.send(<String, Object?>{'type': 'stop'});
      } on Object catch (_) {}
    }
    _detectorStops.clear();
    _detectorFrames.setAll(0, List.filled(_detectorCount, null));
    _detectorBusy.setAll(0, List.filled(_detectorCount, false));
    _detectorNext = 0;
    final out = _poolOut;
    _poolOut = null;
    if (out != null) {
      out.close();
    }
    // Refresh the button/preview immediately — without this the UI keeps
    // showing STOP SCAN and a preview of a disposed controller.
    if (mounted && !_disposed) {
      setState(() {
        _status = _received != null
            ? _status
            : 'Scan stopped — press START SCAN to resume.';
      });
    }
  }

  /// Keep the screen awake while scanning — long transfers must not be
  /// interrupted by the display sleeping mid-scan.
  void _updateWakelock() {
    final want = _scanning;
    if (want == _wakelockOn) return;
    _wakelockOn = want;
    unawaited(want ? WakelockPlus.enable() : WakelockPlus.disable());
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  // Disabled while a start is in flight (camera opening);
                  // STOP remains available at all times.
                  onPressed: _scanning
                      ? _teardown
                      : (_starting ? null : _startScan),
                  icon: Icon(_scanning
                      ? Icons.stop
                      : (_starting ? Icons.hourglass_top : Icons.play_arrow)),
                  label: Text(_scanning
                      ? 'STOP SCAN'
                      : (_starting ? 'STARTING…' : 'START SCAN')),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _received == null || _saving ? null : _saveDialog,
                  icon: const Icon(Icons.save_alt),
                  label: const Text('SAVE FILE…'),
                ),
              ),
            ],
          ),
          if (_warning != null) ...[
            const SizedBox(height: 8),
            WarningBanner(text: _warning!),
          ],
          Row(
            children: [
              const Text('Scan mode:'),
              const SizedBox(width: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Robust')),
                  ButtonSegment(value: true, label: Text('Fast')),
                ],
                selected: {_fastScan},
                showSelectedIcon: false,
                onSelectionChanged: _scanning || _starting
                    ? null
                    : (s) => setState(() {
                          _fastScan = s.first;
                          // Fast scan wants every code it can see; robust
                          // keeps the single-code throttle setup.
                          _channels = _fastScan ? 4 : 1;
                        }),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _fastScan
                      ? '1080p, every frame decoded, up to 4 codes/frame.'
                      : '~720p, ~12 decodes/s.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          Row(
            children: [
              const Text('QR codes per frame:'),
              const SizedBox(width: 12),
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 1, label: Text('1')),
                  ButtonSegment(value: 2, label: Text('2')),
                  ButtonSegment(value: 4, label: Text('4')),
                ],
                selected: {_channels},
                showSelectedIcon: false,
                onSelectionChanged: (s) {
                  // Detectors read this per frame (max codes to take from
                  // each image), so the change applies live with no control
                  // message.
                  setState(() => _channels = s.first);
                },
              ),
            ],
          ),
          // Helper text goes BELOW the selector — beside it, the long
          // sentence wraps and eats a lot of vertical height.
          if (_channels > 1) ...[
            const SizedBox(height: 4),
            Text(
              'Ingesting up to $_channels codes per frame — '
              'match the sender\'s channel count.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 12),
          Expanded(
            child: Center(
              child: _scanning && _camera != null && _camera!.value.isInitialized
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: AspectRatio(
                        aspectRatio: 3 / 4,
                        child: CameraPreview(_camera!),
                      ),
                    )
                  : Text(
                      _status,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.grey),
                    ),
            ),
          ),
          if (_scanning)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          if (!_scanning && _received != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}
/// Detector isolate: scans camera frames (Y-plane extraction + native
/// multi-code QR scan) and returns the wire frames found. PURE function —
/// it holds no receiver state — so [_detectorCount] of these run in
/// parallel; the UI isolate ingests their results sequentially into the
/// single [VqrReceiver] (fountain ingestion is order-agnostic and cheap).
void _detectorIsolate(Map<Object?, Object?> args) {
  final out = args['out'] as SendPort;
  final id = args['id'] as int;
  final stop = ReceivePort();
  final frames = ReceivePort();
  out.send(<String, Object?>{
    'type': 'ready',
    'id': id,
    'frames': frames.sendPort,
    'stop': stop.sendPort,
  });

  frames.listen((dynamic msg) {
    if (msg is! Map) return;
    final m = Map<Object?, Object?>.from(msg);
    try {
      final t0 = DateTime.now().microsecondsSinceEpoch;
      final gray = extractYPlane(
        bytes: m['px'] as Uint8List,
        width: m['w'] as int,
        height: m['h'] as int,
        rowStride: m['stride'] as int,
        pixelStride: m['ps'] as int,
      );
      final w = m['w'] as int;
      final h = m['h'] as int;
      final mx = m['max'] as int? ?? 4;
      final maxCodes = mx < 1 ? 1 : (mx > 4 ? 4 : mx);
      final wires = <Uint8List>[];
      var gridCodes = 0;
      var unionCodes = 0;
      // Grid-split scan first: per-cell single-code scans recover grid
      // layouts (2x2) that defeat the whole-image multi-code detector.
      final cols = m['cols'] as int? ?? 0;
      final rows = m['rows'] as int? ?? 0;
      if (cols > 1 || rows > 1) {
        final g = scanGrayGrid(gray, w, h, cols: cols, rows: rows);
        wires.addAll(g);
        gridCodes = g.length;
      }
      // Whole-frame pass ONLY when the grid came up completely empty: a
      // partial grid hit means the split is aligned, and on a 2x2 layout
      // the whole-image multi-code detector adds ~nothing (it decodes only
      // ~1 of 4) while costing 2-4x the time. Grid==0 means a layout
      // mismatch (e.g. an old one-row sender) or a total miss — then the
      // union pass is worth its cost.
      if (wires.isEmpty) {
        final u = scanGrayMulti(gray, w, h, maxCodes: maxCodes);
        wires.addAll(u);
        unionCodes = u.length;
      }
      final ms = (DateTime.now().microsecondsSinceEpoch - t0) ~/ 1000;
      out.send(<String, Object?>{
        'type': 'scan',
        'id': id,
        'frames': wires,
        'ms': ms,
        'grid': gridCodes,
        'union': unionCodes,
      });
    } on Object catch (e) {
      out.send(
          <String, Object?>{'type': 'error', 'id': id, 'message': '$e'});
    }
  });

  stop.listen((dynamic msg) {
    if (msg is Map && msg['type'] == 'stop') {
      // Clean shutdown: close both ports; the isolate exits when its event
      // loop drains.
      frames.close();
      stop.close();
    }
  });
}
