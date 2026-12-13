// UI smoke tests: the app boots, Send mode animates (frame counter advances),
// and Receive mode decodes a GIF file end-to-end through the real widgets.
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_linux_desktop_demo/main.dart';
import 'package:vqrlib/vqrlib.dart';

const String _message = 'UI round-trip payload: hello from the Flutter desktop demo';

/// Unmount the app and let the worker isolates' shutdown timers run, so the
/// test does not finish with pending timers.
Future<void> _shutdown(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 300));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
}

/// Match the real desktop window size (1280x800 logical pixels).
void _useDesktopSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(2560, 1600);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
}

/// Scroll a widget into view (the control column is scrollable) and tap it.
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pump();
}

Finder _textMatching(RegExp re) => find.byWidgetPredicate((w) =>
    w is Text && w.data != null && re.hasMatch(w.data!));

/// First rendered [Text] whose content matches [re] (null when none).
String? _firstMatchingText(RegExp re) {
  for (final element in _textMatching(re).evaluate()) {
    return (element.widget as Text).data;
  }
  return null;
}

/// Alternate between real time (so isolate messages can arrive) and pumping the
/// widget tree (so `setState` from those messages actually rebuilds the tree
/// that the finders inspect).
Future<bool> _waitFor(WidgetTester tester, bool Function() done,
    {Duration timeout = const Duration(seconds: 25)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump();
    if (done()) return true;
  }
  return done();
}

void main() {
  testWidgets('app boots with Send / Receive segments', (tester) async {
    _useDesktopSize(tester);
    await tester.pumpWidget(const VqrDemoApp());
    await tester.pump();
    expect(find.text('Send'), findsOneWidget);
    expect(find.text('Receive'), findsOneWidget);
    expect(find.text('Start sending'), findsOneWidget);
  });

  testWidgets('Send mode plays frames (frame counter advances)', (tester) async {
    _useDesktopSize(tester);
    await tester.pumpWidget(const VqrDemoApp());
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('Start sending'));
    await tester.pump();

    final frameRe = RegExp(r'^\d+ / \d+$');
    String? frameText;
    await _waitFor(tester, () {
      frameText = _firstMatchingText(frameRe);
      return frameText != null && !frameText!.endsWith('/ 0');
    });

    expect(frameText, isNotNull, reason: 'no "n / total" frame counter rendered');
    final parts = frameText!.split(' / ');
    expect(int.parse(parts[1]), greaterThan(1),
        reason: 'sender reported no frames');
    expect(int.parse(parts[0]), greaterThanOrEqualTo(1));

    // Let it run a bit further and confirm the index actually moved.
    final first = int.parse(parts[0]);
    String? again;
    await _waitFor(tester, () {
      again = _firstMatchingText(frameRe);
      return again != null && int.parse(again!.split(' / ')[0]) != first;
    });
    final second = int.parse(again!.split(' / ')[0]);
    expect(second, isNot(first),
        reason: 'frame index did not advance between pumps ($first -> $second)');

    await _tapVisible(tester, find.text('Stop'));
    await _waitFor(tester, () => find.text('Start sending').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10));
    expect(find.text('Start sending'), findsOneWidget);
    await _shutdown(tester);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('Receive mode decodes a GIF file and shows the payload',
      (tester) async {
    Directory('build').createSync(recursive: true);
    final gif = File('build/ui_roundtrip.gif');
    gif.writeAsBytesSync(VqrLib.encodeGif(
      utf8.encode(_message),
      config: const EncodeConfig(chunkLen: 60, redundancy: 1.2, fps: 10),
    ));

    _useDesktopSize(tester);
    await tester.pumpWidget(VqrDemoApp(initialReceiveFile: gif.absolute.path));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Receive'));
    await tester.pumpAndSettle();

    expect(find.textContaining('ui_roundtrip.gif'), findsWidgets);

    await _tapVisible(tester, find.text('Start receiving'));
    await tester.pump();

    await _waitFor(tester,
        () => find.textContaining('Transfer complete').evaluate().isNotEmpty);

    expect(find.textContaining('Transfer complete'), findsOneWidget);
    expect(find.textContaining(_message), findsOneWidget);
    expect(find.textContaining('${_message.length} bytes'), findsOneWidget);
    expect(find.text('Save to file'), findsOneWidget);
    await _shutdown(tester);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('Receive mode shows live preview pixels arriving', (tester) async {
    final gif = File('build/ui_preview.gif');
    gif.writeAsBytesSync(VqrLib.encodeGif(
      utf8.encode(_message),
      config: const EncodeConfig(chunkLen: 60, fps: 10),
    ));

    _useDesktopSize(tester);
    await tester.pumpWidget(VqrDemoApp(initialReceiveFile: gif.absolute.path));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Receive'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('Start receiving'));
    await tester.pump();

    await _waitFor(tester, () => find.byType(RawImage).evaluate().isNotEmpty);
    expect(find.byType(RawImage), findsWidgets,
        reason: 'no preview image was rendered from the capture frames');
    await _shutdown(tester);
  }, timeout: const Timeout(Duration(seconds: 90)));
  // Regression: the slider callbacks assigned the backing field without calling
  // setState, so the thumb snapped straight back and the sliders looked dead.
  // A controlled Slider only moves when the build that reads its `value` re-runs.
  testWidgets('send-mode sliders actually move when dragged', (tester) async {
    _useDesktopSize(tester);
    await tester.pumpWidget(const VqrDemoApp());
    await tester.pumpAndSettle();

    // Send panel sliders, in layout order: chunk / redundancy / fps / scale.
    const labels = ['chunk', 'redundancy', 'fps', 'scale'];
    final sliders = find.byType(Slider);
    expect(
      tester.widgetList(sliders).length,
      labels.length,
      reason: 'expected the four send-mode sliders',
    );

    for (var i = 0; i < labels.length; i++) {
      final one = sliders.at(i);
      // The encoder panel scrolls on small viewports (the Mode/Density/
      // Channels controls added height) — scroll each slider into view
      // before dragging, or the drag lands outside the viewport.
      await tester.ensureVisible(one);
      await tester.pumpAndSettle();
      final before = tester.widget<Slider>(one).value;
      await tester.drag(one, const Offset(60, 0));
      await tester.pumpAndSettle();
      final after = tester.widget<Slider>(one).value;
      expect(
        after,
        isNot(closeTo(before, 0.001)),
        reason: '${labels[i]} slider did not move - onChanged is not rebuilding',
      );
      expect(after, greaterThan(before), reason: '${labels[i]} should move right');
    }
  });

  testWidgets('send-mode slider readout follows the slider', (tester) async {
    _useDesktopSize(tester);
    await tester.pumpWidget(const VqrDemoApp());
    await tester.pumpAndSettle();

    Text chunkLabel() => tester
        .widgetList<Text>(find.textContaining(' B'))
        .firstWhere((t) => RegExp(r'^\d+ B$').hasMatch(t.data ?? ''));

    final before = chunkLabel().data;
    final chunkSlider = find.byType(Slider).first;
    await tester.ensureVisible(chunkSlider);
    await tester.pumpAndSettle();
    await tester.drag(chunkSlider, const Offset(80, 0));
    await tester.pumpAndSettle();
    final after = chunkLabel().data;

    expect(
      after,
      isNot(equals(before)),
      reason: 'the "NNN B" readout must follow the chunk-length slider',
    );
  });
}
