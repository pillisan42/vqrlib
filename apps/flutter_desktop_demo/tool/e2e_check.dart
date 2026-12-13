// Command-line end-to-end check of the exact vqrlib paths the app uses.
//
//   dart run tool/e2e_check.dart
//
// 1. VqrSender: encode a payload, read frameCount / loopDuration / wire bytes.
// 2. VqrLib.encodeGif: write a GIF to build/tool_check.gif.
// 3. VqrCapture.file + receiveFrom(): stream-decode that GIF back to bytes.
// 4. VqrCapture.listCameras(): enumerate capture devices.
//
// Exits non-zero if anything fails.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vqrlib/vqrlib.dart';

int _fail(String msg) {
  stderr.writeln('FAIL: $msg');
  return 1;
}

Future<int> main() async {
  final lib = VqrLib.open();
  stdout.writeln('native library : ${lib.libraryPath}');
  stdout.writeln('version        : ${lib.version}');
  stdout.writeln('capture built  : ${lib.captureCompiledIn}');

  const message =
      'vqrlib end-to-end check — the quick brown fox jumps over the lazy dog. 0123456789';
  final payload = utf8.encode(message);

  const cfg = EncodeConfig(
    scheme: Scheme.fast,
    chunkLen: 60,
    redundancy: 1.2,
    ecLevel: EcLevel.medium,
    scale: 6,
    quietZone: 4,
    fps: 12,
  );

  // 1. Sender handle reused across frames (same handle the UI loop uses).
  final sender = VqrSender(payload, config: cfg);
  stdout.writeln('frameCount     : ${sender.frameCount}');
  stdout.writeln('loopDuration   : ${sender.loopDuration}');
  stdout.writeln('wirePayloadLen : ${sender.wirePayloadLen}');
  final png = sender.renderPng(0);
  stdout.writeln('renderPng(0)   : ${png.length} bytes, magic='
      '${png.take(4).map((b) => b.toRadixString(16)).join()}');
  if (png.length < 100 || png[0] != 0x89 || png[1] != 0x50) {
    return _fail('renderPng did not return a PNG');
  }

  // 2. GIF encode (same call the "Save GIF" button makes).
  final gifPath = 'build/tool_check.gif';
  Directory('build').createSync(recursive: true);
  final gif = VqrLib.encodeGif(payload, config: cfg);
  File(gifPath).writeAsBytesSync(gif);
  stdout.writeln('gif written    : $gifPath (${gif.length} bytes)');

  // 3. File capture + stream API (same shape as the Receive panel's poll).
  final cap = VqrCapture.file(gifPath);
  stdout.writeln('capture desc   : ${cap.description}');
  final rx = VqrReceiver(scheme: Scheme.fast);
  var frames = 0;
  var nulls = 0;
  Uint8List? got;
  try {
    await receiveFrom(cap, receiver: rx, poll: const Duration(milliseconds: 40))
        .timeout(const Duration(seconds: 30))
        .forEach((event) {
      if (event is ReceiveProgress) {
        stdout.writeln('  progress ${(event.progress * 100).toStringAsFixed(0)}% '
            '(${event.receivedChunks}/${event.totalChunks})');
      } else if (event is ReceiveCompleted) {
        got = event.payload;
      }
    });
  } on TimeoutException {
    return _fail('receiveFrom over the GIF file timed out');
  } finally {
    frames = rx.receivedChunks;
    rx.dispose();
    cap.dispose();
  }

  if (got == null) return _fail('no payload came back from the file capture');
  final roundTrip = utf8.decode(got!);
  stdout.writeln('decoded        : $roundTrip');
  stdout.writeln('chunks         : $frames, null-polls: $nulls');
  if (roundTrip != message) return _fail('round-trip mismatch');

  // 4. Camera enumeration (what the webcam picker shows).
  try {
    final cams = VqrCapture.listCameras();
    stdout.writeln('cameras        : ${cams.isEmpty ? "(none)" : cams.join(" | ")}');
  } on Object catch (e) {
    stdout.writeln('cameras        : error $e');
  }

  sender.dispose();
  stdout.writeln('OK: payload round-tripped through GIF + file capture');
  return 0;
}
