// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/widgets.dart';

/// GBA keypad bits in KEYINPUT order: A, B, Select, Start, Right, Left, Up,
/// Down, R, L.
enum PadKey {
  a(0, 'A'),
  b(1, 'B'),
  select(2, 'Select'),
  start(3, 'Start'),
  right(4, 'Right'),
  left(5, 'Left'),
  up(6, 'Up'),
  down(7, 'Down'),
  r(8, 'R'),
  l(9, 'L');

  const PadKey(this.bit, this.label);

  final int bit;
  final String label;

  int get mask => 1 << bit;
}

/// Touch gamepad. Tracks one finger per key so chords such as Right+A work, and
/// reports the combined mask instead of individual presses.
class Gamepad extends StatefulWidget {
  const Gamepad({super.key, required this.enabled, required this.onMask});

  final bool enabled;
  final ValueChanged<int> onMask;

  @override
  State<Gamepad> createState() => _GamepadState();
}

class _GamepadState extends State<Gamepad> {
  final _pointers = <int, PadKey>{};

  int get _mask => _pointers.values.fold(0, (mask, key) => mask | key.mask);

  @override
  void didUpdateWidget(Gamepad oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) _releaseAll();
  }

  void _press(PointerDownEvent event, PadKey key) {
    if (!widget.enabled) return;
    setState(() => _pointers[event.pointer] = key);
    widget.onMask(_mask);
  }

  void _release(PointerEvent event) {
    if (!_pointers.containsKey(event.pointer)) return;
    setState(() => _pointers.remove(event.pointer));
    widget.onMask(_mask);
  }

  void _releaseAll() {
    if (_pointers.isEmpty) return;
    setState(_pointers.clear);
    widget.onMask(0);
  }

  Widget _key(PadKey key, {bool round = false, required Widget child}) =>
      Semantics(
        button: true,
        label: key.label,
        child: Listener(
          key: ValueKey(key.label),
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) => _press(event, key),
          onPointerUp: _release,
          onPointerCancel: _release,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: _pointers.containsValue(key)
                  ? const Color(0xffee8778)
                  : round
                  ? const Color(0xff983d48)
                  : const Color(0xff383a3b),
              shape: round ? BoxShape.circle : BoxShape.rectangle,
              borderRadius: round ? null : BorderRadius.circular(6),
            ),
            child: Center(child: child),
          ),
        ),
      );

  Widget _label(PadKey key) => Text(key.label);

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Row(
        children: [
          Expanded(
            child: SizedBox(
              height: 44,
              child: _key(PadKey.l, child: _label(PadKey.l)),
            ),
          ),
          const SizedBox(width: 24),
          Expanded(
            child: SizedBox(
              height: 44,
              child: _key(PadKey.r, child: _label(PadKey.r)),
            ),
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
                  child: _key(PadKey.up, child: _label(PadKey.up)),
                ),
                Positioned(
                  left: 0,
                  top: 44,
                  width: 44,
                  height: 44,
                  child: _key(PadKey.left, child: _label(PadKey.left)),
                ),
                Positioned(
                  left: 88,
                  top: 44,
                  width: 44,
                  height: 44,
                  child: _key(PadKey.right, child: _label(PadKey.right)),
                ),
                Positioned(
                  left: 44,
                  top: 88,
                  width: 44,
                  height: 44,
                  child: _key(PadKey.down, child: _label(PadKey.down)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: SizedBox(
              width: 54,
              height: 54,
              child: _key(PadKey.b, round: true, child: _label(PadKey.b)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: SizedBox(
              width: 54,
              height: 54,
              child: _key(PadKey.a, round: true, child: _label(PadKey.a)),
            ),
          ),
        ],
      ),
      const SizedBox(height: 20),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 78,
            height: 44,
            child: _key(PadKey.select, child: _label(PadKey.select)),
          ),
          const SizedBox(width: 16),
          SizedBox(
            width: 78,
            height: 44,
            child: _key(PadKey.start, child: _label(PadKey.start)),
          ),
        ],
      ),
    ],
  );
}
