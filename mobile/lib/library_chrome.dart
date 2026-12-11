// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

// Reference the Phosphor font assets directly: the HarmonyOS Flutter fork makes
// IconData final, so the package's IconData subclass cannot compile there.
abstract final class ShellIcons {
  static const gameController = IconData(
    0xe26e,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const gameControllerFilled = IconData(
    0xe26e,
    fontFamily: 'PhosphorFill',
    fontPackage: 'phosphor_flutter',
  );
  static const floppyDisk = IconData(
    0xe248,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const floppyDiskFilled = IconData(
    0xe248,
    fontFamily: 'PhosphorFill',
    fontPackage: 'phosphor_flutter',
  );
  static const gearSix = IconData(
    0xe272,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const gearSixFilled = IconData(
    0xe272,
    fontFamily: 'PhosphorFill',
    fontPackage: 'phosphor_flutter',
  );
  static const plus = IconData(
    0xe3d4,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const play = IconData(
    0xe3d0,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const sun = IconData(
    0xe472,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const speakerHigh = IconData(
    0xe44a,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
  );
  static const caretRight = IconData(
    0xe13a,
    fontFamily: 'PhosphorRegular',
    fontPackage: 'phosphor_flutter',
    matchTextDirection: true,
  );
}

const libraryBarHeight = 60.0;
const libraryNavHeight = 56.0;

enum LibraryTab {
  games('游戏库', ShellIcons.gameController, ShellIcons.gameControllerFilled),
  saves('存档', ShellIcons.floppyDisk, ShellIcons.floppyDiskFilled),
  settings('设置', ShellIcons.gearSix, ShellIcons.gearSixFilled);

  const LibraryTab(this.label, this.outline, this.filled);
  final String label;
  final IconData outline;
  final IconData filled;
}

class GlassBar extends StatelessWidget {
  const GlassBar({super.key, required this.child, this.bottom = false});

  final Widget child;
  final bool bottom;

  static final _blur = ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12);

  @override
  Widget build(BuildContext context) {
    final colors = ShadTheme.of(context).colorScheme;
    final divider = BorderSide(
      color: colors.border,
      width: 1 / MediaQuery.devicePixelRatioOf(context),
    );
    return ClipRect(
      child: BackdropFilter(
        filter: _blur,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.background.withValues(alpha: .88),
            border: bottom ? Border(top: divider) : Border(bottom: divider),
          ),
          child: SafeArea(top: !bottom, bottom: bottom, child: child),
        ),
      ),
    );
  }
}

class LibraryNav extends StatelessWidget {
  const LibraryNav({super.key, required this.tab, required this.onSelect});

  final LibraryTab tab;
  final ValueChanged<LibraryTab> onSelect;

  @override
  Widget build(BuildContext context) => GlassBar(
    bottom: true,
    child: SizedBox(
      height: libraryNavHeight,
      child: Row(
        children: [
          for (final item in LibraryTab.values)
            Expanded(
              child: _NavItem(
                key: ValueKey(item),
                tab: item,
                selected: tab == item,
                onPressed: () => onSelect(item),
              ),
            ),
        ],
      ),
    ),
  );
}

class _NavItem extends StatefulWidget {
  const _NavItem({
    super.key,
    required this.tab,
    required this.selected,
    required this.onPressed,
  });
  final LibraryTab tab;
  final bool selected;
  final VoidCallback onPressed;

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  bool _pressed = false;
  bool _showFocus = false;

  @override
  Widget build(BuildContext context) {
    final colors = ShadTheme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: widget.tab.label,
      selected: widget.selected,
      onTap: widget.onPressed,
      child: FocusableActionDetector(
        onShowFocusHighlight: (value) => setState(() => _showFocus = value),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onPressed();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onPressed,
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: _showFocus ? Border.all(color: colors.ring) : null,
              ),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: AnimatedScale(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 100),
                  scale: _pressed ? .88 : 1,
                  child: Icon(
                    widget.selected ? widget.tab.filled : widget.tab.outline,
                    size: 25,
                    color: widget.selected
                        ? colors.foreground
                        : colors.mutedForeground,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
