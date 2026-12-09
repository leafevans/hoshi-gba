import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

const screenWidth = 240;
const screenHeight = 160;
const _pixels = screenWidth * screenHeight;

/// Frames between save flushes; about two seconds at 60 Hz.
const _saveInterval = 120;

Future<void> emulate((SendPort, Uint8List, String?, Uint8List?) args) async {
  final (reply, rom, savePath, storedSave) = args;
  final inbox = ReceivePort();
  try {
    final libc = DynamicLibrary.open('libc.so');
    final alloc = libc
        .lookupFunction<
          Pointer<Void> Function(Size),
          Pointer<Void> Function(int)
        >('malloc');
    final free = libc
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('free');
    final core = DynamicLibrary.open('libhoshi_mobile.so');
    final create = core
        .lookupFunction<
          Pointer<Void> Function(Pointer<Uint8>, Size),
          Pointer<Void> Function(Pointer<Uint8>, int)
        >('hoshi_create');
    final step = core
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint16, Pointer<Uint16>, Size),
          int Function(Pointer<Void>, int, Pointer<Uint16>, int)
        >('hoshi_run_frame');
    final destroy = core
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('hoshi_destroy');
    final loadSave = core
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint8>, Size),
          int Function(Pointer<Void>, Pointer<Uint8>, int)
        >('hoshi_load_save');
    final saveSize = core
        .lookupFunction<
          Size Function(Pointer<Void>),
          int Function(Pointer<Void>)
        >('hoshi_save_size');
    final readSave = core
        .lookupFunction<
          Size Function(Pointer<Void>, Pointer<Uint8>, Size),
          int Function(Pointer<Void>, Pointer<Uint8>, int)
        >('hoshi_save_data');
    final source = alloc(rom.length).cast<Uint8>();
    final output = alloc(_pixels * 2).cast<Uint16>();
    var handle = nullptr.cast<Void>();
    var saveBuffer = nullptr.cast<Uint8>();
    var saveLength = 0;
    var framesSinceSave = 0;
    try {
      if (source == nullptr || output == nullptr) {
        throw StateError('Allocation failed');
      }
      source.asTypedList(rom.length).setAll(0, rom);
      handle = create(source, rom.length);
      if (handle == nullptr) throw StateError('Could not load demo ROM');
      saveLength = saveSize(handle);
      if (saveLength > 0) {
        saveBuffer = alloc(saveLength).cast<Uint8>();
        // An existing save file wins over the erased state the core starts with.
        if (storedSave != null && storedSave.isNotEmpty) {
          saveBuffer.asTypedList(storedSave.length).setAll(0, storedSave);
          loadSave(handle, saveBuffer, storedSave.length);
        }
      }
      final rgb = output.asTypedList(_pixels);
      final rgba = Uint8List(_pixels * 4);
      reply.send(inbox.sendPort);
      await for (final message in inbox) {
        if (message is! int) break;
        final status = step(handle, message, output, _pixels);
        if (status != 0) throw StateError('Core stopped: $status');
        for (var i = 0; i < _pixels; i++) {
          final color = rgb[i];
          for (var c = 0; c < 3; c++) {
            final value = (color >> (c * 5)) & 31;
            rgba[i * 4 + c] = (value << 3) | (value >> 2);
          }
          rgba[i * 4 + 3] = 255;
        }
        reply.send(TransferableTypedData.fromList([rgba]));
        framesSinceSave++;
        if (framesSinceSave >= _saveInterval) {
          framesSinceSave = 0;
          await _persist(savePath, saveBuffer, saveLength, readSave, handle);
        }
      }
    } finally {
      await _persist(savePath, saveBuffer, saveLength, readSave, handle);
      if (saveBuffer != nullptr) free(saveBuffer.cast());
      if (handle != nullptr) destroy(handle);
      free(source.cast());
      free(output.cast());
    }
  } catch (error) {
    reply.send(error.toString());
  } finally {
    inbox.close();
  }
}

/// Writes the current save data to its file. Failures are ignored: the next
/// flush retries, and a missing save must never stop the game.
Future<void> _persist(
  String? path,
  Pointer<Uint8> buffer,
  int length,
  int Function(Pointer<Void>, Pointer<Uint8>, int) read,
  Pointer<Void> handle,
) async {
  if (path == null || length == 0 || buffer == nullptr) return;
  final written = read(handle, buffer, length);
  if (written == 0) return;
  try {
    await File(path).writeAsBytes(buffer.asTypedList(written), flush: true);
  } on FileSystemException {
    // Keep running; the next flush retries.
  }
}
