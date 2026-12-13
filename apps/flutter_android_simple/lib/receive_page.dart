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

  // --- decode worker isolate ------------------------------------------------
  // All per-frame work (Y-plane extraction + native QR decode) runs in a
  // background isolate; the UI isolate only gates and hands over plane
  // bytes, and refreshes the status text at most ~4x/s. That removes the
  // UI freezes and the camera-frame backlog that happened when everything
  // ran on the main isolate.
  ReceivePort? _workerOut;
  SendPort? _workerControl; // UI → worker (channels/stop)
  SendPort? _frameSend;     // UI → worker (frame data)
  bool _workerReady = false;
  /// Worker is still decoding → new frames are dropped (drop-oldest: every
  /// camera frame is a fresh view of the same animation; queued stale frames
  /// only add latency).
  bool _frameBusy = false;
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
      // [_onFrame] is gated on `_frameSend != null && _scanning`, so early
      // frames are ignored, and a failure here still leaves the controller
      // ours to dispose in the catch below.
      await controller.startImageStream(_onFrame);

      _startWorker();
      _camera = controller;
      controller = null; // ownership transferred to the state
      setState(() {
        _scanning = true;
        _scanStart = DateTime.now();
        _warning = null;
        _ingested = 0;
        _framesScanned = 0;
        _frameBusy = false;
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

  /// Starts the decode worker isolate (owns the native receiver — see
  /// [_receiveWorker] for why one worker beats a pool here).
  void _startWorker() {
    _workerOut = ReceivePort()..listen(_onWorkerMessage);
    unawaited(Isolate.spawn(_receiveWorker, <String, Object?>{
      'out': _workerOut!.sendPort,
      'channels': _channels,
    }).then((_) {}).catchError((Object e) {
      _setStatus('Decode worker failed to start: $e');
    }));
  }

  /// Camera callback (UI isolate): keep it CHEAP — gate, then hand the raw
  /// Y plane to the decode worker. If the worker is still decoding the
  /// previous frame, the frame is dropped (drop-oldest).
  void _onFrame(CameraImage image) {
    final send = _frameSend;
    if (send == null || !_workerReady || !_scanning || _received != null) {
      return;
    }
    if (_frameBusy) return; // drop-oldest: never queue stale frames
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
      final plane = image.planes.first; // Y (luma)
      _frameBusy = true;
      send.send(<String, Object?>{
        'type': 'frame',
        'w': image.width,
        'h': image.height,
        'stride': plane.bytesPerRow,
        'ps': plane.bytesPerPixel ?? 1,
        'px': plane.bytes,
      });
    } on Object catch (e) {
      _frameBusy = false;
      _setStatus('Frame handoff failed: $e');
    }
  }

  /// Worker → UI messages: handshake, throttled progress, completion, errors.
  void _onWorkerMessage(dynamic msg) {
    final m = msg as Map<Object?, Object?>;
    switch (m['type'] as String?) {
      case 'ready':
        _workerControl = m['control'] as SendPort;
        _frameSend = m['frames'] as SendPort;
        _workerReady = true;
        break;
      case 'progress':
        _frameBusy = false;
        _framesScanned = m['scanned'] as int;
        _ingested = m['ingested'] as int;
        // Throttle UI updates to ~4 Hz: a setState per camera frame froze
        // the UI alongside the decode work itself.
        final now = DateTime.now();
        final last = _lastUiUpdate;
        if (last != null && now.difference(last).inMilliseconds < 250) return;
        _lastUiUpdate = now;
        if (!mounted) return;
        final p = (m['progress'] as num).toDouble();
        final chunkLen = m['chunkLen'] as int? ?? 0;
        final start = _scanStart;
        // Live data-rate estimate: codes ingested per second since the scan
        // started, plus the wire byte rate (codes/s × chunk size). Both
        // scale with the channel count.
        String rateTxt = '';
        if (start != null) {
          final elSec = now.difference(start).inMilliseconds / 1000;
          if (elSec >= 1) {
            final kbPerSec =
                chunkLen > 0 ? _ingested * chunkLen / 1024 / elSec : null;
            rateTxt = ' · ≈${(_ingested / elSec).toStringAsFixed(1)} codes/s'
                '${kbPerSec != null ? ' · ≈${kbPerSec.toStringAsFixed(1)} KB/s' : ''}';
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
        break;
      case 'complete':
        _frameBusy = false;
        _onCompleteData(m['data'] as Uint8List?, m['name'] as String?);
        break;
      case 'error':
        _frameBusy = false;
        _setStatus('Decode error: ${m['message']}');
        break;
    }
  }

  /// Transfer complete: the worker took the data out of the native receiver
  /// and sent it over. The sender may have encoded a file name into the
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
    // Stop the decode worker: it frees the native receiver itself and exits
    // once its ports are closed.
    final control = _workerControl;
    _workerControl = null;
    _frameSend = null;
    _workerReady = false;
    _frameBusy = false;
    if (control != null) {
      try {
        control.send(<String, Object?>{'type': 'stop'});
      } on Object catch (_) {}
    }
    final out = _workerOut;
    _workerOut = null;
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
                  setState(() => _channels = s.first);
                  // Live-update the worker's ingestion width.
                  try {
                    _workerControl?.send(
                        <String, Object?>{'type': 'channels', 'n': _channels});
                  } on Object catch (_) {}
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
/// Decode worker isolate: owns the [VqrReceiver] and does ALL per-frame work
/// (Y-plane extraction + native multi-code decode), off the UI isolate.
///
/// Why one worker and not a pool of decoders: the native receiver is a
/// sequential fountain-decoding state machine — not thread-safe and not
/// shareable across workers — and QR detection inside a single frame is
/// already fast native code. The bottleneck was that everything ran on the
/// UI isolate (freezing the app and backing up the camera queue). One
/// worker + drop-oldest handoff (UI side) keeps latency minimal; frames are
/// fresh views of the same animation, so a queue of stale frames only adds
/// delay.
void _receiveWorker(Map<Object?, Object?> args) {
  final out = args['out'] as SendPort;
  final control = ReceivePort();
  final frames = ReceivePort();
  out.send(<String, Object?>{
    'type': 'ready',
    'control': control.sendPort,
    'frames': frames.sendPort,
  });

  VqrReceiver? rx;
  try {
    rx = VqrReceiver(scheme: Scheme.fast);
  } on Object catch (e) {
    out.send(<String, Object?>{'type': 'error', 'message': '$e'});
    control.close();
    frames.close();
    return;
  }

  var channels = (args['channels'] as int? ?? 1).clamp(1, 4);
  var scanned = 0;
  /// Total NEW codes ingested (not frames): a single multi-code frame
  /// contributes up to `channels` codes, so counting frames underreported
  /// the 4-channel rate by 4x.
  var ingested = 0;
  var lastChunks = 0;

  frames.listen((dynamic msg) {
    final r = rx;
    if (r == null || msg is! Map) return;
    final m = Map<Object?, Object?>.from(msg);
    PushResult result;
    try {
      final gray = extractYPlane(
        bytes: m['px'] as Uint8List,
        width: m['w'] as int,
        height: m['h'] as int,
        rowStride: m['stride'] as int,
        pixelStride: m['ps'] as int,
      );
      scanned++;
      result = r.pushGrayMulti(m['w'] as int, m['h'] as int, gray, channels);
      // Delta of the receiver's unique-chunk counter = codes actually
      // ingested by THIS frame (duplicates don't move it).
      final chunks = r.receivedChunks;
      if (chunks > lastChunks) {
        ingested += chunks - lastChunks;
        lastChunks = chunks;
      }
    } on Object catch (e) {
      out.send(<String, Object?>{'type': 'error', 'message': '$e'});
      return;
    }
    if (result == PushResult.complete) {
      // Take the payload out here (the receiver lives in this isolate) and
      // hand it to the UI once.
      final name = r.filename;
      final data = r.takeData();
      out.send(
          <String, Object?>{'type': 'complete', 'data': data, 'name': name});
      r.dispose();
      rx = null;
      return;
    }
    out.send(<String, Object?>{
      'type': 'progress',
      'scanned': scanned,
      'ingested': ingested,
      'progress': r.progress,
      'chunkLen': r.chunkLen,
    });
  });

  control.listen((dynamic msg) {
    if (msg is! Map) return;
    if (msg['type'] == 'channels') {
      channels = (msg['n'] as int).clamp(1, 4);
      return;
    }
    if (msg['type'] == 'stop') {
      // Clean shutdown: free the native receiver and close both ports; the
      // isolate exits when its event loop drains.
      rx?.dispose();
      rx = null;
      frames.close();
      control.close();
    }
  });
}
