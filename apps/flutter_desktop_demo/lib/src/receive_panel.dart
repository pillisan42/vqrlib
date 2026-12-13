/// Receive mode: source picker, live preview, progress, completion panel.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vqrlib/vqrlib.dart';

import 'receive_worker.dart';

class ReceivePanel extends StatefulWidget {
  const ReceivePanel({
    super.key,
    required this.libPath,
    this.initialFilePath,
    this.autoStart = false,
    this.initialKind,
  });

  final String? libPath;

  /// Optional GIF path prefilled into the file picker (used by `--file=` on the
  /// command line and by the widget tests).
  final String? initialFilePath;

  /// Start the poll loop as soon as the panel is built (`--auto-receive`).
  /// Handy for smoke-testing the release binary from a console.
  final bool autoStart;

  /// Capture source selected at startup (`--source=file|screen|clipboard|webcam`).
  final CaptureKind? initialKind;

  @override
  State<ReceivePanel> createState() => _ReceivePanelState();
}

class _ReceivePanelState extends State<ReceivePanel> {
  final ReceiveWorker _worker = ReceiveWorker();
  StreamSubscription<Map<String, Object?>>? _sub;

  CaptureKind _kind = CaptureKind.file;
  Scheme _scheme = Scheme.fast;
  double _pollMs = 80;

  /// QR codes to ingest per captured frame (1, 2 or 4) — multi-channel
  /// senders flash the same loop on several codes; ingest them all.
  int _maxCodes = 1;

  List<String> _cameras = const [];
  int _cameraIndex = 0;
  int _monitor = 0;
  String? _filePath;

  bool _running = false;
  String? _description;
  String? _error;

  double _progress = 0;
  int _totalChunks = -1;
  int _receivedChunks = 0;
  int _framesPushed = 0;
  int _missed = 0;
  int _foreign = 0;

  ui.Image? _preview;
  final List<ui.Image> _retired = [];
  bool _treeDisposed = false;
  int _previewW = 0;
  int _previewH = 0;

  Uint8List? _payload;
  bool _payloadIsText = false;

  /// Sender-suggested file name for the save dialog (null = guess from content).
  String? _receivedName;

  /// Reduce a sender-proposed path to a safe bare file name, or null.
  static String? _sanitizeFileName(String? name) {
    if (name == null || name.isEmpty) return null;
    var bare = name.split(RegExp(r'[\\/]')).last.trim();
    bare = bare.replaceAll(RegExp(r'[\u0000-\u001f<>:"|?*]'), '');
    if (bare.isEmpty || bare == '.' || bare == '..') return null;
    return bare.length > 120 ? bare.substring(bare.length - 120) : bare;
  }
  String _payloadText = '';
  String? _savedPath;

  @override
  void initState() {
    super.initState();
    _filePath = widget.initialFilePath;
    if (widget.initialKind != null) _kind = widget.initialKind!;
    _sub = _worker.events.listen(_onEvent);
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _start());
    }
  }

  void _onEvent(Map<String, Object?> e) {
    switch (e['ev']) {
      case RecvEv.cameras:
        final list = (e['list'] as List).cast<String>();
        if (mounted) setState(() => _cameras = list);
        break;

      case RecvEv.started:
        debugPrint('[vqr] receive: started (${e['description']})');
        if (mounted) {
          setState(() {
            _running = true;
            _error = null;
            _description = e['description'] as String?;
            _progress = 0;
            _totalChunks = -1;
            _receivedChunks = 0;
            _framesPushed = 0;
            _missed = 0;
            _foreign = 0;
            _payload = null;
            _receivedName = null;
            _savedPath = null;
          });
        }
        break;

      case RecvEv.frame:
        final rgba = e['rgba']! as Uint8List;
        final w = e['pw']! as int;
        final h = e['ph']! as int;
        ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, (
          ui.Image img,
        ) {
          if (!mounted) {
            img.dispose();
            return;
          }
          setState(() {
            if (_preview != null) _retired.add(_preview!);
            _preview = img;
            _previewW = w;
            _previewH = h;
          });
          // Retired images are released only once the frame that may still be
          // painting them has finished.
          WidgetsBinding.instance.addPostFrameCallback((_) => _flushRetired());
        });
        break;

      case RecvEv.progress:
        if (mounted) {
          setState(() {
            _progress = e['progress']! as double;
            _totalChunks = e['totalChunks']! as int;
            _receivedChunks = e['receivedChunks']! as int;
            _framesPushed = e['framesPushed']! as int;
            _missed = e['missed']! as int;
            _foreign = e['foreign']! as int;
          });
        }
        break;

      case RecvEv.completed:
        final payload = e['payload']! as Uint8List;
        var isText = true;
        String text = '';
        try {
          text = utf8.decode(payload);
        } on Object catch (_) {
          isText = false;
          text = base64Encode(payload);
        }
        debugPrint(
          '[vqr] receive: COMPLETE ${payload.length} bytes :: '
          '${text.length > 120 ? '${text.substring(0, 120)}…' : text}',
        );
        if (mounted) {
          setState(() {
            _running = false;
            _progress = 1.0;
            _payload = payload;
            _payloadIsText = isText;
            _payloadText = text;
            // Propose the original file name the sender encoded, when there is one.
            _receivedName = _sanitizeFileName(e['filename'] as String?);
            _framesPushed = e['framesPushed']! as int;
            _missed = e['missed']! as int;
            _foreign = e['foreign']! as int;
            if ((e['totalChunks']! as int) > 0) {
              _totalChunks = e['totalChunks']! as int;
              _receivedChunks = _totalChunks;
            }
          });
        }
        break;

      case RecvEv.stopped:
      case RecvEv.reset:
        if (mounted) {
          setState(() {
            _running = false;
            _progress = 0;
            _totalChunks = -1;
            _receivedChunks = 0;
            _framesPushed = e['framesPushed'] as int? ?? 0;
            _payload = null;
            _receivedName = null;
            _savedPath = null;
            if (e['ev'] == RecvEv.reset) {
              _preview = null;
              _description = null;
            }
          });
        }
        break;

      case RecvEv.error:
        debugPrint('[vqr] receive: ERROR ${e['message']}');
        if (mounted) {
          setState(() {
            _running = false;
            _error = e['message'] as String?;
          });
        }
        break;
    }
  }

  Future<void> _start() async {
    String? arg;
    switch (_kind) {
      case CaptureKind.file:
        arg = _filePath;
        if (arg == null) {
          setState(() => _error = 'Pick a .gif file first.');
          return;
        }
        break;
      case CaptureKind.screen:
        arg = _monitor.toString();
        break;
      case CaptureKind.webcam:
        arg = _cameraIndex.toString();
        break;
      case CaptureKind.clipboard:
        arg = null;
        break;
    }
    setState(() {
      _error = null;
      _payload = null;
    });
    await _worker.ensureStarted();
    _worker.start(
      kindCode: _kind.code,
      arg: arg,
      schemeCode: _scheme.code,
      pollMs: _pollMs.round(),
      libPath: widget.libPath,
      maxCodes: _maxCodes,
    );
  }

  void _stop() => _worker.stop();
  void _reset() => _worker.reset();

  Future<void> _pickGif() async {
    final res = await FilePicker.platform.pickFiles(
      dialogTitle: 'Select an encoded GIF',
      type: FileType.custom,
      allowedExtensions: const ['gif'],
    );
    if (res == null || res.files.isEmpty) return;
    final p = res.files.first.path;
    if (p != null && mounted) setState(() => _filePath = p);
  }

  Future<void> _savePayload() async {
    final payload = _payload;
    if (payload == null) return;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Save received payload',
      fileName: _receivedName ??
          (_payloadIsText ? 'received.txt' : 'received.bin'),
    );
    if (path == null) return;
    try {
      await File(path).writeAsBytes(payload);
      if (mounted) setState(() => _savedPath = path);
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'Could not save payload: $e');
    }
  }

  Future<void> _loadCameras() async {
    await _worker.ensureStarted();
    _worker.listCameras(libPath: widget.libPath);
  }

  void _flushRetired() {
    if (_treeDisposed) return;
    for (final img in _retired) {
      img.dispose();
    }
    _retired.clear();
  }

  @override
  void dispose() {
    _treeDisposed = true;
    _sub?.cancel();
    _worker.dispose();
    for (final img in _retired) {
      img.dispose();
    }
    _retired.clear();
    _preview?.dispose();
    _preview = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 400,
          child: Card(
            margin: const EdgeInsets.all(12),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Source', style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _sourceChip(CaptureKind.file, Icons.movie, 'GIF file'),
                      _sourceChip(
                        CaptureKind.clipboard,
                        Icons.content_paste,
                        'Clipboard',
                      ),
                      _sourceChip(
                        CaptureKind.screen,
                        Icons.desktop_windows,
                        'Screen',
                      ),
                      _sourceChip(CaptureKind.webcam, Icons.videocam, 'Webcam'),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _sourceControls(),
                  const Divider(height: 28),
                  Text(
                    'Decoder',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  _labelled(
                    'Scheme (must match the sender)',
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<Scheme>(
                        segments: const [
                          ButtonSegment(
                            value: Scheme.fast,
                            label: Text('fast'),
                            icon: Icon(Icons.bolt),
                          ),
                          ButtonSegment(
                            value: Scheme.compat,
                            label: Text('compat'),
                            icon: Icon(Icons.link),
                          ),
                        ],
                        selected: {_scheme},
                        onSelectionChanged: _running
                            ? null
                            : (s) => setState(() => _scheme = s.first),
                      ),
                    ),
                  ),
                  _labelled(
                    'QR codes per frame',
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<int>(
                        segments: const [
                          ButtonSegment(value: 1, label: Text('1')),
                          ButtonSegment(value: 2, label: Text('2')),
                          ButtonSegment(value: 4, label: Text('4')),
                        ],
                        selected: {_maxCodes},
                        showSelectedIcon: false,
                        onSelectionChanged: _running
                            ? null
                            : (s) => setState(() => _maxCodes = s.first),
                      ),
                    ),
                  ),
                  _slider(
                    'Poll interval',
                    _pollMs,
                    20,
                    300,
                    (v) => setState(() => _pollMs = v),
                    '${_pollMs.round()} ms',
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _running ? _stop : () => _start(),
                          icon: Icon(
                            _running ? Icons.stop_circle : Icons.play_arrow,
                          ),
                          label: Text(_running ? 'Stop' : 'Start receiving'),
                          style: FilledButton.styleFrom(
                            backgroundColor: _running
                                ? Colors.red.shade700
                                : null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      OutlinedButton.icon(
                        onPressed: _reset,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Reset'),
                      ),
                    ],
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.red.shade900.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SelectableText(
                        _error!,
                        style: const TextStyle(color: Colors.redAccent),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  _completionPanel(),
                ],
              ),
            ),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 12, 12, 12),
            child: Card(
              child: Column(
                children: [
                  Expanded(
                    child: Center(
                      child: _preview != null
                          ? Padding(
                              padding: const EdgeInsets.all(16),
                              child: RawImage(
                                image: _preview!,
                                fit: BoxFit.contain,
                              ),
                            )
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.sensors,
                                  size: 96,
                                  color: Colors.grey.shade700,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _running
                                      ? 'Waiting for frames…'
                                      : 'No preview yet',
                                  style: TextStyle(color: Colors.grey.shade500),
                                ),
                              ],
                            ),
                    ),
                  ),
                  _statusBar(),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _sourceChip(CaptureKind k, IconData icon, String label) {
    final selected = _kind == k;
    return ChoiceChip(
      avatar: Icon(
        icon,
        size: 18,
        color: selected ? null : Colors.grey.shade400,
      ),
      label: Text(label),
      selected: selected,
      onSelected: _running
          ? null
          : (_) {
              setState(() => _kind = k);
              if (k == CaptureKind.webcam && _cameras.isEmpty) _loadCameras();
            },
    );
  }

  Widget _sourceControls() {
    switch (_kind) {
      case CaptureKind.file:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Encoded GIF', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: Theme.of(context).dividerColor),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _filePath ?? 'no file selected',
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  onPressed: _running ? null : _pickGif,
                  icon: const Icon(Icons.attach_file),
                  label: const Text('Choose'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Easiest end-to-end demo: Save GIF in Send mode, then load it here.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Colors.grey.shade500,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        );
      case CaptureKind.screen:
        return _labelled(
          'Monitor',
          DropdownButton<int>(
            value: _monitor,
            isExpanded: true,
            items: List.generate(
              4,
              (i) => DropdownMenuItem(value: i, child: Text('Monitor $i')),
            ),
            onChanged: _running
                ? null
                : (v) => setState(() => _monitor = v ?? _monitor),
          ),
        );
      case CaptureKind.webcam:
        return _labelled(
          'Camera',
          Row(
            children: [
              Expanded(
                child: DropdownButton<int>(
                  value: _cameras.isEmpty ? null : _cameraIndex,
                  isExpanded: true,
                  hint: Text(
                    _cameras.isEmpty
                        ? 'no cameras found / not enumerated'
                        : (_cameras.length > _cameraIndex
                              ? _cameras[_cameraIndex]
                              : 'camera $_cameraIndex'),
                  ),
                  items: List.generate(
                    _cameras.length,
                    (i) => DropdownMenuItem(
                      value: i,
                      child: Text(
                        '$i: ${_cameras[i]}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  onChanged: _running
                      ? null
                      : (v) => setState(() => _cameraIndex = v ?? _cameraIndex),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: 'Re-enumerate cameras',
                onPressed: _running ? null : _loadCameras,
                icon: const Icon(Icons.settings_overscan),
              ),
            ],
          ),
        );
      case CaptureKind.clipboard:
        return Text(
          'Polls the clipboard — PrintScreen or copy an image and it gets picked up.',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Colors.grey.shade500),
        );
    }
  }

  Widget _statusBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: _progress.clamp(0.0, 1.0),
              minHeight: 8,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 20,
            runSpacing: 6,
            children: [
              _kv(
                'progress',
                '${(_progress * 100).clamp(0, 100).toStringAsFixed(0)}%',
              ),
              _kv(
                'chunks',
                _totalChunks <= 0
                    ? '$_receivedChunks / ?'
                    : '$_receivedChunks / $_totalChunks',
              ),
              _kv('frames scanned', '$_framesPushed'),
              _kv('missed', '$_missed'),
              _kv('foreign', '$_foreign'),
              if (_preview != null) _kv('preview', '$_previewW×$_previewH'),
              if (_description != null) _kv('source', _description!),
            ],
          ),
        ],
      ),
    );
  }

  Widget _completionPanel() {
    final payload = _payload;
    if (payload == null) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          'Nothing received yet.',
          style: TextStyle(color: Colors.grey.shade500),
        ),
      );
    }
    final preview = _payloadText.length > 800
        ? '${_payloadText.substring(0, 800)}…'
        : _payloadText;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.green.shade900.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.green.shade700),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.check_circle, color: Colors.greenAccent),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Transfer complete · ${payload.length} bytes',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: SingleChildScrollView(
              child: SelectableText(
                preview,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: _payloadIsText ? null : Colors.orange.shade200,
                ),
              ),
            ),
          ),
          if (!_payloadIsText)
            Text(
              '(base64 — not valid UTF-8)',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              FilledButton.icon(
                onPressed: _savePayload,
                icon: const Icon(Icons.save_alt),
                label: const Text('Save to file'),
              ),
              if (_savedPath != null) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _savedPath!,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text('$k: ', style: const TextStyle(color: Colors.grey)),
      Flexible(
        child: Text(
          v,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
    ],
  );

  Widget _labelled(String label, Widget child) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.bodySmall),
        child,
      ],
    ),
  );

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged,
    String suffix,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              Text(
                suffix,
                style: Theme.of(context).textTheme.bodySmall!
                    .copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ),
          Slider(
            value: value,
            min: min,
            max: max,
            onChanged: _running ? null : onChanged,
          ),
        ],
      ),
    );
  }
}
