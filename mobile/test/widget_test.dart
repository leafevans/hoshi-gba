import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/handheld.dart';

void main() {
  testWidgets('The handheld exposes a pixel screen and touch controls', (
    tester,
  ) async {
    final rom = Completer<Uint8List>();
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xff191a1b),
        builder: (context, child) => Handheld(loadRom: () => rom.future),
      ),
    );
    expect(find.byType(RawImage), findsOneWidget);
    final right = find.byKey(const ValueKey('Right'));
    final buttonA = find.byKey(const ValueKey('A'));
    expect(right, findsOneWidget);
    expect(buttonA, findsOneWidget);
    final first = await tester.startGesture(
      tester.getCenter(right),
      pointer: 1,
    );
    final second = await tester.startGesture(
      tester.getCenter(buttonA),
      pointer: 2,
    );
    await tester.pump();
    await first.up();
    await second.cancel();
    await tester.pumpWidget(const SizedBox.shrink());
    rom.complete(Uint8List(0));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
