// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/services.dart';

/// Streams interleaved 16-bit samples to the platform audio output. Every call
/// is best-effort: a missing plugin or a platform failure silences audio
/// instead of stopping the emulator.
class AudioSink {
  AudioSink({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('hoshi_gba/audio');

  final MethodChannel _channel;
  bool _started = false;

  Future<void> start({int sampleRate = 32768, int channels = 2}) async {
    try {
      await _channel.invokeMethod<void>('start', {
        'sampleRate': sampleRate,
        'channels': channels,
      });
      _started = true;
    } on MissingPluginException {
      _started = false;
    } on PlatformException {
      _started = false;
    }
  }

  Future<void> write(Uint8List pcm) async {
    if (!_started || pcm.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('write', pcm);
    } on MissingPluginException {
      _started = false;
    } on PlatformException {
      _started = false;
    }
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Already gone.
    } on PlatformException {
      // Already gone.
    }
  }
}
