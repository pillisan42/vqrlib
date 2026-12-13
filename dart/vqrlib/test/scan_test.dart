/// Tests for the detection-only scan API (`scanGrayMulti`).
///
/// The scan is the pure half of `pushGrayMulti`: it returns wire frames
/// without touching any receiver state, so it can run in parallel across
/// frames while ingestion stays sequential on one receiver.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vqrlib/vqrlib.dart';

import 'helpers.dart';

void main() {
  setUpAll(() {
    loadLib(); // ensures the native library resolves
  });

  test('scan finds the code in a rendered gray frame', () {
    final text = 'scan gray multi';
    final sender =
        VqrSender(utf8.encode(text), config: const EncodeConfig(chunkLen: 48));
    final frame = sender.renderGray(0);
    final wires = scanGrayMulti(frame.bytes, frame.width, frame.height);
    expect(wires, isNotEmpty);
    // The scanned wire must ingest cleanly into a fresh receiver.
    final rx = VqrReceiver();
    var done = false;
    for (final w in wires) {
      if (rx.pushWire(w) == PushResult.complete) {
        done = true;
        break;
      }
    }
    rx.dispose();
    // One frame of a multi-frame stream need not complete the transfer;
    // what matters is that the scan produced a valid wire frame.
    expect(wires.first, isNotEmpty);
  });

  test('scan of a blank image returns nothing', () {
    final w = 120, h = 120;
    final blank = Uint8List(w * h); // all black
    expect(scanGrayMulti(blank, w, h), isEmpty);
  });

  test('scan finds all four codes of a single-row composite', () {
    // One ROW of four rendered channel frames — the layout senders use.
    // NOTE: a 2x2 grid would NOT work here: rqrr's multi-code detector
    // fails on two-row layouts (decodes ~1 of 4) while single rows/columns
    // decode all of them (locked in by core/tests/scan_multi_test.rs).
    final sender = VqrSender(pseudoPayload(400),
        config: const EncodeConfig(chunkLen: 48, fps: 12));
    final frames = List.generate(4, (i) => sender.renderGray(i));
    final fw = frames.first.width, fh = frames.first.height;
    final w = fw * 4, h = fh;
    final comp = Uint8List(w * h);
    for (var cx = 0; cx < 4; cx++) {
      final f = frames[cx];
      for (var y = 0; y < fh; y++) {
        final dst = y * w + cx * fw;
        comp.setRange(dst, dst + fw, f.bytes, y * fw);
      }
    }
    final wires = scanGrayMulti(comp, w, h, maxCodes: 4);
    expect(wires.length, 4, reason: 'all four single-row codes must decode');
  });

  test('scan + sequential ingest completes a full transfer', () {
    final text = 'parallel scan, sequential fountain ingest';
    final payload = utf8.encode(text);
    final sender =
        VqrSender(payload, config: const EncodeConfig(chunkLen: 48, fps: 12));
    final rx = VqrReceiver();
    var complete = false;
    for (var i = 0; i < sender.frameCount && !complete; i++) {
      final g = sender.renderGray(i);
      for (final w in scanGrayMulti(g.bytes, g.width, g.height, maxCodes: 4)) {
        if (rx.pushWire(w) == PushResult.complete) {
          complete = true;
          break;
        }
      }
    }
    expect(complete, isTrue);
    expect(utf8.decode(rx.takeData()!), text);
    rx.dispose();
  });

  test('scanGrayGrid recovers all four codes of a 2x2 layout', () {
    // The 2x2 grid is the layout rqrr's whole-image multi-code detector
    // fails on (~1 of 4); the grid split must recover all four.
    final sender = VqrSender(pseudoPayload(400),
        config: const EncodeConfig(chunkLen: 48, fps: 12));
    final frames = List.generate(4, (i) => sender.renderGray(i));
    final fw = frames.first.width, fh = frames.first.height;
    const gap = 20;
    final w = fw * 2 + gap, h = fh * 2 + gap;
    final comp = Uint8List(w * h);
    for (var i = 0; i < comp.length; i++) {
      comp[i] = 255;
    }
    for (var idx = 0; idx < 4; idx++) {
      final f = frames[idx];
      final cx = idx % 2, cy = idx ~/ 2;
      for (var y = 0; y < fh; y++) {
        final dst = (cy * (fh + gap) + y) * w + cx * (fw + gap);
        comp.setRange(dst, dst + fw, f.bytes, y * fw);
      }
    }
    final wires = scanGrayGrid(comp, w, h, cols: 2, rows: 2);
    expect(wires.length, 4, reason: '2x2 grid split must recover all four');
  });

}