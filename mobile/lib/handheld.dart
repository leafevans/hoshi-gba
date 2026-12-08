import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'emulator_worker.dart';

const _frameIntervalMicros = 16743;

Future<Uint8List> loadDemoRom() async {
  final data = await rootBundle.load('assets/mode0_obj.gba');
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

class Handheld extends StatefulWidget {
  const Handheld({super.key, this.loadRom = loadDemoRom});

  final Future<Uint8List> Function() loadRom;
  @override
  State<Handheld> createState() => _HandheldState();
}

class _HandheldState extends State<Handheld>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _frames = ReceivePort();
  final _pressed = <int, int>{};
  SendPort? _worker;
  Isolate? _isolate;
  late final Ticker _ticker;
  ui.Image? _image;
  String? _error;
  bool _active = true, _pending = false;
  int _nextFrame = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _frames.listen(_receive);
    _ticker = createTicker((elapsed) {
      if (!_active ||
          _pending ||
          _worker == null ||
          _error != null ||
          elapsed.inMicroseconds < _nextFrame) {
        return;
      }
      _nextFrame += _frameIntervalMicros;
      if (_nextFrame + _frameIntervalMicros < elapsed.inMicroseconds) {
        _nextFrame = elapsed.inMicroseconds + _frameIntervalMicros;
      }
      _pending = true;
      _worker!.send(_pressed.values.fold<int>(0, (mask, key) => mask | key));
    })..start();
    _start();
  }

  Future<void> _start() async {
    try {
      final bytes = await widget.loadRom();
      if (!mounted) return;
      final isolate = await Isolate.spawn(emulate, (_frames.sendPort, bytes));
      if (mounted) {
        _isolate = isolate;
      } else {
        isolate.kill();
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  void _receive(Object? message) {
    if (!mounted) return;
    if (message is SendPort) _worker = message;
    if (message is String) setState(() => _error = message);
    if (message is TransferableTypedData) {
      ui.decodeImageFromPixels(
        message.materialize().asUint8List(),
        screenWidth,
        screenHeight,
        ui.PixelFormat.rgba8888,
        (image) {
          _pending = false;
          if (!mounted) {
            image.dispose();
            return;
          }
          final previous = _image;
          setState(() => _image = image);
          previous?.dispose();
        },
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => setState(() {
    _active = state == AppLifecycleState.resumed;
    _pressed.clear();
  });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    if (_worker case final worker?) {
      worker.send(null);
    } else {
      _isolate?.kill();
    }
    _frames.close();
    _image?.dispose();
    super.dispose();
  }

  Widget _key(String label, int bit, {bool round = false}) {
    final mask = 1 << bit;
    void release(PointerEvent event) =>
        setState(() => _pressed.remove(event.pointer));
    return Semantics(
      button: true,
      label: label,
      child: Listener(
        key: ValueKey(label),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (_active) setState(() => _pressed[event.pointer] = mask);
        },
        onPointerUp: release,
        onPointerCancel: release,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _pressed.containsValue(mask)
                ? const Color(0xffee8778)
                : round
                ? const Color(0xff983d48)
                : const Color(0xff383a3b),
            shape: round ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: round ? null : BorderRadius.circular(6),
          ),
          child: Text(label),
        ),
      ),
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
                  const Text('HOSHI GBA', style: TextStyle(fontSize: 21)),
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
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(height: 44, child: _key('L', 9)),
                      ),
                      const SizedBox(width: 24),
                      Expanded(
                        child: SizedBox(height: 44, child: _key('R', 8)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      SizedBox(
                        width: 132,
                        height: 132,
                        child: Stack(
                          children: [
                            Positioned(
                              left: 44,
                              top: 0,
                              width: 44,
                              height: 44,
                              child: _key('Up', 6),
                            ),
                            Positioned(
                              left: 0,
                              top: 44,
                              width: 44,
                              height: 44,
                              child: _key('Left', 5),
                            ),
                            Positioned(
                              left: 88,
                              top: 44,
                              width: 44,
                              height: 44,
                              child: _key('Right', 4),
                            ),
                            Positioned(
                              left: 44,
                              top: 88,
                              width: 44,
                              height: 44,
                              child: _key('Down', 7),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 24),
                        child: SizedBox(
                          width: 54,
                          height: 54,
                          child: _key('B', 1, round: true),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 24),
                        child: SizedBox(
                          width: 54,
                          height: 54,
                          child: _key('A', 0, round: true),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(width: 78, height: 44, child: _key('Select', 2)),
                      const SizedBox(width: 16),
                      SizedBox(width: 78, height: 44, child: _key('Start', 3)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
