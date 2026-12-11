// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:convert';
import 'dart:io';

/// User preferences, kept next to the save files so they survive restarts.
class AppSettings {
  const AppSettings({this.audio = true});

  /// Whether the core's audio is sent to the platform output.
  final bool audio;

  AppSettings copyWith({bool? audio}) =>
      AppSettings(audio: audio ?? this.audio);
}

const _fileName = 'settings.json';

/// Reads the settings file; a missing, unreadable, or malformed file falls back
/// to the defaults so a bad file can never stop the app.
Future<AppSettings> loadSettings(String? directory) async {
  if (directory == null) return const AppSettings();
  try {
    final decoded = jsonDecode(
      await File('$directory/$_fileName').readAsString(),
    );
    if (decoded is Map) return AppSettings(audio: decoded['audio'] != false);
  } on Object {
    // Fall through to the defaults.
  }
  return const AppSettings();
}

/// Writes the settings file. Failures are ignored: preferences are best effort.
Future<void> saveSettings(String? directory, AppSettings settings) async {
  if (directory == null) return;
  try {
    await File('$directory/$_fileName')
        .writeAsString(jsonEncode({'audio': settings.audio}), flush: true);
  } on FileSystemException {
    // Keep running with the in-memory value.
  }
}
