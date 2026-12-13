// Smoke test: the app builds and shows its two modes.
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_android_simple/main.dart';

void main() {
  testWidgets('home shows Send and Receive tabs', (tester) async {
    await tester.pumpWidget(const VqrSimpleApp());
    expect(find.text('Send'), findsOneWidget);
    expect(find.text('Receive'), findsOneWidget);

    await tester.tap(find.text('Receive'));
    await tester.pumpAndSettle();
    expect(find.text('START SCAN'), findsOneWidget);
  });
}