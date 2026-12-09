import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'controls.dart';
import 'emulator_session.dart';
import 'rom_loader.dart';
import 'save_slot.dart';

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = EmulatorSession(onError: _report);
    _ticker = createTicker(_tick)..start();
    unawaited(_open(widget.loadRom));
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
      if (!mounted) return;
      setState(() {
        _error = null;
        _nextFrame = 0;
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
                      _OpenButton(onPressed: () => _open(widget.pickRomFile)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  AspectRatio(
                    aspectRatio: 1.5,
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

class _OpenButton extends StatelessWidget {
  const _OpenButton({required this.onPressed});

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
      child: const Text('Open ROM'),
    ),
  );
}
