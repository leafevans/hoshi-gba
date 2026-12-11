// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'emulator_worker.dart';

/// Drives the emulator isolate: one ROM at a time, one frame per [step].
///
/// The isolate owns the native handle, so [close] ends it before another ROM is
/// opened. Frames arrive as decoded images; a superseded ROM cannot deliver one.
class EmulatorSession {
  EmulatorSession({required this.onError}) {
    _port.listen(_receive);
  }

  /// Reported when the isolate cannot start or the core stops.
  final void Function(String message) onError;

  final ReceivePort _port = ReceivePort();
  SendPort? _worker;
  Isolate? _isolate;
  Completer<ui.Image>? _waiting;
  Completer<void>? _opening;
  Completer<void>? _erasing;
  int _generation = 0;
  int _frameWidth = screenWidth;
  int _frameHeight = screenHeight;

  bool get isReady => _worker != null;

  /// Dimensions of the frames the open machine produces.
  int get frameWidth => _frameWidth;
  int get frameHeight => _frameHeight;

  /// Opens [rom]. When [savePath] is set, [saveBytes] seeds the save device and
  /// the isolate writes the save back to that file.
  Future<void> open(
    Uint8List rom, {
    String? savePath,
    Uint8List? saveBytes,
  }) async {
    await close();
    final generation = ++_generation;
    final opening = _opening = Completer<void>();
    final isolate = await Isolate.spawn(emulate, (
      _port.sendPort,
      rom,
      savePath,
      saveBytes,
      ui.RootIsolateToken.instance,
    ));
    if (generation != _generation) {
      isolate.kill(priority: Isolate.immediate);
      return;
    }
    _isolate = isolate;
    await opening.future;
  }

  /// Runs one frame with the pressed-key mask and resolves with its image.
  Future<ui.Image> step(int keys) {
    final worker = _worker;
    final waiting = _waiting = Completer<ui.Image>();
    if (worker == null) {
      _waiting = null;
      throw StateError('No emulator session is open');
    }
    worker.send(keys);
    return waiting.future;
  }

  /// Turns the platform audio output on or off. A closed session ignores it.
  void setAudio(bool enabled) {
    _worker?.send(['audio', enabled]);
  }

  /// Clears the cartridge save in the core and writes the erased image to its
  /// file. Completes when the isolate has done both.
  Future<void> eraseSave() {
    final worker = _worker;
    if (worker == null) throw StateError('No emulator session is open');
    final done = _erasing = Completer<void>();
    worker.send(['eraseSave']);
    return done.future;
  }

  Future<void> close() async {
    _generation++;
    _opening = null;
    final erasing = _erasing;
    _erasing = null;
    erasing?.completeError(StateError('Emulator session closed'));
    final waiting = _waiting;
    _waiting = null;
    waiting?.completeError(StateError('Emulator session closed'));
    final worker = _worker;
    _worker = null;
    if (worker == null) {
      _isolate?.kill(priority: Isolate.immediate);
    } else {
      worker.send(null);
    }
    _isolate = null;
  }

  void dispose() {
    close();
    _port.close();
  }

  void _receive(Object? message) {
    switch (message) {
      case final SendPort worker:
        _worker = worker;
        _opening?.complete();
        _opening = null;
      case 'saveErased':
        _erasing?.complete();
        _erasing = null;
      case [final int width, final int height]:
        _frameWidth = width;
        _frameHeight = height;
      case final String error:
        _opening = null;
        _fail(error);
      case final TransferableTypedData data:
        _decode(data);
    }
  }

  void _decode(TransferableTypedData data) {
    final waiting = _waiting;
    _waiting = null;
    if (waiting == null) return;
    ui.decodeImageFromPixels(
      data.materialize().asUint8List(),
      _frameWidth,
      _frameHeight,
      ui.PixelFormat.rgba8888,
      (image) => waiting.complete(image),
    );
  }

  void _fail(String message) {
    final waiting = _waiting;
    _waiting = null;
    waiting?.completeError(StateError(message));
    onError(message);
  }
}
