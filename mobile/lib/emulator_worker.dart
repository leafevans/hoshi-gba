import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

const screenWidth = 240;
const screenHeight = 160;
const _pixels = screenWidth * screenHeight;

Future<void> emulate((SendPort, Uint8List) args) async {
  final (reply, rom) = args;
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
    final source = alloc(rom.length).cast<Uint8>();
    final output = alloc(_pixels * 2).cast<Uint16>();
    var handle = nullptr.cast<Void>();
    try {
      if (source == nullptr || output == nullptr) {
        throw StateError('Allocation failed');
      }
      source.asTypedList(rom.length).setAll(0, rom);
      handle = create(source, rom.length);
      if (handle == nullptr) throw StateError('Could not load demo ROM');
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
      }
    } finally {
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
