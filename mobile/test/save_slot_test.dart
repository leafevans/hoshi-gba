// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/save_slot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('save files are named after the cartridge game code', () {
    final rom = Uint8List(0x100);
    for (final (index, code) in [0x41, 0x42, 0x43, 0x44, 0x45, 0x46].indexed) {
      rom[0xac + index] = code;
    }
    expect(saveFileName(rom), 'save-ABCDEF.sav');
  });

  test('a headerless ROM still gets a usable file name', () {
    expect(saveFileName(Uint8List(16)), 'save-unknown.sav');
  });

  test('a non-alphanumeric game code cannot escape the save directory', () {
    final rom = Uint8List(0x100);
    for (final (index, code) in [0x2e, 0x2e, 0x2f, 0x2f, 0x20, 0x20].indexed) {
      rom[0xac + index] = code;
    }
    expect(saveFileName(rom), 'save-______.sav');
  });

  test('without a platform handler persistence is skipped', () async {
    expect(await appSaveDirectory(), isNull);
  });
}
