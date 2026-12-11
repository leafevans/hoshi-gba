// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/game_library.dart';
import 'package:hoshi_gba/home_shell.dart';
import 'package:hoshi_gba/library_chrome.dart';
import 'package:hoshi_gba/main.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

void main() {
  testWidgets('launches in the library and switches all three tabs', (
    tester,
  ) async {
    await tester.pumpWidget(
      const HoshiApp(home: HomeShell(library: _TestLibrary())),
    );
    await tester.pumpAndSettle();
    expect(find.text('还没有游戏'), findsOneWidget);
    expect(find.text('内置演示'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNWidgets(2));
    expect(find.bySemanticsLabel('导入游戏'), findsOneWidget);

    expect(find.text('存档'), findsNothing);
    expect(find.byIcon(LibraryTab.games.filled), findsOneWidget);
    expect(find.byIcon(LibraryTab.saves.outline), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey(LibraryTab.saves)));
    expect(find.byIcon(LibraryTab.saves.filled), findsNothing);
    await tester.pumpAndSettle();
    expect(find.text('还没有存档'), findsOneWidget);
    expect(find.byIcon(LibraryTab.saves.filled), findsOneWidget);
    expect(find.bySemanticsLabel('导入游戏'), findsNothing);

    await tester.tap(find.byKey(const ValueKey(LibraryTab.settings)));
    await tester.pumpAndSettle();
    expect(find.text('跟随系统'), findsOneWidget);
    expect(find.byType(ShadSwitch), findsOneWidget);
  });

  testWidgets('updates the outer shell when system brightness changes', (
    tester,
  ) async {
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    platform.platformBrightnessTestValue = Brightness.light;
    await tester.pumpWidget(
      const HoshiApp(home: HomeShell(library: _TestLibrary())),
    );
    await tester.pumpAndSettle();
    Brightness brightness() =>
        ShadTheme.of(tester.element(find.byType(LibraryNav))).brightness;
    expect(brightness(), Brightness.light);
    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(brightness(), Brightness.dark);
  });
}

class _TestLibrary extends GameLibrary {
  const _TestLibrary();

  @override
  Future<List<LocalGame>> listGames() async => [];

  @override
  Future<List<LocalSave>> listSaves() async => [];
}
