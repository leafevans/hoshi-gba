// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/app_settings.dart';

void main() {
  test('settings default to audio on when no file exists', () async {
    final directory = await Directory.systemTemp.createTemp('hoshi-settings');
    addTearDown(() => directory.delete(recursive: true));
    final settings = await loadSettings(directory.path);
    expect(settings.audio, isTrue);
  });

  test('settings round-trip through the file', () async {
    final directory = await Directory.systemTemp.createTemp('hoshi-settings');
    addTearDown(() => directory.delete(recursive: true));
    await saveSettings(directory.path, const AppSettings(audio: false));
    final settings = await loadSettings(directory.path);
    expect(settings.audio, isFalse);
  });

  test('a malformed settings file falls back to the defaults', () async {
    final directory = await Directory.systemTemp.createTemp('hoshi-settings');
    addTearDown(() => directory.delete(recursive: true));
    await File('${directory.path}/settings.json').writeAsString('not json');
    final settings = await loadSettings(directory.path);
    expect(settings.audio, isTrue);
  });

  test(
    'a missing directory disables persistence instead of throwing',
    () async {
      await saveSettings(null, const AppSettings(audio: false));
      expect((await loadSettings(null)).audio, isTrue);
    },
  );
}
