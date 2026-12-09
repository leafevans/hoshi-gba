// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/widgets.dart';

import 'handheld.dart';

void main() => runApp(
  WidgetsApp(
    color: const Color(0xff191a1b),
    debugShowCheckedModeBanner: false,
    builder: (context, child) => const Handheld(),
  ),
);
