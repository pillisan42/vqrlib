import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
// Flutter 3.50 deprecates flutter/material.dart in favour of
// package:material_ui (which the desktop demo already uses). Migrating this
// app's widget layer is a separate change; until then the deprecation is
// silenced per-import so `flutter analyze` stays clean.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vqrlib/vqrlib.dart';

import 'src/send_worker.dart';

class SendPage extends StatefulWidget {
  const SendPage({super.key});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  final TextEditingController _payloadCtrl =
      TextEditingController(text: 'Hello from the vqrlib Flutter demo!');

  Scheme _scheme = Scheme.fast;
  int _chunkLen = 100;
  double _redundancy = 0.5;
  int _fps = 12;

  /// Fast mode: `fast_qr` encoder (~12-16x faster), 60 fps, density-selected
  /// QR size. Robust mode keeps the manual chunk/fps controls below.
  bool _fastMode = false;

  /// Fast-mode QR density: payload bytes per frame (QR version follows).
  /// Tiny = small, easy-to-scan codes; Very high = the biggest QR the spec
  /// allows (v40/EC-L, ~2.9 KB per frame — the most data in one code).
  static const List<int> _fastDensityChunks = [150, 400, 800, 1700, 2930];
  static const List<String> _fastDensityLabels = [
    'Tiny', 'Med', 'High', 'V.high', 'Max',
  ];
  int _fastDensity = 4; // Max

  /// Fast-mode animation rate (display timer and EncodeConfig.fps).
  int _fastFps = 60;

  /// Number of phase-shifted QR channels displayed at once (1, 2 or 4).
  /// Channel k shows frame (i + k·frameCount/N) mod frameCount; a receiver
  /// scanning any single channel still gets the complete file.
  int _channels = 1;

  /// Effective animation rate: fast mode uses the 15/30/60 selector.
  int get _effFps => _fastMode ? _fastFps : _fps;

  /// Brotli envelope compression toggle (the "Compress" button below).
  bool _brotli = false;
  /// Name of the attached file, encoded into the transfer so the receiver can
  /// propose the original name when saving. Null for plain-text payloads.
  String? _fileName;

  /// Encoding + PNG pre-rendering happen on this worker isolate; the
  /// `VqrSender` handle lives there and never in the widget.
  final SendWorker _worker = SendWorker();
  StreamSubscription<Map<String, Object?>>? _sub;

  // File payload (takes precedence over the text field when set).
  String? _fileLabel;
  Uint8List? _fileBytes;

  // Send session: the pre-rendered PNG frames delivered by the worker.
  List<Uint8List> _pngs = const [];
  Timer? _timer;
  int _frame = 0;
  int _frameCount = 0;
  int _rendered = 0;
  int _payloadLen = 0;
  int _wireLen = 0;
  int _loopMs = 0;
  bool _preRendering = false;
  String? _error;

  bool get _running => _timer != null && _pngs.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _sub = _worker.events.listen(_onWorkerEvent);
  }

  @override
  void dispose() {
    // No setState here: the element is defunct during dispose.
    _timer?.cancel();
    _timer = null;
    _sub?.cancel();
    _sub = null;
    // Kills the worker isolate, which disposes the native sender.
    unawaited(_worker.dispose());
    _payloadCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: 'Pick a file to send as payload',
    );
    if (result == null || result.files.isEmpty) return;
    final f = result.files.single;
    final path = f.path;
    if (path == null) {
      setState(() => _error = 'Selected file has no readable path.');
      return;
    }
    final bytes = await File(path).readAsBytes();
    if (!mounted) return;
    setState(() {
      _fileLabel = '${f.name} (${bytes.length} bytes)';
      _fileBytes = bytes;
      _fileName = f.name;
      _error = null;
    });
  }

  // -------------------------------------------------------- worker -> UI

  void _onWorkerEvent(Map<String, Object?> e) {
    if (!mounted) return;
    switch (e['ev']) {
      case SendEv.started:
        setState(() {
          _preRendering = true;
          _frameCount = (e['frameCount'] as int?) ?? 0;
          _loopMs = (e['loopDurationMs'] as int?) ?? 0;
          _payloadLen = (e['payloadLen'] as int?) ?? 0;
          _wireLen = (e['wirePayloadLen'] as int?) ?? 0;
          _rendered = 0;
          _error = null;
        });
        break;

      case SendEv.frames:
        final batch = (e['pngs'] as List).cast<Uint8List>();
        final start = (e['startIndex'] as int?) ?? _pngs.length;
        setState(() {
          if (start >= _pngs.length) {
            _pngs = [..._pngs, ...batch];
          } else {
            _pngs = [..._pngs]..insertAll(start, batch);
          }
          _rendered = _pngs.length;
        });
        break;

      case SendEv.preRendered:
        setState(() {
          _preRendering = false;
          _frame = 0;
        });
        _startTimer();
        break;

      case SendEv.stopped:
        _stopTimer();
        setState(() {
          _pngs = const [];
          _frame = 0;
          _rendered = 0;
          _frameCount = 0;
          _preRendering = false;
        });
        break;

      case SendEv.error:
        _stopTimer();
        setState(() {
          _preRendering = false;
          _pngs = const [];
          _error = 'Failed to start: ${e['message']}';
        });
        break;
    }
  }

  void _startTimer() {
    _timer?.cancel();
    final periodMs = (1000 / _effFps).clamp(10, 1000).round();
    _timer = Timer.periodic(Duration(milliseconds: periodMs), (_) {
      if (!mounted || _pngs.isEmpty) return;
      setState(() => _frame = (_frame + 1) % _pngs.length);
    });
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _start() async {
    final payload =
        _fileBytes ?? Uint8List.fromList(utf8.encode(_payloadCtrl.text.trim()));
    if (payload.isEmpty) {
      setState(() => _error = 'Payload is empty.');
      return;
    }
    _stopTimer();
    setState(() {
      _error = null;
      _preRendering = true;
      _pngs = const [];
      _rendered = 0;
      _frameCount = 0;
      _frame = 0;
    });
    try {
      await _worker.ensureStarted();
      // The encode + every PNG render happens on the worker isolate; the UI
      // stays responsive and only blits the frames as they arrive.
      _worker.start(
        payload: payload,
        config: _fastMode
            ? EncodeConfig(
                scheme: _scheme,
                // Density-selected chunk size; fast_qr backend; 60 fps.
                chunkLen: _fastDensityChunks[_fastDensity],
                redundancy: _redundancy,
                fps: _fastFps,
                brotli: _brotli,
                filename: _fileName,
                qrBackend: QrBackend.fast,
                ecLevel: EcLevel.low,
              )
            : EncodeConfig(
                scheme: _scheme,
                chunkLen: _chunkLen,
                redundancy: _redundancy,
                fps: _fps,
                brotli: _brotli,
                filename: _fileName,
              ),
      );
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _preRendering = false;
          _error = 'Failed to start: $e';
        });
      }
    }
  }

  /// The phase-shifted QR for channel [c]: same frame loop, starting at
  /// frame `round(c · frameCount / _channels)` (round, not truncate: with a
  /// short loop integer division could hand two channels the SAME offset
  /// and they would flash duplicate chunks side by side).
  Widget _qrAt(int c) {
    final n = _pngs.length;
    final idx = (_frame + (n * c / _channels).round()) % n;
    return Image.memory(_pngs[idx], fit: BoxFit.contain);
  }

  /// 1, 2 or 4 phase-shifted channels side by side. The multi-channel grids
  /// need a bounded height (they live in a ListView card), hence the fixed
  /// 320 px box with Expanded rows/columns inside.
  ///
  /// 2 channels → one row; 4 channels → a 2×2 grid with DASHED separators.
  /// A 2×2 grid defeats rqrr's whole-image multi-code detector (~1 of 4
  /// codes decode) — the RECEIVER therefore scans it as a grid of
  /// single-code cells (`scanGrayGrid`, see receive_worker). The dashes
  /// mark the cell boundaries for the receiver's midline split and for
  /// aiming; they live in the gap strip only, never on the codes.
  Widget _channelGrid() {
    if (_channels == 1) return _qrAt(0);
    const gap = 28.0;
    if (_channels == 2) {
      return SizedBox(
        height: 320,
        child: Row(
          children: [
            Expanded(child: _qrAt(0)),
            _DashSeparator(vertical: true, length: 320, gap: gap),
            Expanded(child: _qrAt(1)),
          ],
        ),
      );
    }
    // 4 channels → 2×2 grid. Fixed height: the card lives in a ListView,
    // which hands out unbounded height; cells are width-constrained.
    const boxH = 640.0;
    return SizedBox(
      height: boxH,
      child: LayoutBuilder(builder: (context, c) {
        final cell = math.max(
            0.0, math.min((c.maxWidth - gap) / 2, (boxH - gap) / 2));
        final gridW = cell * 2 + gap;
        return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              _qrCell(0, cell),
              _DashSeparator(vertical: true, length: cell, gap: gap),
              _qrCell(1, cell),
            ]),
            _DashSeparator(vertical: false, length: gridW, gap: gap),
            Row(mainAxisSize: MainAxisSize.min, children: [
              _qrCell(2, cell),
              _DashSeparator(vertical: true, length: cell, gap: gap),
              _qrCell(3, cell),
            ]),
          ]),
        );
      }),
    );
  }

  Widget _qrCell(int i, double size) => SizedBox(
        width: size,
        height: size,
        child: _qrAt(i),
      );

  /// User-initiated stop (the Stop button). [dispose] does the same cleanup
  /// without setState.
  void _stop() {
    _stopTimer();
    _worker.stop();
    if (mounted) {
      setState(() {
        _pngs = const [];
        _frame = 0;
        _rendered = 0;
        _frameCount = 0;
        _preRendering = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasFrames = _pngs.isNotEmpty;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _payloadCtrl,
          enabled: !_running && !_preRendering,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Payload text',
            border: OutlineInputBorder(),
            helperText: 'Sent as UTF-8. A picked file replaces this.',
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            FilledButton.tonalIcon(
              onPressed: _running || _preRendering ? null : _pickFile,
              icon: const Icon(Icons.attach_file),
              label: const Text('Attach file…'),
            ),
            if (_fileLabel != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(_fileLabel!,
                    style: Theme.of(context).textTheme.bodySmall,
                    overflow: TextOverflow.ellipsis),
              ),
              IconButton(
                onPressed: _running || _preRendering
                    ? null
                    : () => setState(() {
                          _fileLabel = null;
                          _fileBytes = null;
                          _fileName = null;
                        }),
                icon: const Icon(Icons.close),
                tooltip: 'Clear file',
              ),
            ],
          ],
        ),
        const SizedBox(height: 8),
        FilterChip(
          label: Text(_brotli ? 'Compress (brotli): on' : 'Compress (brotli)'),
          selected: _brotli,
          onSelected: _running || _preRendering
              ? null
              : (v) => setState(() => _brotli = v),
          avatar: Icon(
            _brotli ? Icons.compress : Icons.compress_outlined,
            size: 18,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Robust')),
                ButtonSegment(value: true, label: Text('Fast')),
              ],
              selected: {_fastMode},
              showSelectedIcon: false,
              onSelectionChanged: _running || _preRendering
                  ? null
                  : (s) => setState(() => _fastMode = s.first),
            ),
            if (_fastMode) ...[
              SegmentedButton<int>(
                segments: [
                  for (var i = 0; i < _fastDensityLabels.length; i++)
                    ButtonSegment(value: i, label: Text(_fastDensityLabels[i])),
                ],
                selected: {_fastDensity},
                showSelectedIcon: false,
                onSelectionChanged: _running || _preRendering
                    ? null
                    : (s) => setState(() => _fastDensity = s.first),
              ),
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 15, label: Text('15 fps')),
                  ButtonSegment(value: 30, label: Text('30 fps')),
                  ButtonSegment(value: 60, label: Text('60 fps')),
                ],
                selected: {_fastFps},
                showSelectedIcon: false,
                onSelectionChanged: _running || _preRendering
                    ? null
                    : (s) => setState(() => _fastFps = s.first),
              ),
            ],
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 1, label: Text('1 QR')),
                ButtonSegment(value: 2, label: Text('2 QR')),
                ButtonSegment(value: 4, label: Text('4 QR')),
              ],
              selected: {_channels},
              showSelectedIcon: false,
              onSelectionChanged: _running || _preRendering
                  ? null
                  : (s) => setState(() => _channels = s.first),
            ),
            DropdownButtonFormField<Scheme>(
              initialValue: _scheme,
              decoration: const InputDecoration(labelText: 'Scheme'),
              items: const [
                DropdownMenuItem(value: Scheme.fast, child: Text('fast (RaptorQ)')),
                DropdownMenuItem(value: Scheme.compat, child: Text('compat (txqr)')),
              ],
              onChanged: _running || _preRendering
                  ? null
                  : (v) => setState(() => _scheme = v ?? Scheme.fast),
            ),
            SizedBox(
              width: 120,
              child: TextFormField(
                initialValue: '$_chunkLen',
                enabled: !_running && !_preRendering && !_fastMode,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: 'Chunk len',
                  helperText: _fastMode
                      ? 'fast mode: density selector above'
                      : null,
                ),
                onFieldSubmitted: (s) =>
                    setState(() => _chunkLen = int.tryParse(s.trim()) ?? 100),
              ),
            ),
          ],
        ),
        if (_fastMode)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              [
                'Tiny: ~150 B/code (v8) — scans from afar',
                'Med: ~400 B/code (v13) — balanced',
                'High: ~800 B/code (v20) — high capacity',
                'V.high: ~1.7 KB/code (v30) — phone-camera sweet spot',
                'Max: ~2.9 KB/code (v40) — most data per code, '
                    'needs a sharp camera',
              ][_fastDensity],
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        Slider(
          value: _redundancy,
          min: 0.0,
          max: 2.0,
          divisions: 20,
          label: 'redundancy ${_redundancy.toStringAsFixed(1)}',
          onChanged: _running || _preRendering ? null : (v) => setState(() => _redundancy = v),
        ),
        Slider(
          value: _fps.toDouble(),
          min: 2,
          max: 30,
          divisions: 28,
          label: _fastMode ? '$_fastFps fps (fast mode)' : '$_fps fps',
          onChanged: _running || _preRendering || _fastMode
              ? null
              : (v) => setState(() => _fps = v.round()),
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            FilledButton.icon(
              onPressed: _running || _preRendering ? null : _start,
              icon: const Icon(Icons.play_arrow),
              label: Text(_preRendering ? 'Rendering…' : 'Start'),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: _running ? _stop : null,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
          ],
        ),
        if (_preRendering) ...[
          const SizedBox(height: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(
                value: _frameCount > 0 ? _rendered / _frameCount : null,
              ),
              const SizedBox(height: 4),
              Text(
                'Rendering frames on a worker isolate — $_rendered / '
                '${_frameCount > 0 ? _frameCount : "?"} PNGs',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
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
        if (hasFrames) ...[
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Text('Frame ${_frame + 1} / $_frameCount',
                      style: Theme.of(context).textTheme.titleMedium,
                      textAlign: TextAlign.center),
                  const SizedBox(height: 4),
                  Text(
                    'loop ${(_loopMs / 1000).toStringAsFixed(2)} s · '
                    '$_effFps fps · payload $_payloadLen B → wire '
                    '$_wireLen B',
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 12),
                  Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: _channels == 1 ? 360.0 : 720.0,
                      ),
                      child: _channelGrid(),
                    ),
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
