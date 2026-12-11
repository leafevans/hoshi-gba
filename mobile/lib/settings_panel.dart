// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'package:flutter/widgets.dart';

/// Inline settings card: sound, the cartridge save, and the erase action.
class SettingsPanel extends StatelessWidget {
  const SettingsPanel({
    super.key,
    required this.audio,
    required this.onAudioChanged,
    required this.saveName,
    required this.saveSize,
    required this.confirmingErase,
    required this.onErase,
    required this.onClose,
  });

  /// Whether the core's audio output is enabled.
  final bool audio;

  /// Called when the sound toggle changes.
  final ValueChanged<bool> onAudioChanged;

  /// File name of the cartridge save, or null when none is stored.
  final String? saveName;

  /// Current save file size in bytes, when known.
  final int? saveSize;

  /// True while the erase button waits for a second tap.
  final bool confirmingErase;

  /// Called when the erase button is tapped; the screen asks twice.
  final VoidCallback onErase;

  /// Called when the panel should close.
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
    decoration: BoxDecoration(
      color: const Color(0xff232526),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text('Settings', style: TextStyle(fontSize: 16)),
            ),
            _TextButton(label: 'Done', onPressed: onClose),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Expanded(child: Text('Sound')),
            Text(
              audio ? 'On' : 'Off',
              style: const TextStyle(color: Color(0xffa9a49d)),
            ),
            const SizedBox(width: 10),
            _Toggle(
              key: const ValueKey('Sound'),
              value: audio,
              onChanged: onAudioChanged,
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(height: 1, color: const Color(0xff383a3b)),
        const SizedBox(height: 14),
        const Text('Cartridge save'),
        const SizedBox(height: 4),
        Text(
          saveName == null
              ? 'No save file yet'
              : '$saveName (${_formatSize(saveSize)})',
          style: const TextStyle(color: Color(0xffa9a49d)),
        ),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerLeft,
          child: _TextButton(
            key: const ValueKey('Erase save'),
            label: confirmingErase ? 'Tap again to erase' : 'Erase save',
            onPressed: saveName == null ? null : onErase,
          ),
        ),
      ],
    ),
  );
}

String _formatSize(int? bytes) {
  if (bytes == null) return 'size unknown';
  if (bytes < 1024) return '$bytes B';
  return '${(bytes / 1024).toStringAsFixed(1)} KiB';
}

class _Toggle extends StatelessWidget {
  const _Toggle({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: () => onChanged(!value),
    behavior: HitTestBehavior.opaque,
    child: Container(
      width: 46,
      height: 26,
      padding: const EdgeInsets.all(3),
      alignment: value ? Alignment.centerRight : Alignment.centerLeft,
      decoration: BoxDecoration(
        color: value ? const Color(0xff8f4a4a) : const Color(0xff383a3b),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Container(
        width: 20,
        height: 20,
        decoration: const BoxDecoration(
          color: Color(0xfff5f0ea),
          shape: BoxShape.circle,
        ),
      ),
    ),
  );
}

class _TextButton extends StatelessWidget {
  const _TextButton({super.key, required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onPressed,
    behavior: HitTestBehavior.opaque,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xff383a3b),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: onPressed == null
              ? const Color(0xff6f6a64)
              : const Color(0xfff5f0ea),
        ),
      ),
    ),
  );
}
