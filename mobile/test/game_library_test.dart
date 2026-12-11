// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoshi_gba/game_library.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late GameLibrary library;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('hoshi-library-test-');
    library = GameLibrary(rootDirectory: root);
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'cancelling and scanning an empty library do not create files',
    () async {
      expect(await library.importRom(null), isNull);
      expect(await library.listGames(), isEmpty);
      expect(await library.listSaves(), isEmpty);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('default library uses the private storage channel', () async {
    const channel = MethodChannel('hoshi_gba/storage');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'saveDirectory');
      return root.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final game = (await const GameLibrary().importRom(
      _picked(_rom('CARTRIDGE')),
    ))!;
    expect(game.file.parent.parent.path, root.path);
  });

  test('reads cartridge title, size and bytes from a copied ROM', () async {
    final bytes = _rom(' TEST GAME ');
    final source = await File(_at(root, 'picked.GBA')).writeAsBytes(bytes);
    final imported = (await library.importRom(XFile(source.path)))!;
    expect(await source.readAsBytes(), bytes);
    expect(imported.file.path, isNot(source.path));
    expect(imported.title, 'TEST GAME');

    final game = (await library.listGames()).single;
    expect(game.title, 'TEST GAME');
    expect(game.sizeBytes, bytes.length);
    expect(game.file.path, imported.file.path);
    expect(await game.file.readAsBytes(), bytes);
  });

  test('imports a 32 MiB ROM when Android changes the suffix', () async {
    final bytes = _rom('POKEMON FIRE');
    bytes[0xb2] = 0x96;
    // Compute the check byte for this synthetic header's game code.
    bytes[0xbd] =
        (-0x19 - bytes.sublist(0xa0, 0xbd).reduce((a, b) => a + b)) & 0xff;
    final file = await File(_at(root, 'cached.bin')).writeAsBytes(bytes);
    final writer = await file.open(mode: FileMode.append);
    try {
      await writer.truncate(32 * 1024 * 1024);
    } finally {
      await writer.close();
    }
    final game = (await library.importRom(XFile(file.path)))!;
    expect(game.title, 'POKEMON FIRE');
    expect(game.sizeBytes, 32 * 1024 * 1024);
    expect(game.file.path, endsWith('POKEMON_FIRE.gba'));
    expect((await library.listGames()).single.title, game.title);
  });

  test('concurrent duplicate imports preserve both files', () async {
    final first = _rom('FIRST');
    final second = _rom('SECOND');
    final entries = await Future.wait([
      library.importRom(_picked(first)),
      library.importRom(_picked(second)),
    ]);
    expect(entries[0]!.file.path, isNot(entries[1]!.file.path));
    expect(await entries[0]!.file.readAsBytes(), first);
    expect(await entries[1]!.file.readAsBytes(), second);
    final games = await library.listGames();
    expect(games.map((game) => game.title), ['FIRST', 'SECOND']);
  });

  test(
    'uses the filename for a blank header and skips incomplete files',
    () async {
      final imported = (await library.importRom(
        _picked(_rom(''), name: 'fallback.gba'),
      ))!;
      await File(_at(imported.file.parent, 'incomplete.gba')).writeAsBytes([1]);
      await File(_at(imported.file.parent, 'not-rom.txt'))
          .writeAsBytes(_rom('IGNORED'));
      expect((await library.listGames()).single.title, 'fallback');
    },
  );

  test(
    'rejects the wrong extension or size and cleans up failed streams',
    () async {
      await expectLater(
        library.importRom(_picked(_rom('TEST'), name: 'test.zip')),
        throwsFormatException,
      );
      await expectLater(
        library.importRom(_picked(Uint8List(20))),
        throwsFormatException,
      );
      await expectLater(library.importRom(_InterruptedRom()), throwsStateError);

      final largeFile = File(_at(root, 'oversized.gba'));
      final writer = await largeFile.open(mode: FileMode.write);
      try {
        await writer.truncate(32 * 1024 * 1024 + 1);
      } finally {
        await writer.close();
      }
      await expectLater(
        library.importRom(XFile(largeFile.path)),
        throwsFormatException,
      );
      expect(await Directory(_at(root, 'roms')).list().toList(), isEmpty);
    },
  );

  test(
    'lists save metadata without changing bytes or implying a match',
    () async {
      final save = await File(_at(root, 'save-AB12CD.sav'))
          .writeAsBytes([1, 2, 3]);
      await File(_at(root, 'unmatched.sav')).writeAsBytes([4]);
      await File(_at(root, 'settings.json')).writeAsString('{}');
      await library.importRom(_picked(_rom('MATCHED')));

      final saves = await library.listSaves();
      expect(saves.map((entry) => entry.fileName), [
        'save-AB12CD.sav',
        'unmatched.sav',
      ]);
      expect(saves.first.sizeBytes, 3);
      expect(saves.first.gameTitle, 'MATCHED');
      expect(saves.last.gameTitle, isNull);
      expect(await save.readAsBytes(), [1, 2, 3]);

      await library.importRom(_picked(_rom('OTHER')));
      expect((await library.listSaves()).first.gameTitle, isNull);
      expect(await save.readAsBytes(), [1, 2, 3]);
    },
  );
}

String _at(Directory directory, String leaf) =>
    '${directory.path}${Platform.pathSeparator}$leaf';

Uint8List _rom(String title) => Uint8List(256)
  ..setAll(0xa0, title.codeUnits)
  ..setAll(0xac, 'AB12CD'.codeUnits);

XFile _picked(Uint8List bytes, {String name = 'test.gba'}) =>
    XFile.fromData(bytes, name: name, path: name);

class _InterruptedRom extends XFile {
  _InterruptedRom() : super('interrupted.gba');

  @override
  Stream<Uint8List> openRead([int? start, int? end]) async* {
    yield _rom('INTERRUPTED');
    throw StateError('Stream interrupted');
  }
}
