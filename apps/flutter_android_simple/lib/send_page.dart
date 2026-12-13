/// Send mode: load a file ("what to load"), then flash it as a loop of
/// animated QR codes. Optionally brotli-compress the payload first — the
/// receiver decompresses automatically — and the file name travels in the
/// transfer so the receiver can propose the original name when saving.
///
/// Encoding is heavy (chunking + fountain codes + QR-encoding *every* frame
/// up-front, then PNG-encoding each one), so it runs in a background isolate
/// with progress reporting and a cancel option — the UI never freezes, even
/// for multi-megabyte files.
///
/// **Multi-channel mode:** 1/2/4 QR channels can run side by side. Every
/// channel shows the *same* frame loop, phase-shifted — channel k starts at
/// frame k·frameCount/N (for 2 channels: 0 and ½; for 4: 0, ¼, ½, ¾) and
/// loops through all frames. Since fountain decoding is order-independent,
/// a receiver scanning any single channel still receives the complete file.
///
/// From the **second loop on**, each channel plays the frames in a fresh
/// random order (every frame still plays exactly once per loop), so a
/// multi-QR receiver sees different coverage each loop and picks up the
/// frames it missed the first time around.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:vqrlib/vqrlib.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'warning_banner.dart';

class SendPage extends StatefulWidget {
  const SendPage({super.key});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  Uint8List? _payload; // bytes to send
  String _payloadLabel = 'nothing loaded yet';
  String? _payloadName; // original file name, encoded into the transfer

  bool _compress = false; // brotli compression toggle

  /// Fast mode: `fast_qr` encoder (12-16x faster to encode) and a 60 fps
  /// animation. Robust mode (default) keeps the conservative settings.
  bool _fastMode = false;

  /// Fast-mode QR density: payload bytes per frame (and thus QR version).
  /// Tiny = small, easy-to-scan codes; Max = the biggest QR the spec allows
  /// (v40/EC-L, ~2.9 KB per frame). V.high (v30, ~1.7 KB) is the sweet spot
  /// for phone cameras: v20 (High) decodes easily, v40 (Max) needs ~5+ px
  /// per module and usually fails at arm's length — v30 sits between.
  static const List<int> _fastDensityChunks = [150, 400, 800, 1700, 2930];
  static const List<String> _fastDensityLabels = [
    'Tiny', 'Med', 'High', 'V.high', 'Max',
  ];
  int _fastDensity = 4; // Max (current behaviour)

  /// Fast-mode animation rate (the display timer and EncodeConfig.fps).
  int _fastFps = 60;

  /// Robust (compat/txqr) mode animation rate. 12 fps is the encoder's
  /// comfortable rate; 30 fps is offered for faster devices — the "actual"
  /// line under the preview shows whether encoding keeps up.
  int _robustFps = 12;

  /// Number of phase-shifted QR channels displayed at once (1, 2 or 4).
  int _channels = 1;

  // ---- Prepared animation state (plain data, no native handles) ----------

  /// One [Uint8List] view per frame, all sharing [_pngBuffer].
  /// Decoded frames (see [_decodeFrames]): playback shows these instead of
  /// re-decoding PNG bytes on every animation tick.
  List<ui.Image>? _decoded;
  /// PNG frames, kept only when pre-decoding was skipped for memory reasons
  /// (huge transfers): the on-demand [Image.memory] path then bounds memory
  /// through the image cache, at the cost of playback fps at high density.
  List<Uint8List>? _frames;
  int _frameCount = 0;
  Timer? _timer;

  /// Raw animation tick (never wraps); per-channel display indices are
  /// derived from it (see [_channelFrame]).
  int _frame = 0;
  String _status = '';

  /// Per-channel frame orders used from the SECOND loop on: a random
  /// permutation of every frame, so each loop plays all codes exactly once
  /// but in a different order — multi-QR receivers then see different
  /// coverage on each loop and pick up the frames they missed.
  final Random _rng = Random();
  List<List<int>>? _channelPerm;

  // ---- Encoding (background isolate) --------------------------------------

  bool _preparing = false;
  Isolate? _encodeIsolate;
  ReceivePort? _encodeOut;
  SendPort? _encodeCancel;

  /// Non-null while a "this will take a long time" warning should show.
  String? _warning;

  /// Screen-on tracking for [ _updateWakelock].
  bool _wakelockOn = false;

  /// Bumped on every (re)start/cancel; results from older encodes are
  /// dropped by the generation check in the message listener.
  int _encodeGen = 0;

  bool get _animating => _timer != null;

  @override
  void dispose() {
    _stopAnimation();
    _abortEncode(kill: true);
    _disposeDecoded();
    if (_wakelockOn) {
      _wakelockOn = false;
      unawaited(WakelockPlus.disable());
    }
    super.dispose();
  }

  /// Keep the screen awake while encoding or flashing QR codes — long
  /// transfers must not be interrupted by the display sleeping.
  void _updateWakelock() {
    final want = _preparing || _animating;
    if (want == _wakelockOn) return;
    _wakelockOn = want;
    unawaited(want ? WakelockPlus.enable() : WakelockPlus.disable());
  }

  Future<void> _loadFile() async {
    if (_preparing) return;
    final result = await FilePicker.platform.pickFiles(withData: true);
    if (result == null || result.files.isEmpty) return;
    final f = result.files.first;
    final bytes = f.bytes;
    if (bytes == null || bytes.isEmpty) {
      _setStatus('Could not read ${f.name}.');
      return;
    }
    _stopAnimation();
    _abortEncode();
    _disposeDecoded();
    setState(() {
      _payload = bytes;
      _payloadName = f.name;
      _payloadLabel = '${f.name} (${bytes.length} bytes)';
      _frameCount = 0;
      _warning = null;
    });
    _updateWakelock();
    _setStatus('File loaded. Press START to flash it.');
  }

  /// Encode [payload] off the UI thread, then animate the result.
  Future<void> _start() async {
    final payload = _payload;
    if (payload == null || _preparing) return;
    _stopAnimation();
    _abortEncode();
    _disposeDecoded();

    final gen = ++_encodeGen;
    setState(() {
      _preparing = true;
      _frameCount = 0;
      _warning = null;
      _status = 'Encoding payload… (large files take a while)';
    });
    _updateWakelock();

    final out = _encodeOut = ReceivePort();
    out.listen((dynamic msg) => _onEncodeMessage(gen, msg));

    _encodeIsolate = await Isolate.spawn(
      _encodeWorker,
      <String, Object?>{
        'out': out.sendPort,
        'payload': payload,
        'brotli': _compress,
        'filename': _payloadName,
        // Fast mode carries its density in chunkLen (see _fastDensityChunks);
        // robust mode keeps the conservative 80-byte chunks.
        'chunkLen': _fastMode
            ? _fastDensityChunks[_fastDensity]
            : 80,
        'fps': _fastMode ? _fastFps : _robustFps,
        'fast': _fastMode,
      },
    );
  }

  void _onEncodeMessage(int gen, dynamic msg) {
    if (gen != _encodeGen) return; // stale encode; ignore
    final m = msg as Map<Object?, Object?>;
    switch (m['type'] as String?) {
      case 'start':
        _encodeCancel = m['cancel'] as SendPort?;
      case 'phase':
        setState(() {
          _status = m['label'] == 'rendering'
              ? 'Rendering QR codes… 0%'
              : 'Encoding payload… (large files take a while)';
        });
      case 'progress':
        final done = m['done'] as int;
        final total = m['total'] as int;
        setState(() {
          _status = 'Rendering QR codes… '
              '${(done * 100 / total).toStringAsFixed(0)}% '
              '($done/$total frames)';
        });
      case 'done':
        _cleanupEncode();
        final frames = _splitFrames(
          m['png'] as Uint8List,
          List<int>.from(m['offsets'] as List<Object?>)
              .cast<int>(),
        );
        final count = m['frames'] as int;

        void finish() {
          setState(() {
            _frameCount = count;
            _frame = 0;
            _channelPerm = null;
            _preparing = false;
          final wireKb = (m['wire'] as int) / 1024;
          final loopS = (m['loopMs'] as int) / 1000;
          // Seconds below a minute, minutes from 60 s up.
          final loopTxt = loopS >= 60
              ? '${(loopS / 60).toStringAsFixed(1)} min'
              : '${loopS.toStringAsFixed(1)} s';
          // The receiver needs roughly one full loop (every source frame)
          // plus a little scanning overhead. With N channels the receiver
          // ingests up to N codes per camera frame, so the loop is covered
          // ~N times faster — assuming it matches the sender's channel
          // count and decodes every code it sees.
          final estLoops = 1.2 / _channels;
          final estSec = loopS * estLoops;
          final estTxt = estSec >= 60
              ? '${(estSec / 60).toStringAsFixed(1)} min'
              : '${estSec.round()} s';
          final rateTxt = (wireKb > 0 && estSec >= 1)
              ? ' (≈${(wireKb / estSec).toStringAsFixed(1)} KB/s)'
              : '';
          _status =
              'Sending ${_payload?.length ?? 0} bytes'
              '${_compress ? ' (brotli -> ${wireKb.toStringAsFixed(1)} KB on the wire)' : ''}'
              ' — $_frameCount frames, $loopTxt per loop.'
              ' Est. complete in ~$estTxt$rateTxt.'
              '${_channels > 1 ? ' (receiver ingesting all $_channels channels)' : ''}';
          // One full loop delivers every source frame; the receiver still
          // needs a few seconds of scanning on top. Anything past ~30 s per
          // loop means a multi-minute transfer — warn the user.
          if (loopS > 30) {
            _warning =
                'Big file: one QR loop takes ~$loopTxt — '
                'this transfer will take several minutes. Keep the receiver '
                'scanning and the screen on.';
          }
          });
          _startAnimation();
          _updateWakelock();
        }

        // Pre-decode every frame before animating (see [_decodeFrames]):
        // per-tick PNG decoding is what stalls High/Very-high playback —
        // but only when the decoded frames fit the memory budget. Huge
        // transfers fall back to on-demand Image.memory decoding. The
        // estimate uses the real frame size (IHDR), capped at the decode
        // width, so small densities stay well under budget.
        final fw = _pngWidth(frames.first);
        final dw = fw > _decodeMaxWidth ? _decodeMaxWidth : fw;
        final estBytes = count * dw * dw * 4;
        if (estBytes <= _preDecodeBudgetBytes) {
          unawaited(_decodeFrames(frames).then((images) {
            if (!mounted || gen != _encodeGen) {
              for (final im in images) {
                im.dispose();
              }
              return;
            }
            setState(() {
              _disposeDecoded();
              _frames = null;
              _decoded = images;
            });
            finish();
          }));
        } else {
          setState(() {
            _disposeDecoded();
            _frames = frames;
          });
          finish();
        }
      case 'cancelled':
        _cleanupEncode();
        setState(() {
          _preparing = false;
          _status = 'Encoding cancelled.';
        });
        _updateWakelock();
      default: // 'error'
        _cleanupEncode();
        setState(() {
          _preparing = false;
          _status = 'Cannot encode: ${m['message']}';
        });
        _updateWakelock();
    }
  }

  /// Turn the flat PNG buffer into one view per frame (same instances every
  /// rebuild, so Flutter's image cache hits and there is no re-decode).
  static List<Uint8List> _splitFrames(Uint8List buffer, List<int> offsets) =>
      List.generate(offsets.length - 1,
          (i) => Uint8List.sublistView(buffer, offsets[i], offsets[i + 1]));

  /// Measured playback rate (EMA of the real tick interval) — a diagnostic
  /// for "the animation slows down" reports: if this drifts under the target
  /// fps, the UI thread is the bottleneck (raster/GC/thermal), not the timer.
  double? _lastTickMs;
  double _actualFps = 0;

  void _startAnimation() {
    _stopAnimation();
    _lastTickMs = null;
    _actualFps = 0;
    // Fast mode animates at the selected rate (15/30/60); robust mode at
    // its own selection (12/30).
    final intervalMs =
        (1000 ~/ (_fastMode ? _fastFps : _robustFps)).clamp(8, 200);
    _timer = Timer.periodic(Duration(milliseconds: intervalMs), (_) {
      if (!mounted || _frameCount == 0) return;
      final now = DateTime.now().millisecondsSinceEpoch.toDouble();
      final last = _lastTickMs;
      // Burst guard: after the UI thread was blocked, Timer callbacks can
      // arrive back-to-back; skip any tick coming sooner than the interval
      // so the animation never runs faster than the selected fps (60 stays
      // 60, never above).
      if (last != null && now - last < intervalMs * 0.75) return;
      if (last != null) {
        final dt = now - last;
        if (dt > 0) {
          final inst = 1000 / dt;
          _actualFps = _actualFps <= 0 ? inst : _actualFps * 0.8 + inst * 0.2;
        }
      }
      _lastTickMs = now;
      setState(() {
        _frame++;
        // From the second loop on, reshuffle each channel's frame order at
        // every loop boundary (loop 1 keeps the fixed phase offsets).
        if (_frame >= _frameCount &&
            (_frame - _frameCount) % _frameCount == 0) {
          _shuffleChannels();
        }
      });
    });
  }

  /// New random permutation of all frames for every channel.
  void _shuffleChannels() {
    _channelPerm = List.generate(
        _channels,
        (_) => List<int>.generate(_frameCount, (i) => i)..shuffle(_rng));
  }

  /// The frame index channel [c] shows at the current tick.
  ///
  /// Loop 1: fixed phase offsets (channel c starts at c·frameCount/N).
  /// Loop 2+: a random permutation — every frame still plays exactly once
  /// per loop, just in a different order.
  int _channelFrame(int c) {
    final fc = _frameCount;
    if (_channels == 1 || _frame < fc) {
      // Round (not truncate) the phase offset: with a short loop, integer
      // division could give two channels the SAME offset (e.g. fc=5, N=4 →
      // 0,1,1,2) and they would flash duplicate chunks side by side.
      return (_frame + (fc * c / _channels).round()) % fc;
    }
    final perms = _channelPerm;
    if (perms == null ||
        perms.length != _channels ||
        perms[c].length != fc) {
      // e.g. the channel count changed mid-animation: start fresh.
      _shuffleChannels();
    }
    return _channelPerm![c][(_frame - fc) % fc];
  }

  void _stopAnimation() {
    _timer?.cancel();
    _timer = null;
  }

  /// Drop any in-flight encode. [kill] also terminates the isolate (page
  /// dispose); a plain call only asks the worker to stop at its next check.
  /// [userCancelled] (the CANCEL button) resets the UI state.
  void _abortEncode({bool kill = false, bool userCancelled = false}) {
    _encodeGen++; // invalidate any results still in flight
    if (kill) {
      _encodeIsolate?.kill(priority: Isolate.beforeNextEvent);
    } else {
      _encodeCancel?.send(<String, bool>{'cancel': true});
    }
    _encodeCancel = null;
    _encodeIsolate = null;
    _encodeOut?.close();
    _encodeOut = null;
    if (userCancelled && mounted) {
      setState(() {
        _preparing = false;
        _status = 'Encoding cancelled.';
      });
      _updateWakelock();
    }
  }

  void _cleanupEncode() {
    _encodeCancel = null;
    _encodeIsolate = null;
    _encodeOut?.close();
    _encodeOut = null;
  }

  /// The phase-shifted QR for channel [c]: same frame loop as every other
  /// channel, but starting at frame `c · frameCount / _channels`.
  Widget _qrFor(int c) {
    if (_frameCount == 0) return const SizedBox.shrink();
    final idx = _channelFrame(c);
    final images = _decoded;
    if (images != null) {
      return RawImage(
        image: images[idx],
        fit: BoxFit.contain,
        filterQuality: FilterQuality.none,
      );
    }
    final frames = _frames;
    if (frames == null) return const SizedBox.shrink();
    return Image.memory(
      frames[idx],
      fit: BoxFit.contain,
      filterQuality: FilterQuality.none,
      gaplessPlayback: true,
    );
  }

  /// Free the pre-decoded frames (called on every reset/restart/dispose).
  void _disposeDecoded() {
    final images = _decoded;
    if (images == null) return;
    for (final im in images) {
      im.dispose();
    }
    _decoded = null;
  }

  /// Largest decode width for pre-decoded frames. Native sizes run ~340 px
  /// (Tiny) to ~1110 px (Very high) at the default scale; capping keeps the
  /// decoded-frame memory bounded while staying well above what the phone
  /// screen shows (~4 px per QR module even at the cap).
  static const int _decodeMaxWidth = 768;

  /// Pre-decode only when the estimated decoded-frame memory stays under
  /// this budget (~320 MB, fine on 4-8 GB phones for the duration of a
  /// transfer); larger transfers fall back to on-demand Image.memory
  /// decoding so the image cache can bound memory.
  static const int _preDecodeBudgetBytes = 320 * 1024 * 1024;

  /// PNG width from the IHDR header (bytes 16-19, big-endian). Frames are
  /// square, so this gives the exact decoded memory per frame.
  static int _pngWidth(Uint8List png) =>
      (png[16] << 24) | (png[17] << 16) | (png[18] << 8) | png[19];

  /// Decode every PNG frame into a [ui.Image] BEFORE animating.
  ///
  /// Showing raw PNG bytes via [Image.memory] forces a background decode on
  /// every animation tick: the image cache misses on multi-megabyte frames
  /// (and evicts them again), so at High/Very-high density the playback fps
  /// collapses to the decode rate. Pre-decoding once makes each tick a pure
  /// texture swap.
  Future<List<ui.Image>> _decodeFrames(List<Uint8List> frames) async {
    final images = <ui.Image>[];
    try {
      for (var i = 0; i < frames.length; i++) {
        final codec = await ui.instantiateImageCodec(
          frames[i],
          targetWidth: _decodeMaxWidth,
        );
        final next = await codec.getNextFrame();
        images.add(next.image);
        codec.dispose();
      }
    } on Object catch (_) {
      for (final im in images) {
        im.dispose();
      }
      rethrow;
    }
    return images;
  }

  /// 2 or 4 phase-shifted channels side by side, in fixed square cells
  /// exactly [_channelGap] apart (the old Expanded + BoxFit.contain layout
  /// stretched the images across the stage and centred them, leaving large
  /// dead gaps between columns). Wide enough for the dashed separator and
  /// the receiver's midline split tolerance (~±40 px of aiming error,
  /// verified in core/tests/dash_split_probe.rs).
  static const double _channelGap = 28;

  Widget _channelGrid() {
    Widget sizedQr(int c, double size) => SizedBox(
          width: size,
          height: size,
          child: _qrFor(c),
        );
    // 2 channels → one row; 4 channels → a 2×2 grid.
    //
    // A 2×2 grid DEFEATS rqrr's whole-image multi-code detector (~1 of 4
    // codes decode) — which is why the RECEIVER scans it as a grid of
    // single-code cells (`scanGrayGrid`, see receive_page) instead of one
    // multi-code pass. The dashed separators mark the cell boundaries:
    // they tell the receiver where the split is and help the user aim.
    final cols = _channels == 4 ? 2 : _channels;
    final rows = (_channels / cols).ceil();
    return LayoutBuilder(builder: (context, c) {
      final cell = max(0.0, min(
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
                _DashSeparator(
                    vertical: true, length: cell, gap: _channelGap),
              sizedQr(r * cols + k, cell),
            ],
          ],
        ));
        if (r < rows - 1) {
          rowWidgets.add(
              _DashSeparator(vertical: false, length: gridW, gap: _channelGap));
        }
      }
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: rowWidgets),
      );
    });
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  /// An encoding option changed: stop any running loop and drop the encoded
  /// preview (it was produced with the old settings). Nothing re-encodes or
  /// sends until START is pressed.
  void _invalidatePreview() {
    _stopAnimation();
    _disposeDecoded();
    _frames = null;
    _frameCount = 0;
    _channelPerm = null;
    _lastTickMs = null;
    _actualFps = 0;
    _updateWakelock();
    if (_payload != null) {
      _setStatus('Settings updated — press START to send.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final images = _decoded;
    final img = _frameCount > 0 && images != null
        ? images[_frame % _frameCount]
        : null;
    // Fallback path for transfers too big to pre-decode (see done handler).
    final frames = _frames;
    final png = _frameCount > 0 && images == null && frames != null
        ? frames[_frame % _frameCount]
        : null;
    // While encoding or animating, collapse the option menus (load/compress,
    // mode, density, fps, channels) so the QR stage gets the whole screen.
    // The start/stop row and the status line stay visible.
    final busy = _preparing || _animating;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!busy) ...[
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _preparing ? null : _loadFile,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Load file…'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SwitchListTile(
                  title: const Text('Compress (brotli)'),
                  subtitle: const Text('smaller transfer'),
                  value: _compress,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  onChanged: _preparing
                      ? null
                      : (v) {
                          setState(() => _compress = v);
                          _invalidatePreview();
                        },
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Text('Mode:'),
              const SizedBox(width: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Robust')),
                  ButtonSegment(value: true, label: Text('Fast')),
                ],
                selected: {_fastMode},
                showSelectedIcon: false,
                onSelectionChanged: _preparing
                    ? null
                    : (s) {
                        setState(() => _fastMode = s.first);
                        _invalidatePreview();
                      },
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _fastMode
                      ? 'fast_qr encoding, 60 fps — pick the code density.'
                      : 'conservative small codes, 12 or 30 fps.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          if (_fastMode) ...[
            const SizedBox(height: 8),
            // Density row; the shared fps row below stays stacked (one Row
            // with both buttons + hint overflows phone widths).
            Row(
              children: [
                const Text('Density:'),
                const SizedBox(width: 12),
                Expanded(
                  child: SegmentedButton<int>(
                    segments: [
                      for (var i = 0; i < _fastDensityLabels.length; i++)
                        ButtonSegment(value: i, label: Text(_fastDensityLabels[i])),
                    ],
                    selected: {_fastDensity},
                    showSelectedIcon: false,
                    onSelectionChanged: _preparing
                        ? null
                        : (s) {
                            setState(() => _fastDensity = s.first);
                            _invalidatePreview();
                          },
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          // FPS row — shared with robust mode; the options differ per mode.
          Row(
            children: [
              const Text('FPS:'),
              const SizedBox(width: 8),
              SegmentedButton<int>(
                segments: _fastMode
                    ? const [
                        ButtonSegment(value: 15, label: Text('15')),
                        ButtonSegment(value: 30, label: Text('30')),
                        ButtonSegment(value: 60, label: Text('60')),
                      ]
                    : const [
                        ButtonSegment(value: 12, label: Text('12')),
                        ButtonSegment(value: 30, label: Text('30')),
                      ],
                selected: {_fastMode ? _fastFps : _robustFps},
                showSelectedIcon: false,
                onSelectionChanged: _preparing
                    ? null
                    : (s) {
                        setState(() {
                          if (_fastMode) {
                            _fastFps = s.first;
                          } else {
                            _robustFps = s.first;
                          }
                        });
                        _invalidatePreview();
                      },
              ),
              if (_fastMode) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    // ~bytes per QR code and the resulting QR version
                    // (payload + ~16 B wire header, EC-L).
                    ['~150 B/code (v8) — scans from afar',
                     '~400 B/code (v13) — balanced',
                     '~800 B/code (v20) — high capacity',
                     '~1.7 KB/code (v30) — phone-camera sweet spot',
                     '~2.9 KB/code (v40) — most data per code, '
                     'needs a sharp camera']
                        [_fastDensity],
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Text(_payloadLabel, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          Row(
            children: [
              const Text('QR channels:'),
              const SizedBox(width: 12),
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 1, label: Text('1')),
                  ButtonSegment(value: 2, label: Text('2')),
                  ButtonSegment(value: 4, label: Text('4')),
                ],
                selected: {_channels},
                showSelectedIcon: false,
                onSelectionChanged: (s) =>
                    setState(() => _channels = s.first),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _channels == 1
                      ? ''
                      : '$_channels phase-shifted copies — any receiver '
                        'can scan any channel.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          if (_warning != null) ...[
            const SizedBox(height: 8),
            WarningBanner(text: _warning!),
          ],
          ], // end of the collapsible option menus
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _preparing
                      ? () => _abortEncode(userCancelled: true) // CANCEL
                      : (_animating
                          ? () {
                              // setState so the option menus come back and
                              // the button flips to START (without it the
                              // tree still thinks we are animating).
                              setState(_stopAnimation);
                              _updateWakelock();
                            }
                          : _start),
                  icon: Icon(_preparing
                      ? Icons.close
                      : (_animating ? Icons.stop : Icons.play_arrow)),
                  label: Text(_preparing
                      ? 'CANCEL'
                      : (_animating ? 'STOP' : 'START')),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Center(
              child: _preparing
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 12),
                        Text(_status,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.grey)),
                      ],
                    )
                  : img != null
                      ? (_channels == 1
                          ? RawImage(
                              image: img,
                              fit: BoxFit.contain,
                              filterQuality: FilterQuality.none,
                            )
                          : _channelGrid())
                      : png != null
                          ? (_channels == 1
                              ? Image.memory(
                                  png,
                                  fit: BoxFit.contain,
                                  filterQuality: FilterQuality.none,
                                  // Keep the previous frame on screen until
                                  // the new one is decoded — no white flash.
                                  gaplessPlayback: true,
                                )
                              : _channelGrid())
                          : const Text('Load a file, then press START.',
                              style: TextStyle(color: Colors.grey)),
            ),
          ),
          if (_animating && _actualFps > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'actual ~${_actualFps.toStringAsFixed(0)} fps'
                ' (target ${_fastMode ? _fastFps : _robustFps})',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (_status.isNotEmpty && !_preparing)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}

/// Background-isolate entry point: encodes [payload] into animated QR frames
/// and sends progress/done/error messages back to the UI isolate.
///
/// The [VqrSender] native handle is created, used and disposed entirely here
/// — handles never cross isolate boundaries.
void _encodeWorker(Map<Object?, Object?> args) {
  final out = args['out'] as SendPort;
  void send(Map<Object?, Object?> m) {
    try {
      out.send(m);
    } on Object catch (_) {
      // UI went away (port closed); nothing to report to.
    }
  }

  // Cancel channel: the UI sends {'cancel': true}; we check the flag between
  // frames. (The constructor phase itself is not interruptible.)
  final cancelPort = ReceivePort();
  var cancelled = false;
  cancelPort.listen((dynamic _) => cancelled = true);
  send(<String, Object?>{'type': 'start', 'cancel': cancelPort.sendPort});

  VqrSender? sender;
  try {
    final payload = args['payload'] as Uint8List;
    final fast = args['fast'] as bool? ?? false;
    final sndr = VqrSender(
      payload,
      config: EncodeConfig(
        // Fast: fast_qr encoder, 60 fps, chunk size chosen by the density
        // selector. Robust: conservative small chunks.
        chunkLen: args['chunkLen'] as int,
        fps: args['fps'] as int,
        brotli: args['brotli'] as bool,
        filename: args['filename'] as String?,
        qrBackend: fast ? QrBackend.fast : null,
        ecLevel: fast ? EcLevel.low : null,
      ),
    );
    sender = sndr; // kept for disposal in the catch path
    final total = sndr.frameCount;
    send(<String, Object?>{'type': 'phase', 'label': 'rendering', 'total': total});

    // PNG-encode every frame once, into one flat buffer with offsets.
    final builder = BytesBuilder(copy: false);
    final offsets = <int>[0];
    for (var i = 0; i < total; i++) {
      if (cancelled) {
        sndr.dispose();
        sender = null;
        cancelPort.close();
        send(<String, Object?>{'type': 'cancelled'});
        return;
      }
      builder.add(sndr.renderPng(i));
      offsets.add(builder.length);
      if ((i & 7) == 0 || i == total - 1) {
        send(<String, Object?>{'type': 'progress', 'done': i + 1, 'total': total});
      }
    }

    final wire = sndr.wirePayloadLen;
    final loopMs = sndr.loopDuration.inMilliseconds;
    sndr.dispose();
    sender = null;
    cancelPort.close();
    send(<String, Object?>{
      'type': 'done',
      'png': builder.toBytes(),
      'offsets': offsets,
      'frames': total,
      'wire': wire,
      'loopMs': loopMs,
    });
  } on Object catch (e) {
    try {
      sender?.dispose();
    } on Object catch (_) {}
    cancelPort.close();
    send(<String, Object?>{'type': 'error', 'message': '$e'});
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
