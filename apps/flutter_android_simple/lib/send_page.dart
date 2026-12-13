/// Send mode: load text or a file ("what to load"), then flash it as a loop of
/// animated QR codes.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:vqrlib/vqrlib.dart';

class SendPage extends StatefulWidget {
  const SendPage({super.key});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  final TextEditingController _text = TextEditingController();

  Uint8List? _payload; // bytes to send
  String _payloadLabel = 'nothing loaded yet';

  VqrSender? _sender;
  Timer? _timer;
  int _frame = 0;
  String _status = '';

  @override
  void dispose() {
    _stop();
    _text.dispose();
    super.dispose();
  }

  void _loadText() {
    final bytes = _text.text.codeUnits;
    if (bytes.isEmpty) {
      _setStatus('Type some text first, or load a file.');
      return;
    }
    _stop();
    setState(() {
      _payload = Uint8List.fromList(bytes);
      _payloadLabel = 'text (${bytes.length} bytes)';
    });
    _setStatus('Text loaded. Press START to flash it.');
  }

  Future<void> _loadFile() async {
    final result = await FilePicker.platform.pickFiles(withData: true);
    if (result == null || result.files.isEmpty) return;
    final f = result.files.first;
    final bytes = f.bytes;
    if (bytes == null || bytes.isEmpty) {
      _setStatus('Could not read ${f.name}.');
      return;
    }
    _stop();
    setState(() {
      _payload = bytes;
      _payloadLabel = '${f.name} (${bytes.length} bytes)';
    });
    _setStatus('File loaded. Press START to flash it.');
  }

  void _start() {
    final payload = _payload;
    if (payload == null) {
      _setStatus('Load text or a file first.');
      return;
    }
    try {
      final sender = VqrSender(
        payload,
        config: const EncodeConfig(chunkLen: 80, fps: 12),
      );
      _stop();
      setState(() {
        _sender = sender;
        _frame = 0;
        _status =
            'Sending ${payload.length} bytes — ${sender.frameCount} frames, '
            '${(sender.loopDuration.inMilliseconds / 1000).toStringAsFixed(1)} s per loop.';
      });
      const intervalMs = 83; // ~12 fps, matching EncodeConfig.fps
      _timer = Timer.periodic(Duration(milliseconds: intervalMs), (_) {
        final s = _sender;
        if (s == null || !mounted) return;
        setState(() {
          _frame = (_frame + 1) % s.frameCount;
        });
      });
    } on VqrException catch (e) {
      _setStatus('Cannot encode: ${e.message}');
    }
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _sender?.dispose();
    _sender = null;
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  @override
  Widget build(BuildContext context) {
    final sender = _sender;
    final png = sender == null ? null : sender.renderPng(_frame);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _text,
            decoration: const InputDecoration(
              labelText: 'Text to send',
              border: OutlineInputBorder(),
            ),
            maxLines: 3,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _loadText,
                  icon: const Icon(Icons.text_fields),
                  label: const Text('Use text'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _loadFile,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Load file…'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(_payloadLabel, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: sender == null ? _start : _stop,
                  icon: Icon(sender == null ? Icons.play_arrow : Icons.stop),
                  label: Text(sender == null ? 'START' : 'STOP'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Center(
              child: png == null
                  ? const Text('Load something, then press START.',
                      style: TextStyle(color: Colors.grey))
                  : Image.memory(
                      png,
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.none,
                    ),
            ),
          ),
          if (_status.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_status, style: Theme.of(context).textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}