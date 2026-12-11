// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/services.dart';

const _channel = MethodChannel('hoshi_gba/storage');

/// Directory the app may keep save files in, or null when no platform handler
/// answers (unit tests and desktop runs).
Future<String?> appSaveDirectory() async {
  try {
    return await _channel.invokeMethod<String>('saveDirectory');
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

/// Save files are named after the six-byte cartridge game code, so two ROMs
/// can never share one file.
String saveFileName(Uint8List rom) {
  final code = rom.length >= 0xb2
      ? String.fromCharCodes(rom.sublist(0xac, 0xb2))
      : 'unknown';
  final safe = code.replaceAll(RegExp('[^A-Za-z0-9]'), '_');
  return 'save-$safe.sav';
}
