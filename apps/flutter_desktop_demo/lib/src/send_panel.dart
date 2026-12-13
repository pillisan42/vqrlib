/// Send mode: payload + encoder controls on the left, animated QR on the right.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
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

  /// Fast mode: `fast_qr` encoder (~12-16x faster), 60 fps, density-selected
  /// QR size. Robust mode keeps the manual sliders below.
  bool _fastMode = false;

  /// Fast-mode QR density: payload bytes per frame (QR version follows).
  /// Tiny = small, easy-to-scan codes; Max = the biggest QR the spec allows
  /// (v40/EC-L, ~2.9 KB per frame). V.high (v30, ~1.7 KB) is the sweet spot
  /// for phone cameras: v20 (High) decodes easily, v40 (Max) needs ~5+ px
  /// per module and usually fails at arm's length — v30 sits between.
  static const List<int> _fastDensityChunks = [150, 400, 800, 1700, 2930];
  static const List<String> _fastDensityLabels = [
    'Tiny', 'Med', 'High', 'V.high', 'Max',
  ];
  int _fastDensity = 4; // Max

  /// Fast-mode animation rate (EncodeConfig.fps and the worker timer).
  int _fastFps = 60;

  /// Number of phase-shifted QR channels played at once (1, 2 or 4).
  int _channels = 1;

  /// Effective fps: fast mode uses the 15/30/60 selector.
  int get _effFps => _fastMode ? _fastFps : _fps.round();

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
    // Fast mode: density-selected chunk, EC-L (most data per frame), 60 fps,
    // fast_qr backend. Robust mode: the manual sliders.
    chunkLen: _fastMode ? _fastDensityChunks[_fastDensity] : _chunkLen.round(),
    redundancy: _redundancy,
    ecLevel: _fastMode ? EcLevel.low : _ec,
    scale: _scale.round(),
    quietZone: 4,
    fps: _fastMode ? _fastFps : _fps.round(),
    brotli: _brotli,
    qrBackend: _fastMode ? QrBackend.fast : null,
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
          // One PNG per channel (phase-shifted); channels == 1 → single PNG.
          _framePngs = (e['pngs'] as List).cast<Uint8List>();
          break;
        case SendEv.stopped:
          _running = false;
          _busy = false;
          _framePngs = const [];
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

  /// One PNG per channel, refreshed every tick (see the send worker).
  List<Uint8List> _framePngs = const [];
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
    _worker.start(
      payload: payload,
      config: _config,
      libPath: widget.libPath,
      channels: _channels,
    );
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
                  _labelled(
                    'Mode',
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(value: false, label: Text('Robust')),
                          ButtonSegment(value: true, label: Text('Fast')),
                        ],
                        selected: {_fastMode},
                        showSelectedIcon: false,
                        onSelectionChanged: _running
                            ? null
                            : (s) => setState(() => _fastMode = s.first),
                      ),
                    ),
                  ),
                  if (_fastMode) ...[
                    _labelled(
                      'Density',
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: SegmentedButton<int>(
                          segments: [
                            for (var i = 0;
                                i < _fastDensityLabels.length;
                                i++)
                              ButtonSegment(
                                  value: i, label: Text(_fastDensityLabels[i])),
                          ],
                          selected: {_fastDensity},
                          showSelectedIcon: false,
                          onSelectionChanged: _running
                              ? null
                              : (s) =>
                                  setState(() => _fastDensity = s.first),
                        ),
                      ),
                    ),
                    _labelled(
                      'FPS',
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: SegmentedButton<int>(
                          segments: const [
                            ButtonSegment(value: 15, label: Text('15')),
                            ButtonSegment(value: 30, label: Text('30')),
                            ButtonSegment(value: 60, label: Text('60')),
                          ],
                          selected: {_fastFps},
                          showSelectedIcon: false,
                          onSelectionChanged: _running
                              ? null
                              : (s) => setState(() => _fastFps = s.first),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        [
                          'Tiny: ~150 B/code (v8) — scans from afar',
                          'Med: ~400 B/code (v13) — balanced',
                          'High: ~800 B/code (v20) — high capacity',
                          'V.high: ~1.7 KB/code (v30) — phone-camera '
                              'sweet spot',
                          'Max: ~2.9 KB/code (v40) — most data per '
                              'code, needs a sharp camera',
                        ][_fastDensity],
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                  _labelled(
                    'QR channels',
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SegmentedButton<int>(
                        segments: const [
                          ButtonSegment(value: 1, label: Text('1')),
                          ButtonSegment(value: 2, label: Text('2')),
                          ButtonSegment(value: 4, label: Text('4')),
                        ],
                        selected: {_channels},
                        showSelectedIcon: false,
                        onSelectionChanged: _running
                            ? null
                            : (s) => setState(() => _channels = s.first),
                      ),
                    ),
                  ),
                  _slider(
                    'Chunk length',
                    _chunkLen,
                    16,
                    256,
                    _fastMode ? null : (v) => setState(() => _chunkLen = v),
                    _fastMode
                        ? 'density selector above'
                        : '${_chunkLen.round()} B',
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
                    _fastMode ? null : (v) => setState(() => _fps = v),
                    _fastMode
                        ? '$_fastFps fps (fast mode)'
                        : '${_fps.round()} fps',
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
                      child: _running && _framePngs.isNotEmpty
                          ? Padding(
                              padding: const EdgeInsets.all(16),
                              child: _channelGrid(),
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

  /// 1, 2 or 4 phase-shifted channels side by side (channel k is phase-
  /// shifted by k·frameCount/_channels frames — see the send worker).
  ///
  /// Each QR gets a fixed square cell sized to the largest grid that fits the
  /// stage; cells sit exactly [_channelGap] apart. (The old Expanded +
  /// BoxFit.contain layout stretched images across the whole stage and
  /// centred them, leaving hundreds of px of dead space between columns.)
  ///
  /// The gap is wide enough for the dashed separator and the receiver's
  /// midline grid-split tolerance (~±40 px of aiming error, verified in
  /// core/tests/dash_split_probe.rs).
  static const double _channelGap = 28;

  Widget _channelGrid() {
    Widget qr(int k, double size) => SizedBox(
          width: size,
          height: size,
          child: Image.memory(
            _framePngs[k % _framePngs.length],
            fit: BoxFit.contain,
            filterQuality: FilterQuality.none,
            gaplessPlayback: true,
          ),
        );
    if (_channels == 1 || _framePngs.length <= 1) {
      return LayoutBuilder(builder: (context, c) {
        final s = math.min(c.maxWidth, c.maxHeight);
        return Center(child: qr(0, s));
      });
    }
    // 2 channels → one row of 2; 4 channels → a 2×2 grid.
    //
    // A 2×2 grid defeats rqrr's whole-image multi-code detector (~1 of 4
    // codes decode) — the RECEIVER therefore scans it as a grid of
    // single-code cells (scanGrayGrid). The dashed separators mark the cell
    // boundaries: they tell the receiver where the midline split is and
    // help the user aim. They live in the gap strip only, never on the
    // codes, which keeps them from interfering with QR detection.
    final cols = _channels == 4 ? 2 : _channels;
    final rows = (_channels / cols).ceil();
    return LayoutBuilder(builder: (context, c) {
      final cell = math.max(0.0, math.min(
        (c.maxWidth - _channelGap * (cols - 1)) / cols,
        (c.maxHeight - _channelGap * (rows - 1)) / rows,
      ));
      final gridW = cell * cols + _channelGap * (cols - 1);
      final rowWidgets = <Widget>[];
      for (var r = 0; r < rows; r++) {
        rowWidgets.add(Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var k = 0; k < cols; k++) ...[
              if (k > 0)
                _DashSeparator(vertical: true, length: cell, gap: _channelGap),
              qr(r * cols + k, cell),
            ],
          ],
        ));
        if (r < rows - 1) {
          rowWidgets.add(_DashSeparator(
              vertical: false, length: gridW, gap: _channelGap));
        }
      }
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: rowWidgets),
      );
    });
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
            _kv('fps', '$_effFps'),
            if (_channels > 1) _kv('channels', '$_channels'),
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
    ValueChanged<double>? onChanged,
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

/// Dashed separator drawn in the gap between channel codes.
///
/// Two jobs: (1) marks the cell boundary for the receiver's grid split
/// (`scanGrayGrid` splits at the midlines — the dashes sit exactly there),
/// and (2) gives the user a visual guide for aiming the camera. The dashes
/// live in the gap strip only — never on the codes — which is what keeps
/// them from interfering with QR detection (verified in Rust: dashed 2×2 +
/// per-cell single-code scans decode 4/4 at every code scale).
class _DashSeparator extends StatelessWidget {
  const _DashSeparator(
      {required this.vertical, required this.length, required this.gap});

  final bool vertical;
  final double length;
  final double gap;

  static const double thickness = 2;
  static const double on = 10;
  static const double off = 6;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: vertical ? Size(gap, length) : Size(length, gap),
      painter: _DashPainter(
        vertical: vertical,
        length: length,
        gap: gap,
        color: Theme.of(context).colorScheme.onSurface,
      ),
    );
  }
}

class _DashPainter extends CustomPainter {
  const _DashPainter({
    required this.vertical,
    required this.length,
    required this.gap,
    required this.color,
  });

  final bool vertical;
  final double length;
  final double gap;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final half = _DashSeparator.thickness / 2;
    final cross = vertical ? size.width / 2 : size.height / 2;
    var pos = 0.0;
    var on = true;
    while (pos < length) {
      final seg = on ? _DashSeparator.on : _DashSeparator.off;
      final end = (pos + seg).clamp(0.0, length);
      if (on) {
        final rect = vertical
            ? Rect.fromLTRB(cross - half, pos, cross + half, end)
            : Rect.fromLTRB(pos, cross - half, end, cross + half);
        canvas.drawRect(rect, paint);
      }
      pos = end;
      on = !on;
    }
  }

  @override
  bool shouldRepaint(covariant _DashPainter old) =>
      old.vertical != vertical ||
      old.length != length ||
      old.gap != gap ||
      old.color != color;
}
