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
  int _generation = 0;

  bool get isReady => _worker != null;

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

  Future<void> close() async {
    _generation++;
    _opening = null;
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
      screenWidth,
      screenHeight,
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
