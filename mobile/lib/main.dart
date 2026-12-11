// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'home_shell.dart';

void main() => runApp(const HoshiApp());

class HoshiApp extends StatelessWidget {
  const HoshiApp({super.key, this.home = const HomeShell()});

  final Widget home;

  @override
  Widget build(BuildContext context) => ShadApp(
    title: 'HoshiGBA',
    theme: ShadThemeData(
      brightness: Brightness.light,
      colorScheme: const ShadZincColorScheme.light(),
      radius: const BorderRadius.all(Radius.circular(8)),
    ),
    darkTheme: ShadThemeData(
      brightness: Brightness.dark,
      colorScheme: const ShadZincColorScheme.dark(),
      radius: const BorderRadius.all(Radius.circular(8)),
    ),
    home: home,
  );
}
