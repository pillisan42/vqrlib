/// Send mode: payload + encoder controls on the left, animated QR on the right.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vqrlib/vqrlib.dart';

import 'send_worker.dart';

class SendPanel extends StatefulWidget {
  const SendPanel({super.key, required this.libPath, this.autoStart = false});

  /// Explicit native library path (or null = let the resolver find it).
  final String? libPath;

  /// Start the send loop as soon as the panel is built (`--auto-send`);
  /// used to smoke-test the release binary from a console.
  final bool autoStart;

  @override
  State<SendPanel> createState() => _SendPanelState();
}

class _SendPanelState extends State<SendPanel> {
  final SendWorker _worker = SendWorker();
  StreamSubscription<Map<String, Object?>>? _sub;

  final TextEditingController _text = TextEditingController(
    text: 'Hello from vqrlib — Flutter desktop demo.',
  );

  Uint8List? _filePayload;
  String? _fileName;

  Scheme _scheme = Scheme.fast;
  double _chunkLen = 80;
  double _redundancy = 1.0;
  EcLevel _ec = EcLevel.medium;
  double _fps = 12;
  double _scale = 6;
  bool _brotli = false; // brotli envelope compression (button in Encoder section)

  bool _running = false;
  bool _busy = false;
  int _frameIndex = 0;
  int _frameCount = 0;
  int _loopMs = 0;
  int _wireBytes = 0;
  int _payloadBytes = 0;
  String? _error;
  String? _lastGifPath;

  Uint8List get _payload =>
      _filePayload ?? Uint8List.fromList(utf8.encode(_text.text));

  EncodeConfig get _config => EncodeConfig(
    scheme: _scheme,
    chunkLen: _chunkLen.round(),
    redundancy: _redundancy,
    ecLevel: _ec,
    scale: _scale.round(),
    quietZone: 4,
    fps: _fps.round(),
    brotli: _brotli,
    // When a file is loaded, its name travels in the transfer so the
    // receiver can propose the original name when saving.
    filename: _fileName,
  );

  @override
  void initState() {
    super.initState();
    _wire();
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _start());
    }
  }

  void _wire() {
    _sub = _worker.events.listen(_onEvent);
  }

  void _onEvent(Map<String, Object?> e) {
    if (!mounted) return;
    setState(() {
      switch (e['ev']) {
        case SendEv.started:
          debugPrint(
            '[vqr] send: ${e['frameCount']} frames, '
            '${e['loopDurationMs']} ms loop, ${e['wirePayloadLen']} wire bytes',
          );
          _busy = false;
          _running = true;
          _error = null;
          _frameIndex = 0;
          _frameCount = e['frameCount']! as int;
          _loopMs = e['loopDurationMs']! as int;
          _wireBytes = e['wirePayloadLen']! as int;
          _payloadBytes = e['payloadLen']! as int;
          break;
        case SendEv.frame:
          debugPrint(
            '[vqr] send: frame ${(e['index']! as int) + 1}/$_frameCount',
          );
          _frameIndex = e['index']! as int;
          _frame = Uint8List.fromList(e['png']! as Uint8List);
          break;
        case SendEv.stopped:
          _running = false;
          _busy = false;
          _frame = null;
          _frameIndex = 0;
          break;
        case SendEv.gif:
          _busy = false;
          _gif = Uint8List.fromList(e['bytes']! as Uint8List);
          break;
        case SendEv.error:
          debugPrint('[vqr] send: ERROR ${e['message']}');
          _busy = false;
          _running = false;
          _error = e['message'] as String?;
          break;
      }
    });
    if (e['ev'] == SendEv.gif && _gif != null) {
      _flushGif();
    }
  }

  Uint8List? _frame;
  Uint8List? _gif;

  Future<void> _start() async {
    final payload = _payload;
    if (payload.isEmpty) {
      setState(
        () => _error = 'Payload is empty — type some text or load a file.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _lastGifPath = null;
    });
    await _worker.ensureStarted();
    _worker.start(payload: payload, config: _config, libPath: widget.libPath);
  }

  void _stop() {
    _worker.stop();
  }

  Future<void> _saveGif() async {
    final payload = _payload;
    if (payload.isEmpty) {
      setState(
        () => _error = 'Payload is empty — type some text or load a file.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    await _worker.ensureStarted();
    _worker.requestGif(
      payload: payload,
      config: _config,
      libPath: widget.libPath,
    );
  }

  Future<void> _flushGif() async {
    final bytes = _gif;
    if (bytes == null) return;
    _gif = null;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Save animated GIF',
      fileName: 'vqr-transfer.gif',
      type: FileType.custom,
      allowedExtensions: const ['gif'],
    );
    if (path == null) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    try {
      await File(path).writeAsBytes(bytes);
      if (mounted) {
        setState(() {
          _busy = false;
          _lastGifPath = path;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Could not write GIF: $e';
        });
      }
    }
  }

  Future<void> _loadFile() async {
    final res = await FilePicker.platform.pickFiles(withData: true);
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;
    final bytes = f.bytes ?? await File(f.path!).readAsBytes();
    if (!mounted) return;
    setState(() {
      _filePayload = bytes;
      _fileName = f.name;
      _error = null;
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _worker.dispose();
    _text.dispose();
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
                  Text(
                    'Payload',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _text,
                    enabled: !_running,
                    minLines: 3,
                    maxLines: 6,
                    decoration: const InputDecoration(
                      labelText: 'Text to send',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (_) {
                      if (_filePayload != null) {
                        setState(() {
                          _filePayload = null;
                          _fileName = null;
                        });
                      }
                    },
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: _running ? null : _loadFile,
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Load file'),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _fileName == null
                            ? Text(
                                '${_payload.length} bytes (text)',
                                style: Theme.of(context).textTheme.bodySmall,
                              )
                            : Text(
                                '${_fileName!} · ${_filePayload!.length} B',
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                      ),
                    ],
                  ),
                  const Divider(height: 28),
                  Text(
                    'Encoder',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  _labelled(
                    'Scheme',
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<Scheme>(
                        segments: const [
                          ButtonSegment(
                            value: Scheme.fast,
                            label: Text('fast (RaptorQ)'),
                            icon: Icon(Icons.bolt),
                          ),
                          ButtonSegment(
                            value: Scheme.compat,
                            label: Text('compat (txqr)'),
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
                  _slider(
                    'Chunk length',
                    _chunkLen,
                    16,
                    256,
                    (v) => setState(() => _chunkLen = v),
                    '${_chunkLen.round()} B',
                  ),
                  _slider(
                    'Redundancy',
                    _redundancy,
                    0.5,
                    3.0,
                    (v) => setState(() => _redundancy = v),
                    '${_redundancy.toStringAsFixed(1)}×',
                  ),
                  _labelled(
                    'EC level',
                    DropdownButton<EcLevel>(
                      value: _ec,
                      isExpanded: true,
                      items: EcLevel.values
                          .map(
                            (e) => DropdownMenuItem(
                              value: e,
                              child: Text(e.label),
                            ),
                          )
                          .toList(),
                      onChanged: _running
                          ? null
                          : (v) => setState(() => _ec = v ?? _ec),
                    ),
                  ),
                  _slider(
                    'FPS',
                    _fps,
                    2,
                    30,
                    (v) => setState(() => _fps = v),
                    '${_fps.round()} fps',
                  ),
                  _slider(
                    'Image scale',
                    _scale,
                    2,
                    12,
                    (v) => setState(() => _scale = v),
                    '${_scale.round()} px/module',
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Text(
                          'Compression',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(width: 12),
                        FilterChip(
                          label: const Text('Brotli'),
                          selected: _brotli,
                          onSelected: _running
                              ? null
                              : (v) => setState(() => _brotli = v),
                          avatar: Icon(
                            _brotli ? Icons.compress : Icons.compress_outlined,
                            size: 18,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _brotli
                                ? 'payload brotli-compressed; receiver decompresses automatically'
                                : 'off',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 28),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _busy ? null : (_running ? _stop : _start),
                          icon: Icon(
                            _running ? Icons.stop_circle : Icons.play_arrow,
                          ),
                          label: Text(
                            _running
                                ? 'Stop'
                                : (_busy ? 'Working…' : 'Start sending'),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: _running
                                ? Colors.red.shade700
                                : null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _saveGif,
                          icon: const Icon(Icons.movie_filter),
                          label: const Text('Save GIF'),
                        ),
                      ),
                    ],
                  ),
                  if (_lastGifPath != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Saved: $_lastGifPath',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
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
                      child: _running && _frame != null
                          ? Padding(
                              padding: const EdgeInsets.all(16),
                              child: Image.memory(
                                _frame!,
                                fit: BoxFit.contain,
                                filterQuality: FilterQuality.none,
                                gaplessPlayback: true,
                              ),
                            )
                          : _placeholder(),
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

  Widget _placeholder() => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(Icons.qr_code_2, size: 96, color: Colors.grey.shade700),
      const SizedBox(height: 12),
      Text(
        _busy
            ? 'Encoding transfer…'
            : 'Press “Start sending” to play the QR loop',
        style: TextStyle(color: Colors.grey.shade500),
      ),
    ],
  );

  Widget _statusBar() {
    final loop = _loopMs == 0
        ? '—'
        : '${(_loopMs / 1000).toStringAsFixed(2)} s';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
      ),
      child: DefaultTextStyle(
        style: Theme.of(context).textTheme.bodySmall!,
        child: Wrap(
          spacing: 24,
          runSpacing: 6,
          children: [
            _kv('frame', _running ? '${_frameIndex + 1} / $_frameCount' : '—'),
            _kv('loop', loop),
            _kv('payload', '$_payloadBytes B'),
            _kv('wire', '$_wireBytes B'),
            _kv('scheme', _scheme.wireName),
            _kv('fps', '${_fps.round()}'),
          ],
        ),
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
