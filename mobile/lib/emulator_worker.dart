// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// services.dart re-exports dart:ui's Size, which would shadow the FFI size type.
import 'package:flutter/services.dart' hide Size;

import 'audio_sink.dart';

const screenWidth = 240;
const screenHeight = 160;

/// Frames between save flushes; about two seconds at 60 Hz.
const _saveInterval = 120;

/// Interleaved stereo samples the mixer can hand over in one frame.
const _audioCapacity = 4096;

typedef _CreateNative = Pointer<Void> Function(Pointer<Uint8>, Size);
typedef _Create = Pointer<Void> Function(Pointer<Uint8>, int);
typedef _StepNative = Int32 Function(
  Pointer<Void>,
  Uint16,
  Pointer<Uint16>,
  Size,
);
typedef _Step = int Function(Pointer<Void>, int, Pointer<Uint16>, int);
typedef _DestroyNative = Void Function(Pointer<Void>);
typedef _Destroy = void Function(Pointer<Void>);
typedef _LoadSaveNative = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _LoadSave = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _SaveSizeNative = Size Function(Pointer<Void>);
typedef _SaveSize = int Function(Pointer<Void>);
typedef _SaveDataNative = Size Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _SaveData = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _ReadAudioNative = Size Function(Pointer<Void>, Pointer<Int16>, Size);
typedef _ReadAudio = int Function(Pointer<Void>, Pointer<Int16>, int);
typedef _FrameSizeNative = Size Function(Pointer<Void>);
typedef _FrameSize = int Function(Pointer<Void>);

/// Typed calls into libhoshi_mobile.so; one instance per isolate.
class _Core {
  _Core(DynamicLibrary library)
    : _create = library.lookupFunction<_CreateNative, _Create>('hoshi_create'),
      _step = library.lookupFunction<_StepNative, _Step>('hoshi_run_frame'),
      _destroy = library.lookupFunction<_DestroyNative, _Destroy>(
        'hoshi_destroy',
      ),
      _loadSave = library.lookupFunction<_LoadSaveNative, _LoadSave>(
        'hoshi_load_save',
      ),
      _saveSize = library.lookupFunction<_SaveSizeNative, _SaveSize>(
        'hoshi_save_size',
      ),
      _saveData = library.lookupFunction<_SaveDataNative, _SaveData>(
        'hoshi_save_data',
      ),
      _readAudio = library.lookupFunction<_ReadAudioNative, _ReadAudio>(
        'hoshi_read_audio',
      ),
      _frameWidth = library.lookupFunction<_FrameSizeNative, _FrameSize>(
        'hoshi_frame_width',
      ),
      _frameHeight = library.lookupFunction<_FrameSizeNative, _FrameSize>(
        'hoshi_frame_height',
      );

  final _Create _create;
  final _Step _step;
  final _Destroy _destroy;
  final _LoadSave _loadSave;
  final _SaveSize _saveSize;
  final _SaveData _saveData;
  final _ReadAudio _readAudio;
  final _FrameSize _frameWidth;
  final _FrameSize _frameHeight;

  Pointer<Void> create(Pointer<Uint8> rom, int size) => _create(rom, size);

  int frameWidth(Pointer<Void> handle) => _frameWidth(handle);

  int frameHeight(Pointer<Void> handle) => _frameHeight(handle);

  int runFrame(
    Pointer<Void> handle,
    int keys,
    Pointer<Uint16> out,
    int pixels,
  ) => _step(handle, keys, out, pixels);

  void destroy(Pointer<Void> handle) => _destroy(handle);

  int loadSave(Pointer<Void> handle, Pointer<Uint8> bytes, int length) =>
      _loadSave(handle, bytes, length);

  int saveSize(Pointer<Void> handle) => _saveSize(handle);

  int saveData(Pointer<Void> handle, Pointer<Uint8> out, int capacity) =>
      _saveData(handle, out, capacity);

  int readAudio(Pointer<Void> handle, Pointer<Int16> out, int capacity) =>
      _readAudio(handle, out, capacity);
}

Future<void> emulate(
  (SendPort, Uint8List, String?, Uint8List?, RootIsolateToken?) args,
) async {
  final (reply, rom, savePath, storedSave, token) = args;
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
    final core = _Core(DynamicLibrary.open('libhoshi_mobile.so'));
    final source = alloc(rom.length).cast<Uint8>();
    final audioBuffer = alloc(_audioCapacity * 2).cast<Int16>();
    var output = nullptr.cast<Uint16>();
    var handle = nullptr.cast<Void>();
    var saveBuffer = nullptr.cast<Uint8>();
    var saveLength = 0;
    var framesSinceSave = 0;
    var audioEnabled = true;
    AudioSink? audio;
    try {
      if (source == nullptr) {
        throw StateError('Allocation failed');
      }
      source.asTypedList(rom.length).setAll(0, rom);
      handle = core.create(source, rom.length);
      if (handle == nullptr) throw StateError('Could not create the emulator');
      // The machine owns its frame size; ask it instead of assuming 240x160.
      final width = core.frameWidth(handle);
      final height = core.frameHeight(handle);
      final pixels = width * height;
      if (width == 0 || height == 0) throw StateError('Core reported no frame');
      output = alloc(pixels * 2).cast<Uint16>();
      if (output == nullptr) throw StateError('Allocation failed');
      saveLength = core.saveSize(handle);
      if (saveLength > 0) {
        saveBuffer = alloc(saveLength).cast<Uint8>();
        // An existing save file wins over the erased state the core starts with.
        if (storedSave != null && storedSave.isNotEmpty) {
          saveBuffer.asTypedList(storedSave.length).setAll(0, storedSave);
          core.loadSave(handle, saveBuffer, storedSave.length);
        }
      }
      final rgb = output.asTypedList(pixels);
      final rgba = Uint8List(pixels * 4);
      if (token != null) {
        BackgroundIsolateBinaryMessenger.ensureInitialized(token);
        audio = AudioSink();
        await audio.start();
      }
      reply.send(inbox.sendPort);
      // The session needs the dimensions before the first frame arrives.
      reply.send([width, height]);
      frames:
      await for (final message in inbox) {
        if (message is! int) {
          if (message is! List) break frames;
          switch (message[0]) {
            case 'audio':
              audioEnabled = message[1] == true;
              if (audio != null) {
                if (audioEnabled) {
                  await audio.start();
                } else {
                  await audio.stop();
                }
              }
            case 'eraseSave':
              if (saveLength > 0 && saveBuffer != nullptr) {
                saveBuffer.asTypedList(saveLength).fillRange(0, saveLength, 0);
                core.loadSave(handle, saveBuffer, saveLength);
                await _persist(core, handle, savePath, saveBuffer, saveLength);
              }
              reply.send('saveErased');
            case 'quit':
              break frames;
          }
          continue;
        }
        final status = core.runFrame(handle, message, output, pixels);
        if (status != 0) throw StateError('Core stopped: $status');
        _convertFrame(rgb, rgba);
        reply.send(TransferableTypedData.fromList([rgba]));
        final samples = core.readAudio(handle, audioBuffer, _audioCapacity);
        if (audioEnabled && audio != null && samples > 0) {
          final pcm = audioBuffer.asTypedList(samples);
          await audio.write(
            pcm.buffer.asUint8List(pcm.offsetInBytes, samples * 2),
          );
        }
        framesSinceSave++;
        if (framesSinceSave >= _saveInterval) {
          framesSinceSave = 0;
          await _persist(core, handle, savePath, saveBuffer, saveLength);
        }
      }
    } finally {
      await audio?.stop();
      await _persist(core, handle, savePath, saveBuffer, saveLength);
      if (audioBuffer != nullptr) free(audioBuffer.cast());
      if (saveBuffer != nullptr) free(saveBuffer.cast());
      if (handle != nullptr) core.destroy(handle);
      free(source.cast());
      if (output != nullptr) free(output.cast());
    }
  } catch (error) {
    reply.send(error.toString());
  } finally {
    inbox.close();
  }
}

/// RGB555 to RGBA8888 for the frame the shell decodes.
void _convertFrame(Uint16List rgb, Uint8List rgba) {
  for (var i = 0; i < rgb.length; i++) {
    final color = rgb[i];
    for (var c = 0; c < 3; c++) {
      final value = (color >> (c * 5)) & 31;
      rgba[i * 4 + c] = (value << 3) | (value >> 2);
    }
    rgba[i * 4 + 3] = 255;
  }
}

/// Writes the current save data to its file. Failures are ignored: the next
/// flush retries, and a missing save must never stop the game.
Future<void> _persist(
  _Core core,
  Pointer<Void> handle,
  String? path,
  Pointer<Uint8> buffer,
  int length,
) async {
  if (path == null || length == 0 || buffer == nullptr) return;
  final written = core.saveData(handle, buffer, length);
  if (written == 0) return;
  try {
    await File(path).writeAsBytes(buffer.asTypedList(written), flush: true);
  } on FileSystemException {
    // Keep running; the next flush retries.
  }
}
