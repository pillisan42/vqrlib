// Runnable CLI demo for the vqrlib Dart bindings.
//
//   dart run example/vqrlib_example.dart
//   dart run example/vqrlib_example.dart "any string you like" --out /tmp/x.gif
//   dart run example/vqrlib_example.dart --scheme compat --chunk 32 "hello"
//
// It encodes a message into an animated QR GIF, decodes the GIF back, and then
// re-runs the transfer through a *file capture* + the cancellable stream API.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

void _usage() {
  print('''
Usage: dart run example/vqrlib_example.dart [message] [options]

  --out <path>      where to write the animated GIF (default: <temp>/vqr_example.gif)
  --scheme <name>   fast (default) | compat
  --chunk <n>       payload bytes per QR frame (default: library default)
  --fps <n>         animation frame rate (default: library default)
  --scale <n>       pixels per QR module (default: library default)
  --redundancy <f>  repair frames per source frame, fast scheme only
  --library <path>  explicit path to vqrlib_ffi.dll/.so/.dylib
  -h, --help        this help
''');
}

class _Args {
  String message = 'vqrlib: hello from Dart, riding on animated QR codes.';
  String? out;
  Scheme scheme = Scheme.fast;
  int? chunk;
  int? fps;
  int? scale;
  double? redundancy;
  String? library;
}

_Args? _parseArgs(List<String> argv) {
  final a = _Args();
  var seenMessage = false;
  for (var i = 0; i < argv.length; i++) {
    final arg = argv[i];
    switch (arg) {
      case '-h':
      case '--help':
        _usage();
        return null;
      case '--out':
        a.out = argv[++i];
        break;
      case '--scheme':
        a.scheme = argv[++i] == 'compat' ? Scheme.compat : Scheme.fast;
        break;
      case '--chunk':
        a.chunk = int.parse(argv[++i]);
        break;
      case '--fps':
        a.fps = int.parse(argv[++i]);
        break;
      case '--scale':
        a.scale = int.parse(argv[++i]);
        break;
      case '--redundancy':
        a.redundancy = double.parse(argv[++i]);
        break;
      case '--library':
        a.library = argv[++i];
        break;
      default:
        if (!seenMessage) {
          a.message = arg;
          seenMessage = true;
        }
    }
  }
  return a;
}

Future<void> main(List<String> argv) async {
  final args = _parseArgs(argv);
  if (args == null) return;

  // 1. Load the native library (explicit path, env var, or candidate search).
  final lib = VqrLib.open(path: args.library);
  print('vqrlib ${lib.version}   library: ${lib.libraryPath}');
  print('capture compiled in: ${lib.captureCompiledIn}');

  final payload = utf8.encode(args.message);
  final config = EncodeConfig(
    scheme: args.scheme,
    chunkLen: args.chunk,
    fps: args.fps,
    scale: args.scale,
    redundancy: args.redundancy,
  );

  // 2. Build a sender and report what it produced.
  final sender = VqrSender(payload, config: config);
  print('');
  print('payload      : ${sender.payloadLen} bytes '
      '("${args.message.length} chars")');
  print('wire payload : ${sender.wirePayloadLen} bytes');
  print('frames       : ${sender.frameCount}');
  print('loop duration: ${sender.loopDuration.inMilliseconds} ms');

  // 3. Raw protocol bytes (no QR involved).
  final firstWire = sender.wireFrame(0);
  print('frame 0 wire : ${latin1.decode(firstWire)}');

  // 4. Render one frame as PNG.
  final png = sender.renderPng(0);
  final pngPath = '${Directory.systemTemp.path}/vqr_example_frame0.png';
  File(pngPath).writeAsBytesSync(png);
  print('frame 0 PNG  : $pngPath (${png.length} bytes, '
      '${sender.renderRgba(0).width}x${sender.renderRgba(0).height})');

  // 5. Whole transfer as an animated GIF.
  final gifPath =
      args.out ?? '${Directory.systemTemp.path}/vqr_example.gif';
  final gif = sender.gifBytes();
  File(gifPath).writeAsBytesSync(gif);
  print('animated GIF : $gifPath (${gif.length} bytes)');

  // 6. Decode the GIF back with the one-shot helper.
  final decoded = VqrLib.decodeGifFile(gifPath, scheme: args.scheme);
  print('decoded      : "${utf8.decode(decoded)}"');
  _assertSame(payload, decoded, 'one-shot GIF round trip');

  // 7. Frame-by-frame through the wire API.
  final rx = VqrReceiver(scheme: args.scheme);
  var pushed = 0;
  for (var i = 0; i < sender.frameCount; i++) {
    final r = rx.pushWire(sender.wireFrame(i));
    pushed++;
    stdout.write('\rwire push  : frame $i -> ${r.name} '
        '(${(rx.progress * 100).toStringAsFixed(0)}%)');
    if (r == PushResult.complete) break;
  }
  print('');
  _assertSame(payload, rx.takeData()!, 'wire frame round trip '
      '($pushed frames pushed)');
  rx.dispose();

  // 8. The same transfer through a *capture source* and the stream API —
  //    exactly what a Flutter app would do with a camera or the screen.
  if (lib.captureCompiledIn) {
    final cap = VqrCapture.file(gifPath);
    print('capture      : ${cap.description}');
    final streamRx = VqrReceiver(scheme: args.scheme);
    final completer = Completer<Uint8List>();
    final sub = receiveFrom(cap,
            receiver: streamRx,
            poll: const Duration(milliseconds: 20),
            timeout: const Duration(seconds: 30))
        .listen(
      (event) {
        if (event case ReceiveCompleted(:final payload)) {
          if (!completer.isCompleted) completer.complete(payload);
        } else if (event case ReceiveProgress(:final progress)) {
          stdout.write('\rstream poll  : '
              '${(progress * 100).toStringAsFixed(0)}%\n');
        }
      },
      onError: (Object e, StackTrace s) {
        if (!completer.isCompleted) completer.completeError(e, s);
      },
    );

    try {
      final got = await completer.future;
      _assertSame(payload, got, 'capture + stream round trip');
    } finally {
      await sub.cancel();
      streamRx.dispose();
      cap.dispose();
    }
  }

  sender.dispose();
  print('');
  print('done. GIF written to $gifPath');
}

void _assertSame(List<int> a, List<int> b, String what) {
  if (a.length != b.length) {
    throw StateError('$what FAILED: ${a.length} != ${b.length} bytes');
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      throw StateError('$what FAILED at byte $i: ${a[i]} != ${b[i]}');
    }
  }
  print('OK           : $what');
}
