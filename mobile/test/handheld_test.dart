// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/handheld.dart';
import 'package:hoshi_gba/settings_panel.dart';

Widget _app({
  Future<Uint8List?> Function()? loadRom,
  Future<Uint8List?>? picked,
}) => WidgetsApp(
  color: const Color(0xff191a1b),
  builder: (context, child) => Handheld(
    loadRom: loadRom ?? (() async => null),
    pickRomFile: () async => picked == null ? null : await picked,
    // No platform handler in tests: settings and saves stay in memory.
    findSaveDirectory: () async => null,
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
    // Settings load first, then the ROM open fails.
    await tester.pump();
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

  testWidgets('settings panel toggles sound and closes', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.byKey(const ValueKey('Settings')));
    await tester.pump();
    expect(find.byType(SettingsPanel), findsOneWidget);
    expect(find.text('Sound'), findsOneWidget);
    expect(find.text('On'), findsOneWidget);
    expect(find.text('No save file yet'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('Sound')));
    await tester.pump();
    expect(find.text('Off'), findsOneWidget);

    await tester.tap(find.text('Done'));
    await tester.pump();
    expect(find.text('No save file yet'), findsNothing);
  });

  testWidgets('erase is inert without a stored save', (tester) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.byKey(const ValueKey('Settings')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('Erase save')));
    await tester.pump();
    expect(find.text('Tap again to erase'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
