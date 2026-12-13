// Benchmarks renderPng cost per density tier — answers "is the desktop
// sender render-bound at High/Very-high density?" (4 channels render 4 PNGs
// per timer tick; if 4x the per-frame cost exceeds the tick period, the
// real playback fps falls below the selected one).
//
// Run:  cd dart/vqrlib && dart run tool/bench_render.dart
import 'dart:io';
import 'dart:math';

import 'package:vqrlib/vqrlib.dart';

void main() {
  final rnd = Random(12345);
  for (final chunkLen in [150, 400, 800, 2930]) {
    const frames = 12;
    // INCOMPRESSIBLE payload (random bytes) so every wire frame is a real
    // chunkLen-sized QR — a filler payload would compress to one tiny code
    // and measure nothing. EC level low, like the apps' fast mode (2930 only
    // fits a v40 at EC-low).
    final payload = List<int>.generate(chunkLen * frames, (_) => rnd.nextInt(256));
    final tx = VqrSender(payload,
        config: EncodeConfig(
            chunkLen: chunkLen, scheme: Scheme.fast, ecLevel: EcLevel.low));
    final fc = tx.frameCount;
    // Warm pass (image/flate caches), then time a full loop.
    for (var i = 0; i < fc; i++) {
      tx.renderPng(i);
    }
    final sw = Stopwatch()..start();
    var bytes = 0;
    for (var i = 0; i < fc; i++) {
      bytes += tx.renderPng(i).length;
    }
    sw.stop();
    final perUs = sw.elapsedMicroseconds / fc;
    final perMs = perUs / 1000;
    stdout.writeln('chunkLen=$chunkLen frames=$fc '
        'renderPng=${perMs.toStringAsFixed(1)}ms/frame '
        '4ch-tick=${(perMs * 4).toStringAsFixed(1)}ms '
        '(~${(1000 / (perMs * 4)).toStringAsFixed(0)} fps max, '
        'png ${bytes ~/ 1024}KB total)');
    tx.dispose();
  }
}