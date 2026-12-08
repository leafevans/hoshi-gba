import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/handheld.dart';

Widget _app({
  Future<Uint8List?> Function()? loadRom,
  Future<Uint8List?>? picked,
}) => WidgetsApp(
  color: const Color(0xff191a1b),
  builder: (context, child) => Handheld(
    loadRom: loadRom ?? (() async => null),
    pickRomFile: () async => picked == null ? null : await picked,
  ),
);

void main() {
  testWidgets('shows the screen, the gamepad, and the open button', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    expect(find.byType(RawImage), findsOneWidget);
    expect(find.text('Open ROM'), findsOneWidget);
    for (final label in [
      'A',
      'B',
      'Left',
      'Right',
      'Up',
      'Down',
      'Start',
      'Select',
      'L',
      'R',
    ]) {
      expect(find.byKey(ValueKey(label)), findsOneWidget, reason: label);
    }
  });

  testWidgets('chords hold two keys at once and release both', (tester) async {
    await tester.pumpWidget(_app());
    final right = find.byKey(const ValueKey('Right'));
    final buttonA = find.byKey(const ValueKey('A'));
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
    expect(tester.takeException(), isNull);
  });

  testWidgets('reports a ROM that cannot be opened instead of crashing', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(loadRom: () async => throw StateError('ROM is too small')),
    );
    await tester.pump();
    expect(find.textContaining('ROM is too small'), findsOneWidget);
  });

  testWidgets('keeps the running ROM when the picker is cancelled', (
    tester,
  ) async {
    final picked = Completer<Uint8List?>();
    await tester.pumpWidget(_app(picked: picked.future));
    await tester.tap(find.text('Open ROM'));
    await tester.pump();
    picked.complete(null);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
