/// Send mode: load a file ("what to load"), then flash it as a loop of
/// animated QR codes. Optionally brotli-compress the payload first — the
/// receiver decompresses automatically — and the file name travels in the
/// transfer so the receiver can propose the original name when saving.
///
/// Encoding is heavy (chunking + fountain codes + QR-encoding *every* frame
/// up-front, then PNG-encoding each one), so it runs in a background isolate
/// with progress reporting and a cancel option — the UI never freezes, even
/// for multi-megabyte files.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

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

  // ---- Prepared animation state (plain data, no native handles) ----------

  /// One [Uint8List] view per frame, all sharing [_pngBuffer].
  List<Uint8List>? _frames;
  int _frameCount = 0;
  Timer? _timer;
  int _frame = 0;
  String _status = '';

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
    setState(() {
      _payload = bytes;
      _payloadName = f.name;
      _payloadLabel = '${f.name} (${bytes.length} bytes)';
      _frames = null;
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

    final gen = ++_encodeGen;
    setState(() {
      _preparing = true;
      _frames = null;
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
        'chunkLen': 80,
        'fps': 12,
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
        setState(() {
          _frames = frames;
          _frameCount = m['frames'] as int;
          _frame = 0;
          _preparing = false;
          final wireKb = (m['wire'] as int) / 1024;
          final loopS = (m['loopMs'] as int) / 1000;
          _status =
              'Sending ${_payload?.length ?? 0} bytes'
              '${_compress ? ' (brotli -> ${wireKb.toStringAsFixed(1)} KB on the wire)' : ''}'
              ' — $_frameCount frames, ${loopS.toStringAsFixed(1)} s per loop.';
          // One full loop delivers every source frame; the receiver still
          // needs a few seconds of scanning on top. Anything past ~30 s per
          // loop means a multi-minute transfer — warn the user.
          if (loopS > 30) {
            _warning =
                'Big file: one QR loop takes ~${loopS.toStringAsFixed(0)} s — '
                'this transfer will take several minutes. Keep the receiver '
                'scanning and the screen on.';
          }
        });
        _startAnimation();
        _updateWakelock();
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

  void _startAnimation() {
    _stopAnimation();
    const intervalMs = 83; // ~12 fps, matching EncodeConfig.fps
    _timer = Timer.periodic(Duration(milliseconds: intervalMs), (_) {
      if (!mounted || _frameCount == 0) return;
      setState(() => _frame = (_frame + 1) % _frameCount);
    });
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

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  @override
  Widget build(BuildContext context) {
    final png = _frameCount > 0 && _frame < (_frames?.length ?? 0)
        ? _frames![_frame]
        : null;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
                          _stopAnimation();
                          setState(() => _compress = v);
                          if (_payload != null) {
                            // Re-encode immediately so the preview matches
                            // the toggle (runs in the background isolate).
                            _start();
                          }
                        },
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(_payloadLabel, style: Theme.of(context).textTheme.bodySmall),
          if (_warning != null) ...[
            const SizedBox(height: 8),
            WarningBanner(text: _warning!),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _preparing
                      ? () => _abortEncode(userCancelled: true) // CANCEL
                      : (_animating
                          ? () {
                              _stopAnimation();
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
                  : png == null
                      ? const Text('Load a file, then press START.',
                          style: TextStyle(color: Colors.grey))
                      : Image.memory(
                          png,
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.none,
                          // Keep the previous frame on screen until the new
                          // one is decoded — no white flash between QR codes.
                          gaplessPlayback: true,
                        ),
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
    final sndr = VqrSender(
      payload,
      config: EncodeConfig(
        chunkLen: args['chunkLen'] as int,
        fps: args['fps'] as int,
        brotli: args['brotli'] as bool,
        filename: args['filename'] as String?,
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