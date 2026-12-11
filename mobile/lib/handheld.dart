// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'app_settings.dart';
import 'controls.dart';
import 'emulator_session.dart';
import 'emulator_worker.dart' show screenHeight, screenWidth;
import 'rom_loader.dart';
import 'save_slot.dart';
import 'settings_panel.dart';

const _frameIntervalMicros = 16743;

/// Handheld screen: pixel display, touch gamepad, and ROM switching.
class Handheld extends StatefulWidget {
  const Handheld({
    super.key,
    this.loadRom = loadBundledRom,
    this.pickRomFile = pickRom,
    this.findSaveDirectory = appSaveDirectory,
  });

  /// Supplies the ROM shown on launch.
  final Future<Uint8List?> Function() loadRom;

  /// Supplies a ROM chosen by the user; null means the user cancelled.
  final Future<Uint8List?> Function() pickRomFile;

  /// Directory for save files; null disables persistence.
  final Future<String?> Function() findSaveDirectory;

  @override
  State<Handheld> createState() => _HandheldState();
}

class _HandheldState extends State<Handheld>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final EmulatorSession _session;
  late final Ticker _ticker;
  ui.Image? _image;
  String? _error;
  int _mask = 0;
  bool _active = true;
  bool _busy = false;
  int _nextFrame = 0;
  AppSettings _settings = const AppSettings();
  String? _settingsDirectory;
  String? _savePath;
  int? _saveSize;
  bool _showSettings = false;
  bool _confirmErase = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = EmulatorSession(onError: _report);
    _ticker = createTicker(_tick)..start();
    // Settings must be loaded before the first ROM opens, or the default
    // "audio on" would overwrite a stored "audio off" a moment later.
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    await _loadSettings();
    await _open(widget.loadRom);
  }

  Future<void> _loadSettings() async {
    final directory = await widget.findSaveDirectory();
    final settings = await loadSettings(directory);
    if (!mounted) return;
    setState(() {
      _settingsDirectory = directory;
      _settings = settings;
    });
    _session.setAudio(settings.audio);
  }

  Future<void> _setAudio(bool enabled) async {
    setState(() => _settings = _settings.copyWith(audio: enabled));
    _session.setAudio(enabled);
    await saveSettings(_settingsDirectory, _settings);
  }

  Future<int?> _savedSize(String? path) async {
    if (path == null) return null;
    try {
      // length() throws when the file is missing, which is the "no save" case.
      return await File(path).length();
    } on FileSystemException {
      return null;
    }
  }

  /// The first tap arms the erase, the second performs it.
  Future<void> _eraseSave() async {
    final path = _savePath;
    if (path == null) return;
    if (!_confirmErase) {
      setState(() => _confirmErase = true);
      return;
    }
    try {
      await _session.eraseSave();
      final size = await _savedSize(path);
      if (!mounted) return;
      setState(() {
        _confirmErase = false;
        _saveSize = size;
      });
    } catch (error) {
      _report(error.toString());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _session.dispose();
    _image?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() {
      _active = state == AppLifecycleState.resumed;
      _mask = 0;
    });
  }

  void _report(String message) {
    if (mounted) setState(() => _error = message);
  }

  Future<void> _open(Future<Uint8List?> Function() source) async {
    try {
      final rom = await source();
      if (rom == null) return;
      final directory = await widget.findSaveDirectory();
      String? savePath;
      Uint8List? storedSave;
      if (directory != null) {
        savePath = '$directory/${saveFileName(rom)}';
        final file = File(savePath);
        if (file.existsSync()) storedSave = await file.readAsBytes();
      }
      await _session.open(rom, savePath: savePath, saveBytes: storedSave);
      _session.setAudio(_settings.audio);
      final size = await _savedSize(savePath);
      if (!mounted) return;
      setState(() {
        _error = null;
        _nextFrame = 0;
        _savePath = savePath;
        _saveSize = size;
      });
    } catch (error) {
      _report(error.toString());
    }
  }

  void _tick(Duration elapsed) {
    if (!_active || _busy || _error != null || !_session.isReady) return;
    if (elapsed.inMicroseconds < _nextFrame) return;
    _nextFrame = elapsed.inMicroseconds + _frameIntervalMicros;
    _busy = true;
    _session
        .step(_mask)
        .then(
          (image) {
            _busy = false;
            if (!mounted) {
              image.dispose();
              return;
            }
            final previous = _image;
            setState(() => _image = image);
            previous?.dispose();
          },
          onError: (Object error) {
            _busy = false;
            _report(error.toString());
          },
        );
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: const Color(0xff191a1b),
    child: SafeArea(
      child: DefaultTextStyle(
        style: const TextStyle(
          color: Color(0xfff5f0ea),
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'HOSHI GBA',
                          style: TextStyle(fontSize: 21),
                        ),
                      ),
                      _HeaderButton(
                        key: const ValueKey('Settings'),
                        label: 'Settings',
                        onPressed: () =>
                            setState(() => _showSettings = !_showSettings),
                      ),
                      const SizedBox(width: 8),
                      _HeaderButton(
                        label: 'Open ROM',
                        onPressed: () => _open(widget.pickRomFile),
                      ),
                    ],
                  ),
                  if (_showSettings) ...[
                    const SizedBox(height: 12),
                    SettingsPanel(
                      audio: _settings.audio,
                      onAudioChanged: _setAudio,
                      saveName: _savePath?.split(RegExp(r'[/\\]')).last,
                      saveSize: _saveSize,
                      confirmingErase: _confirmErase,
                      onErase: _eraseSave,
                      onClose: () => setState(() {
                        _showSettings = false;
                        _confirmErase = false;
                      }),
                    ),
                  ],
                  const SizedBox(height: 16),
                  AspectRatio(
                    // GB is 10:9, the GBA is 3:2; take the shape from the
                    // frame the machine actually produced.
                    aspectRatio: _image == null
                        ? screenWidth / screenHeight
                        : _image!.width / _image!.height,
                    child: ColoredBox(
                      color: const Color(0xff080909),
                      child: _error != null
                          ? Center(
                              child: Text(_error!, textAlign: TextAlign.center),
                            )
                          : RawImage(
                              image: _image,
                              fit: BoxFit.contain,
                              filterQuality: ui.FilterQuality.none,
                            ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Gamepad(enabled: _active, onMask: (mask) => _mask = mask),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _HeaderButton extends StatelessWidget {
  const _HeaderButton({
    super.key,
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onPressed,
    behavior: HitTestBehavior.opaque,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xff383a3b),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label),
    ),
  );
}
