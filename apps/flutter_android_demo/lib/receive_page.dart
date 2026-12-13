import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
// Flutter 3.50 deprecates flutter/material.dart in favour of
// package:material_ui (which the desktop demo already uses). Migrating this
// app's widget layer is a separate change; until then the deprecation is
// silenced per-import so `flutter analyze` stays clean.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vqrlib/vqrlib.dart';

import 'src/receive_worker.dart';

/// Target decode rate for camera frames (~12/sec). Frames arriving faster are
/// dropped: decoding at full 30 fps is wasteful.
///
/// NOTE: this throttle caps the *rate* only. The actual work — Y-plane
/// de-padding and the native QR decode — happens on the receive worker
/// isolate (`src/receive_worker.dart`), not here.
const int _minPushIntervalMs = 83;

/// How many frame pushes may be outstanding on the worker before new camera
/// frames are dropped instead of queued, so a slow decode cannot grow the
/// isolate message queue without bound.
const int _maxInFlightPushes = 2;

class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key});

  @override
  State<ReceivePage> createState() => _ReceivePageState();
}

class _ReceivePageState extends State<ReceivePage> with WidgetsBindingObserver {
  Scheme _scheme = Scheme.fast;

  /// QR codes to ingest per camera frame (1, 2 or 4). Multi-channel senders
  /// flash the same phase-shifted animation on several codes; ingesting all
  /// readable ones speeds the transfer up (fountain decoding is order-agnostic).
  int _maxCodes = 1;

  /// All decoding happens on this worker isolate; the `VqrReceiver` handle
  /// lives there and never in the widget.
  final ReceiveWorker _worker = ReceiveWorker();
  StreamSubscription<Map<String, Object?>>? _sub;

  CameraController? _camera;
  bool _startingCamera = false;
  String? _status;
  String? _error;

  // Session / pipeline state (mirrors what the worker reported).
  bool _sessionActive = false;

  /// Set while the user wants the camera running, so an app resume can put it
  /// back up (and so an error stop is not undone by the lifecycle handler).
  bool _sessionWanted = false;
  bool _completed = false;
  bool _streamStopping = false;
  int _inFlight = 0;

  // Counters.
  int _framesScanned = 0;
  int _framesDecoded = 0;
  int _framesDropped = 0;
  double _progress = 0;
  int _receivedChunks = 0;
  int _totalChunks = -1;
  int _missedFrames = 0;
  int _foreignFrames = 0;
  String? _lastSkipReason;

  // --- decoder diagnostic view -------------------------------------------
  // `CameraPreview` is the plugin's own render and is NOT what the decoder
  // receives. When a transfer never decodes, the only way to tell a broken
  // luma plane apart from a perfectly good one that is simply too small or
  // too blurry is to look at the exact bytes handed to pushGray().
  ui.Image? _decoderView;
  bool _showDecoderView = false;
  String _decoderVerdict = 'none';
  int _decoderViewSize = 0;

  DateTime? _lastPushAt;

  // Completion.
  Uint8List? _resultBytes;
  String? _resultText;

  /// Sender-suggested file name for the received payload (null = none).
  String? _receivedName;

  /// Reduce a sender-proposed path to a safe bare file name, or null.
  static String? _sanitizeFileName(String? name) {
    if (name == null || name.isEmpty) return null;
    var bare = name.split(RegExp(r'[\\/]')).last.trim();
    bare = bare.replaceAll(RegExp(r'[\u0000-\u001f<>:"|?*]'), '');
    if (bare.isEmpty || bare == '.' || bare == '..') return null;
    return bare.length > 120 ? bare.substring(bare.length - 120) : bare;
  }

  bool get _cameraActive => _camera?.value.isInitialized ?? false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = _worker.events.listen(_onWorkerEvent);
    unawaited(_worker.ensureStarted());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    _sub = null;
    _releaseCamera();
    unawaited(_worker.dispose());
    super.dispose();
  }

  // ---------------------------------------------------------------- lifecycle

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
        // Release the camera; it must be returned to other apps.
        _releaseCamera();
        break;
      case AppLifecycleState.resumed:
        // Reopen if the user had a receive session running (the receiver's
        // state is preserved on the worker isolate).
        if (_sessionWanted && !_completed) {
          unawaited(_startCamera());
        }
        break;
      default:
        break;
    }
  }

  // -------------------------------------------------------- worker -> UI

  void _onWorkerEvent(Map<String, Object?> e) {
    if (!mounted) return;
    final ev = e['ev'];
    if (ev == RecvEv.progress || ev == RecvEv.completed) {
      if (_inFlight > 0) _inFlight--;
    } else if (ev == RecvEv.skipped) {
      if (_inFlight > 0) _inFlight--;
    }

    switch (ev) {
      case RecvEv.started:
        setState(() {
          _sessionActive = true;
          _completed = false;
          _error = null;
        });
        break;

      case RecvEv.progress:
        setState(() {
          _framesDecoded = (e['framesPushed'] as int?) ?? _framesDecoded;
          _progress = (e['progress'] as num?)?.toDouble() ?? _progress;
          _receivedChunks = (e['receivedChunks'] as int?) ?? _receivedChunks;
          _totalChunks = (e['totalChunks'] as int?) ?? _totalChunks;
          _missedFrames = (e['missed'] as int?) ?? _missedFrames;
          _foreignFrames = (e['foreign'] as int?) ?? _foreignFrames;
        });
        break;

      case RecvEv.completed:
        final payload = e['payload'] as Uint8List? ?? Uint8List(0);
        setState(() {
          _completed = true;
          _inFlight = 0;
          _framesDecoded = (e['framesPushed'] as int?) ?? _framesDecoded;
          _progress = 1.0;
          _receivedChunks = (e['receivedChunks'] as int?) ?? _receivedChunks;
          _totalChunks = (e['totalChunks'] as int?) ?? _totalChunks;
          _missedFrames = (e['missed'] as int?) ?? _missedFrames;
          _foreignFrames = (e['foreign'] as int?) ?? _foreignFrames;
          _resultBytes = payload;
          _resultText = _decodeAsText(payload);
          _receivedName = _sanitizeFileName(e['filename'] as String?);
          _status = _receivedName != null
              ? 'Transfer complete ("$_receivedName").'
              : 'Transfer complete.';
        });
        break;

      case RecvEv.skipped:
        // Non-fatal: the worker could not build a luma plane from this frame
        // (wrong format / short buffer). Keep the reason visible so a total
        // failure is not mistaken for "nothing in front of the camera".
        setState(() {
          _lastSkipReason = e['detail'] as String? ??
              e['reason'] as String? ??
              'frame skipped';
        });
        break;

      case RecvEv.frameView:
        if (e['available'] != true) {
          setState(() => _lastSkipReason =
              'decoder view: ${(e['detail'] ?? 'no frame yet')}');
          break;
        }
        final w = e['width'] as int;
        final h = e['height'] as int;
        final gray = e['gray'] as Uint8List;
        // Grayscale -> RGBA8888 so dart:ui can make an image out of it
        // without pulling in a PNG encoder.
        final rgba = Uint8List(w * h * 4);
        for (var i = 0, j = 0; i < gray.length; i++) {
          final v = gray[i];
          rgba[j++] = v;
          rgba[j++] = v;
          rgba[j++] = v;
          rgba[j++] = 255;
        }
        ui.decodeImageFromPixels(
          rgba,
          w,
          h,
          ui.PixelFormat.rgba8888,
          (img) => setState(() {
            _decoderView = img;
            _decoderVerdict = e['verdict'] as String? ?? 'none';
            _decoderViewSize =
                (e['framesPushed'] as int?) ?? _decoderViewSize;
          }),
        );
        break;

      case RecvEv.fileDecoded:
        final payload = e['payload'] as Uint8List? ?? Uint8List(0);
        setState(() {
          _resultBytes = payload;
          _resultText = _decodeAsText(payload);
          _progress = 1.0;
          _status = 'Transfer complete (from file).';
        });
        break;

      case RecvEv.reset:
      case RecvEv.stopped:
        break;

      case RecvEv.error:
        // H-3: a decode/native failure is reported here once, the camera
        // stream is stopped, and the message is shown — instead of the
        // exception escaping into the camera plugin once per frame.
        unawaited(_stopStreamWithError('Decode failed: ${e['message']}'));
        break;
    }
  }

  // ------------------------------------------------------------------- camera

  Future<bool> _ensureCameraPermission() async {
    var status = await Permission.camera.status;
    if (status.isGranted) return true;
    if (status.isPermanentlyDenied) {
      if (mounted) {
        setState(() => _error =
            'Camera permission permanently denied. Enable it in system settings.');
      }
      return false;
    }
    status = await Permission.camera.request();
    if (!status.isGranted) {
      if (mounted) {
        setState(() => _error =
            'Camera permission ${status == PermissionStatus.limited ? "limited" : "denied"} — camera receive unavailable. The GIF file fallback still works.');
      }
      return false;
    }
    return true;
  }

  Future<void> _ensureSession() async {
    await _worker.ensureStarted();
    if (!_sessionActive) {
      _worker.start(scheme: _scheme, maxCodes: _maxCodes);
    } else {
      _worker.reset();
    }
  }

  Future<void> _startCamera() async {
    if (_startingCamera || _cameraActive) return;
    setState(() {
      _startingCamera = true;
      _error = null;
      _status = 'Requesting camera…';
    });
    try {
      final ok = await _ensureCameraPermission();
      if (!ok || !mounted) return;

      await _ensureSession();
      if (!mounted) return;

      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        setState(() => _error = 'No camera available on this device.');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        back,
        ResolutionPreset.medium, // ~720p; plenty for QR decoding
        enableAudio: false,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      _camera = controller;
      _sessionWanted = true;
      setState(() => _status = 'Scanning… point the camera at the animated QR.');

      await controller.startImageStream(_onCameraFrame);
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'Camera failed: $e');
    } finally {
      if (mounted) setState(() => _startingCamera = false);
    }
  }

  /// Camera plugin callback. Runs on the **UI isolate**, so it must stay
  /// cheap: throttle, sanity-check the format, hand the raw plane buffer to
  /// the worker isolate, and never let an exception escape.
  void _onCameraFrame(CameraImage image) {
    if (!mounted || !_sessionActive || _completed) return;
    try {
      _framesScanned++;

      // Throttle: target ~12 decodes/sec; drop faster frames.
      final now = DateTime.now();
      final last = _lastPushAt;
      if (last != null && now.difference(last).inMilliseconds < _minPushIntervalMs) {
        _framesDropped++;
        return;
      }

      if (image.format.group != ImageFormatGroup.yuv420 || image.planes.isEmpty) {
        // Cheap check on the UI isolate; do not ship a frame we know is wrong.
        _framesDropped++;
        _lastSkipReason =
            'camera stream is ${image.format.group.name}, not yuv420';
        return;
      }

      // Back-pressure: if the worker has not caught up, drop the frame rather
      // than growing the message queue.
      if (_inFlight >= _maxInFlightPushes) {
        _framesDropped++;
        return;
      }

      final plane = image.planes.first; // Y
      _lastPushAt = now;
      _inFlight++;
      // No per-pixel work here: the row-by-row de-padding and the QR decode
      // both happen on the worker isolate.
      _worker.pushFrame(
        bytes: plane.bytes,
        width: image.width,
        height: image.height,
        formatGroup: image.format.group.name,
        rowStride: plane.bytesPerRow,
        pixelStride: plane.bytesPerPixel ?? 1,
        maxCodes: _maxCodes,
      );
    } on Object catch (e) {
      // H-3: an exception escaping here would surface as an uncaught async
      // error from the camera plugin — once per frame. Stop the stream and
      // show the error instead.
      unawaited(_stopStreamWithError('Camera frame failed: $e'));
    }
  }

  /// Stops the camera stream after an error and surfaces [message] in the UI.
  Future<void> _stopStreamWithError(String message) async {
    if (_streamStopping) return;
    _streamStopping = true;
    _sessionWanted = false;
    final c = _camera;
    _camera = null;
    try {
      if (c != null && c.value.isInitialized) {
        await c.stopImageStream();
      }
    } on Object catch (_) {
      // Best effort — we are already reporting the underlying failure.
    } finally {
      try {
        await c?.dispose();
      } on Object catch (_) {
        // Ignore double-dispose.
      }
    }
    _streamStopping = false;
    if (mounted) {
      setState(() {
        _error = message;
        _inFlight = 0;
        _status = 'Camera stopped after an error.';
      });
    }
  }

  void _releaseCamera() {
    final c = _camera;
    _camera = null;
    if (c != null && c.value.isInitialized) {
      unawaited(c.dispose());
    }
  }

  // ------------------------------------------------------------------- reset

  void _reset() {
    _worker.reset();
    setState(() {
      _completed = false;
      _inFlight = 0;
      _framesScanned = 0;
      _framesDecoded = 0;
      _framesDropped = 0;
      _progress = 0;
      _receivedChunks = 0;
      _totalChunks = -1;
      _missedFrames = 0;
      _foreignFrames = 0;
      _lastSkipReason = null;
      _lastPushAt = null;
      _resultBytes = null;
      _resultText = null;
      _receivedName = null;
      _status = 'Scanning… point the camera at the animated QR.';
    });
  }

  void _stopCamera() {
    _sessionWanted = false;
    _releaseCamera();
    if (mounted) setState(() => _status = 'Camera stopped.');
  }

  // ------------------------------------------------------------- file fallback

  /// Non-camera fallback for testing / emulators without a camera.
  ///
  /// NOTE: the prebuilt Android `libvqrlib_ffi.so` is compiled with the Rust
  /// `capture` feature OFF, so `VqrCapture.file` (CaptureKind.file) throws on
  /// Android. The one-shot `VqrLib.decodeGifFile` lives in the core (not the
  /// capture feature) and decodes every frame of an animated GIF — that is
  /// what this path uses, executed on the receive worker isolate so a large
  /// file cannot block the UI.
  Future<void> _loadGifFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: 'Pick a vqrlib transfer GIF',
      type: FileType.image,
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.single.path;
    if (path == null) {
      setState(() => _error = 'Selected file has no readable path.');
      return;
    }
    setState(() {
      _status = 'Decoding $path …';
      _error = null;
    });
    try {
      await _worker.ensureStarted();
      _worker.decodeGifFile(path: path, scheme: _scheme);
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'File decode failed: $e');
    }
  }

  String _decodeAsText(Uint8List bytes) {
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } on Object {
      return '(binary, ${bytes.length} bytes — base64: ${base64Encode(bytes)})';
    }
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<Scheme>(
                initialValue: _scheme,
                decoration: const InputDecoration(labelText: 'Scheme'),
                items: const [
                  DropdownMenuItem(value: Scheme.fast, child: Text('fast (RaptorQ)')),
                  DropdownMenuItem(value: Scheme.compat, child: Text('compat (txqr)')),
                ],
                onChanged: _cameraActive
                    ? null
                    : (v) => setState(() {
                          _scheme = v ?? Scheme.fast;
                          // A scheme change invalidates any receive session.
                          _worker.reset();
                          _sessionActive = false;
                          _completed = false;
                        }),
              ),
            ),
            const SizedBox(width: 12),
            FilledButton.tonalIcon(
              onPressed: _loadGifFile,
              icon: const Icon(Icons.gif_box_outlined),
              label: const Text('Load GIF file'),
            ),
          ],
        ),
        const SizedBox(height: 8),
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
              selected: {_maxCodes},
              showSelectedIcon: false,
              // Live-updatable: the count rides along with every pushed frame.
              onSelectionChanged: (s) => setState(() => _maxCodes = s.first),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _maxCodes > 1
                    ? 'Ingesting up to $_maxCodes codes per frame — match the '
                        'sender\'s channel count.'
                    : 'Single-code decoding.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '“Load GIF file” is the camera-less fallback (one-shot decode on the '
          'worker isolate; the Android build has Rust capture compiled out).',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),

        // Camera preview — or, for diagnostics, the exact luma bytes the
        // decoder is being fed.
        AspectRatio(
          aspectRatio: 4 / 3,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: _showDecoderView && _decoderView != null
                ? Container(
                    color: Colors.black,
                    child: InteractiveViewer(
                      maxScale: 8,
                      child: RawImage(
                        image: _decoderView,
                        fit: BoxFit.contain,
                      ),
                    ),
                  )
                : _cameraActive
                    ? CameraPreview(_camera!)
                    : Container(
                        color: Colors.black,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                              _status ?? 'Camera off.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                  height: 1.5),
                            ),
                          ),
                        ),
                      ),
          ),
        ),
        if (_showDecoderView)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'DECODER VIEW — exactly what pushGray() received '
              '(${_decoderView?.width ?? 0}x${_decoderView?.height ?? 0}, '
              'verdict: $_decoderVerdict, frames pushed: $_decoderViewSize).\n'
              'If the QR looks sheared, garbled or absent HERE, the luma plane '
              'is wrong. If it looks sharp here but will not decode, the code '
              'is too small/blurry for the camera.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        const SizedBox(height: 12),

        Row(
          children: [
            FilledButton.icon(
              onPressed: _cameraActive
                  ? _stopCamera
                  : (_startingCamera ? null : _startCamera),
              icon: Icon(_cameraActive ? Icons.stop : Icons.play_arrow),
              label: Text(_cameraActive ? 'Stop camera' : 'Start camera'),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              // Reset must stay available AFTER a transfer completes -- that is
              // exactly when you want to clear the payload and watch for the next
              // one. Gating it on `!_completed` left the app stuck: the frame
              // pump already stops on completion (see _onCameraFrame), so with
              // the button disabled there was no way to resume without
              // restarting the whole camera.
              onPressed: (_sessionActive || _completed) ? _reset : null,
              icon: const Icon(Icons.refresh),
              label: const Text('Reset'),
            ),
          ],
        ),

        if (_sessionActive) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(value: _progress),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            children: [
              Text('frames scanned: $_framesScanned'),
              Text('decoded: $_framesDecoded'),
              Text(_totalChunks > 0
                  ? 'chunks: $_receivedChunks / $_totalChunks'
                  : 'chunks: $_receivedChunks / ?'),
              Text('progress: ${(_progress * 100).toStringAsFixed(1)}%'),
              Text('no-QR frames: $_missedFrames'),
              Text('foreign QR frames: $_foreignFrames'),
              Text('dropped: $_framesDropped'),
            ],
          ),
          const SizedBox(height: 8),
          // Diagnostic: show the exact luma plane the decoder received.
          OutlinedButton.icon(
            onPressed: () {
              if (_showDecoderView) {
                setState(() => _showDecoderView = false);
              } else {
                setState(() => _showDecoderView = true);
                _worker.requestView();
              }
            },
            icon: const Icon(Icons.contrast),
            label: Text(_showDecoderView
                ? 'Back to camera preview'
                : 'Show what the decoder sees'),
          ),
          if (_showDecoderView && _decoderView == null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'No frame captured yet — press while the camera is running.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (_lastSkipReason != null) ...[
            const SizedBox(height: 4),
            Text(
              'last skipped frame: $_lastSkipReason',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],

        if (_error != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              _error!,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onErrorContainer),
            ),
          ),
        ],

        if (_resultBytes != null) ...[
          const SizedBox(height: 16),
          Card(
            color: Theme.of(context).colorScheme.primaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.check_circle,
                          color: Theme.of(context).colorScheme.onPrimaryContainer),
                      const SizedBox(width: 8),
                      Text('Decoded payload — ${_resultBytes!.length} bytes',
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.onPrimaryContainer,
                              fontWeight: FontWeight.bold)),
                    ],
                  ),
                  // Propose the original file name the sender encoded.
                  if (_receivedName != null) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Icon(Icons.description_outlined,
                            size: 16,
                            color: Theme.of(context).colorScheme.onPrimaryContainer),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(_receivedName!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onPrimaryContainer)),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  SelectableText(
                    _resultText ?? '',
                    maxLines: 8,
                    style: TextStyle(color: Theme.of(context).colorScheme.onPrimaryContainer),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}
