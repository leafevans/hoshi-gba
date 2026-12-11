// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import 'save_slot.dart';

const _headerSize = 0xc0;
const _maxRomSize = 32 * 1024 * 1024;

class LocalGame {
  const LocalGame({
    required this.title,
    required this.sizeBytes,
    required this.file,
  });

  final String title;
  final int sizeBytes;
  final File file;
}

class LocalSave {
  const LocalSave({
    required this.fileName,
    required this.sizeBytes,
    this.gameTitle,
  });

  final String fileName;
  final int sizeBytes;
  final String? gameTitle;
}

/// The app's ROMs live under `roms`; existing save files stay at the root.
class GameLibrary {
  const GameLibrary({this.rootDirectory});

  final Directory? rootDirectory;

  Future<Directory> _root() async {
    final override = rootDirectory;
    if (override != null) return override;
    final path = await appSaveDirectory();
    if (path == null || path.isEmpty) {
      throw StateError('App storage is unavailable.');
    }
    return Directory(path);
  }

  /// Copies a picked ROM without replacing another ROM. Null means the picker
  /// was cancelled; invalid ROM sizes and storage failures are reported.
  Future<LocalGame?> importRom(XFile? source) async {
    if (source == null) return null;
    final name = _leafName(source.name);
    final hasGbaExtension = name.toLowerCase().endsWith('.gba');
    final roms = await _romDirectory(await _root()).create(recursive: true);
    final staging = await roms.createTemp('.import-');
    try {
      final staged = File(_join(staging, 'rom.part'));
      final target = await staged.open(mode: FileMode.write);
      var size = 0;
      try {
        await for (final chunk in source.openRead()) {
          size += chunk.length;
          if (size > _maxRomSize) {
            throw const FormatException('The ROM exceeds 32 MiB.');
          }
          await target.writeFrom(chunk);
        }
      } finally {
        await target.close();
      }
      if (size < _headerSize) {
        throw const FormatException('The ROM has an incomplete GBA header.');
      }
      final header = await _readHeader(staged);
      // Android providers can replace the suffix on the picker's cached copy.
      if (!hasGbaExtension && !_hasGbaHeader(header)) {
        throw const FormatException('Choose a .gba ROM.');
      }
      final stem = hasGbaExtension
          ? name.substring(0, name.length - 4)
          : _cartridgeTitle(header);
      // Reserve the destination exclusively, so concurrent imports cannot
      // replace each other. The scan ignores the empty reservation.
      final destination = await _reserveRom(roms, _safeStem(stem));
      try {
        await staged.rename(destination.path);
      } catch (_) {
        await destination.delete();
        rethrow;
      }
      return _game(header, size, destination);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  /// Lists playable-size ROMs with their cartridge titles and file handles.
  Future<List<LocalGame>> listGames() async {
    final games = [for (final (game, _) in await _catalog(await _root())) game];
    games.sort((a, b) {
      final byTitle = a.title.toLowerCase().compareTo(b.title.toLowerCase());
      return byTitle != 0 ? byTitle : a.file.path.compareTo(b.file.path);
    });
    return games;
  }

  /// Lists save metadata without opening or modifying the saves themselves.
  Future<List<LocalSave>> listSaves() async {
    final root = await _root();
    final titles = <String, String?>{};
    for (final (game, saveName) in await _catalog(root)) {
      if (!titles.containsKey(saveName)) {
        titles[saveName] = game.title;
      } else if (titles[saveName] != game.title) {
        titles[saveName] = null;
      }
    }
    final saves = <LocalSave>[];
    await for (final file in _files(root, '.sav')) {
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file) continue;
      final name = _leafName(file.path);
      saves.add(
        LocalSave(
          fileName: name,
          sizeBytes: stat.size,
          gameTitle: titles[name.toLowerCase()],
        ),
      );
    }
    saves.sort((a, b) => a.fileName.compareTo(b.fileName));
    return saves;
  }

  Future<List<(LocalGame, String)>> _catalog(Directory root) async {
    final games = <(LocalGame, String)>[];
    await for (final file in _files(_romDirectory(root), '.gba')) {
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file ||
          stat.size < _headerSize ||
          stat.size > _maxRomSize) {
        continue;
      }
      try {
        final header = await _readHeader(file);
        if (header.length != _headerSize) continue;
        games.add((
          _game(header, stat.size, file),
          saveFileName(header).toLowerCase(),
        ));
      } on PathNotFoundException {
        // A directory entry may disappear before it can be opened.
      }
    }
    return games;
  }
}

Directory _romDirectory(Directory root) => Directory(_join(root, 'roms'));

String _join(Directory directory, String name) =>
    '${directory.path}${Platform.pathSeparator}$name';

String _leafName(String path) => path.split(RegExp(r'[/\\]')).last;

String _safeStem(String name) {
  final safe = name.replaceAll(RegExp('[^a-zA-Z0-9_-]+'), '_');
  final stem = safe.isEmpty ? 'game' : safe;
  final reserved = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$',
    caseSensitive: false,
  );
  if (reserved.hasMatch(stem)) return '_$stem';
  return stem.length <= 80 ? stem : stem.substring(0, 80);
}

Future<File> _reserveRom(Directory directory, String stem) async {
  for (var i = 1; ; i++) {
    final name = i == 1 ? '$stem.gba' : '${stem}_$i.gba';
    final file = File(_join(directory, name));
    try {
      return await file.create(exclusive: true);
    } on PathExistsException {
      // The suffix lets the import proceed without touching the first file.
    }
  }
}

Stream<File> _files(Directory directory, String extension) async* {
  try {
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && entry.path.toLowerCase().endsWith(extension)) {
        yield entry;
      }
    }
  } on PathNotFoundException {
    // A new library has no directory to scan yet.
  }
}

Future<Uint8List> _readHeader(File file) async {
  final reader = await file.open();
  try {
    return await reader.read(_headerSize);
  } finally {
    await reader.close();
  }
}

bool _hasGbaHeader(Uint8List header) {
  if (header.length < _headerSize || header[0xb2] != 0x96) return false;
  var checksum = -0x19;
  for (var i = 0xa0; i < 0xbd; i++) {
    checksum -= header[i];
  }
  return (checksum & 0xff) == header[0xbd];
}

String _cartridgeTitle(Uint8List header) => String.fromCharCodes(
  header.getRange(0xa0, 0xac).takeWhile((byte) => byte != 0),
).replaceAll(RegExp(r'[^ -~]'), '').trim();

LocalGame _game(Uint8List header, int size, File file) {
  final title = _cartridgeTitle(header);
  final name = _leafName(file.path);
  return LocalGame(
    title: title.isNotEmpty ? title : name.substring(0, name.length - 4),
    sizeBytes: size,
    file: file,
  );
}
