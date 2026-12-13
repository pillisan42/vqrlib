import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'src/native_bootstrap.dart';
import 'src/receive_panel.dart';

import 'package:vqrlib/vqrlib.dart' show CaptureKind;

import 'src/send_panel.dart';

void main(List<String> args) {
  String? file;
  var autoReceive = false;
  var autoSend = false;
  String? source;
  for (final a in args) {
    if (a.startsWith('--file=')) file = a.substring('--file='.length);
    if (a == '--auto-receive') autoReceive = true;
    if (a == '--auto-send') autoSend = true;
    if (a.startsWith('--source=')) source = a.substring('--source='.length);
  }
  runApp(
    VqrDemoApp(
      initialReceiveFile: file,
      autoReceive: autoReceive,
      autoSend: autoSend,
      receiveSource: switch (source) {
        'screen' => CaptureKind.screen,
        'clipboard' => CaptureKind.clipboard,
        'webcam' => CaptureKind.webcam,
        'file' => CaptureKind.file,
        _ => null,
      },
    ),
  );
}

enum _Mode { send, receive }

class VqrDemoApp extends StatefulWidget {
  const VqrDemoApp({
    super.key,
    this.initialReceiveFile,
    this.autoReceive = false,
    this.autoSend = false,
    this.receiveSource,
  });

  /// GIF preloaded into the Receive panel's file source (`--file=<path>`).
  final String? initialReceiveFile;

  /// Start the receive loop immediately (`--auto-receive`); used to smoke-test
  /// the release binary from a console.
  final bool autoReceive;

  /// Start the send loop immediately (`--auto-send`); used to smoke-test the
  /// release binary from a console.
  final bool autoSend;

  /// Capture source preselected in the Receive panel (`--source=`).
  final CaptureKind? receiveSource;

  @override
  State<VqrDemoApp> createState() => _VqrDemoAppState();
}

class _VqrDemoAppState extends State<VqrDemoApp> {
  _Mode _mode = _Mode.send;
  NativeStatus _status = NativeStatus.pending;
  String? _libPath;

  @override
  void initState() {
    super.initState();
    _probe();
  }

  Future<void> _probe({String? path}) async {
    setState(() => _status = NativeStatus.pending);
    final s = await probeNative(path: path);
    if (!mounted) return;
    setState(() {
      _status = s;
      _libPath = path ?? s.libraryPath;
    });
  }

  Future<void> _locateLibrary() async {
    final res = await FilePicker.platform.pickFiles(
      dialogTitle: 'Locate vqrlib_ffi.dll',
      type: FileType.custom,
      allowedExtensions: const ['dll', 'so', 'dylib'],
    );
    if (res == null || res.files.isEmpty) return;
    final p = res.files.first.path;
    if (p != null) await _probe(path: p);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF35C46A),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'vqrlib Desktop Demo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        useMaterial3: true,
        visualDensity: VisualDensity.comfortable,
        scaffoldBackgroundColor: const Color(0xFF14171A),
      ),
      home: Scaffold(
        appBar: AppBar(
          title: const Row(
            children: [
              Icon(Icons.qr_code_scanner),
              SizedBox(width: 10),
              Flexible(
                child: Text(
                  'vqrlib — animated QR transfer',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          actions: [
            SegmentedButton<_Mode>(
              segments: const [
                ButtonSegment(
                  value: _Mode.send,
                  label: Text('Send'),
                  icon: Icon(Icons.play_circle_outline),
                ),
                ButtonSegment(
                  value: _Mode.receive,
                  label: Text('Receive'),
                  icon: Icon(Icons.download_for_offline_outlined),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => setState(() => _mode = s.first),
            ),
            const SizedBox(width: 12),
          ],
        ),
        body: Column(
          children: [
            Expanded(
              // IndexedStack keeps both panels (and their worker isolates)
              // alive, so Send can keep playing while Receive watches.
              child: IndexedStack(
                index: _mode == _Mode.send ? 0 : 1,
                children: [
                  SendPanel(libPath: _libPath, autoStart: widget.autoSend),
                  ReceivePanel(
                    libPath: _libPath,
                    initialFilePath: widget.initialReceiveFile,
                    autoStart: widget.autoReceive,
                    initialKind: widget.receiveSource,
                  ),
                ],
              ),
            ),
            _nativeStatusBar(),
          ],
        ),
      ),
    );
  }

  Widget _nativeStatusBar() {
    final ok = _status.ok;
    final color = ok ? Colors.green.shade900 : Colors.red.shade900;
    final text = ok
        ? 'native: vqrlib ${_status.version}  ·  ${_status.libraryPath}  ·  '
              'capture ${_status.captureAvailable ? "available" : "NOT compiled in"}'
        : 'native library: ${_status.error}';
    return Material(
      color: color,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Row(
            children: [
              Icon(
                ok ? Icons.verified : Icons.error_outline,
                size: 16,
                color: Colors.white70,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SelectableText(
                  text,
                  style: const TextStyle(fontSize: 11, color: Colors.white70),
                ),
              ),
              TextButton.icon(
                onPressed: _locateLibrary,
                icon: const Icon(Icons.search, size: 15),
                label: const Text(
                  'Locate library',
                  style: TextStyle(fontSize: 11),
                ),
                style: TextButton.styleFrom(foregroundColor: Colors.white70),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
