// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import 'dart:async';

import 'package:file_selector/file_selector.dart';
// Keep the SDK entry point for Flutter versions before the Material split.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show MaterialPageRoute;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'app_settings.dart';
import 'game_library.dart';
import 'handheld.dart';
import 'library_chrome.dart';
import 'rom_loader.dart';
import 'save_slot.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, this.library, this.pickFile = _pickFile});

  final GameLibrary? library;
  final Future<XFile?> Function() pickFile;

  static Future<XFile?> _pickFile() => openFile(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'Game Boy Advance', extensions: ['gba']),
    ],
  );

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  late final _library = widget.library ?? const GameLibrary();
  LibraryTab _tab = LibraryTab.games;
  late Future<List<LocalGame>> _games = _library.listGames();
  late Future<List<LocalSave>> _saves = _library.listSaves();
  late Future<bool> _audio = _loadAudio();
  bool _importing = false;
  bool _saving = false;

  Future<bool> _loadAudio() async =>
      (await loadSettings(await appSaveDirectory())).audio;

  void _message(String text) =>
      ShadToaster.of(context).show(ShadToast(title: Text(text)));

  Future<void> _import() async {
    if (_importing) return;
    setState(() => _importing = true);
    try {
      final game = await _library.importRom(await widget.pickFile());
      if (!mounted || game == null) return;
      setState(() => _games = _library.listGames());
      _message('已导入：${game.title}');
    } on FormatException {
      if (mounted) _message('请选择有效的 .gba 文件。');
    } on StateError {
      if (mounted) _message('无法访问应用存储。');
    } on Exception {
      if (mounted) _message('导入失败，请重试。');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _play(Future<Uint8List?> Function() loadRom) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: Handheld(loadRom: loadRom),
        ),
      ),
    );
    if (!mounted) return;
    setState(() {
      if (_tab == LibraryTab.saves) _saves = _library.listSaves();
      if (_tab == LibraryTab.settings) _audio = _loadAudio();
    });
  }

  Future<void> _setAudio(bool enabled) async {
    setState(() {
      _saving = true;
      _audio = Future.value(enabled);
    });
    try {
      await saveSettings(await appSaveDirectory(), AppSettings(audio: enabled));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _select(LibraryTab tab) {
    if (_tab == tab) return;
    setState(() {
      _tab = tab;
      if (tab == LibraryTab.saves) _saves = _library.listSaves();
      if (tab == LibraryTab.settings) _audio = _loadAudio();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final inset = MediaQuery.paddingOf(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value:
          (theme.brightness == Brightness.dark
                  ? SystemUiOverlayStyle.light
                  : SystemUiOverlayStyle.dark)
              .copyWith(
                statusBarColor: const Color(0x00000000),
                systemNavigationBarColor: const Color(0x00000000),
                systemNavigationBarContrastEnforced: false,
              ),
      child: ColoredBox(
        color: theme.colorScheme.background,
        child: Stack(
          children: [
            Positioned.fill(
              child: SafeArea(
                top: false,
                bottom: false,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: CustomScrollView(
                      key: PageStorageKey(_tab),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(
                            20,
                            inset.top + libraryBarHeight + 24,
                            20,
                            inset.bottom + libraryNavHeight + 20,
                          ),
                          sliver: switch (_tab) {
                            LibraryTab.games => _gamesView(),
                            LibraryTab.saves => _savesView(),
                            LibraryTab.settings => _settingsView(),
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: GlassBar(
                child: SizedBox(
                  height: libraryBarHeight,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _tab == LibraryTab.games ? 'HoshiGBA' : _tab.label,
                            style: theme.textTheme.h4.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (_tab == LibraryTab.games)
                          ShadTooltip(
                            builder: (context) => const Text('导入游戏'),
                            child: Semantics(
                              label: '导入游戏',
                              child: ShadButton.ghost(
                                width: 44,
                                height: 44,
                                padding: EdgeInsets.zero,
                                enabled: !_importing,
                                onPressed: _import,
                                child: const Icon(ShellIcons.plus, size: 20),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: LibraryNav(tab: _tab, onSelect: _select),
            ),
          ],
        ),
      ),
    );
  }

  Widget _gamesView() => FutureBuilder<List<LocalGame>>(
    future: _games,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return _state(
          '无法读取游戏库',
          retry: () => setState(() => _games = _library.listGames()),
        );
      }
      final games = snapshot.data;
      if (games == null) return _state('正在读取…');
      return SliverList.builder(
        itemCount: games.length + 2,
        itemBuilder: (context, index) {
          if (index == 0) return _Section(title: '游戏库', count: games.length);
          if (index <= games.length) {
            final game = games[index - 1];
            return _ShelfRow(
              icon: ShellIcons.gameController,
              title: game.title,
              caption: 'GBA  ·  ${_size(game.sizeBytes)}',
              onTap: () => _play(game.file.readAsBytes),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (games.isEmpty) ...[
                const SizedBox(height: 42),
                const _Empty(icon: ShellIcons.gameController, text: '还没有游戏'),
                Center(
                  child: ShadButton(
                    enabled: !_importing,
                    onPressed: _import,
                    leading: const Icon(ShellIcons.plus, size: 18),
                    child: Text(_importing ? '正在导入…' : '导入 .gba 游戏'),
                  ),
                ),
                const SizedBox(height: 42),
              ],
              _ShelfRow(
                icon: ShellIcons.play,
                title: '内置演示',
                caption: 'GBA',
                onTap: () => _play(loadBundledRom),
              ),
            ],
          );
        },
      );
    },
  );

  Widget _savesView() => FutureBuilder<List<LocalSave>>(
    future: _saves,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return _state(
          '无法读取存档',
          retry: () => setState(() => _saves = _library.listSaves()),
        );
      }
      final saves = snapshot.data;
      if (saves == null) return _state('正在读取…');
      if (saves.isEmpty) {
        return const SliverToBoxAdapter(
          child: _Empty(icon: ShellIcons.floppyDisk, text: '还没有存档'),
        );
      }
      return SliverList.builder(
        itemCount: saves.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) return _Section(title: '本机存档', count: saves.length);
          final save = saves[index - 1];
          return _ShelfRow(
            icon: ShellIcons.floppyDisk,
            title: save.gameTitle ?? save.fileName,
            caption: save.gameTitle == null
                ? _size(save.sizeBytes)
                : '${save.fileName}  ·  ${_size(save.sizeBytes)}',
          );
        },
      );
    },
  );

  Widget _settingsView() => SliverList.list(
    children: [
      const _Section(title: '外观'),
      const _ShelfRow(icon: ShellIcons.sun, title: '明暗模式', caption: '跟随系统'),
      const SizedBox(height: 14),
      const _Section(title: '音频'),
      FutureBuilder<bool>(
        future: _audio,
        builder: (context, snapshot) => _ShelfRow(
          icon: ShellIcons.speakerHigh,
          title: '游戏声音',
          trailing: ShadSwitch(
            value: snapshot.data ?? true,
            enabled: snapshot.hasData && !_saving,
            onChanged: (value) => unawaited(_setAudio(value)),
          ),
        ),
      ),
    ],
  );

  Widget _state(String text, {VoidCallback? retry}) => SliverToBoxAdapter(
    child: Column(
      children: [
        Text(text),
        if (retry != null)
          ShadButton.outline(onPressed: retry, child: const Text('重试')),
      ],
    ),
  );
}

String _size(int bytes) => bytes >= 1048576
    ? '${(bytes / 1048576).toStringAsFixed(1)} MiB'
    : bytes >= 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '$bytes B';

class _Section extends StatelessWidget {
  const _Section({required this.title, this.count});
  final String title;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.h3.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          if (count != null)
            Text(
              '$count 项',
              style: TextStyle(color: theme.colorScheme.mutedForeground),
            ),
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          Icon(icon, size: 42, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text(text, style: theme.textTheme.large),
        ],
      ),
    );
  }
}

class _ShelfRow extends StatelessWidget {
  const _ShelfRow({
    required this.icon,
    required this.title,
    this.caption,
    this.onTap,
    this.trailing,
  });
  final IconData icon;
  final String title;
  final String? caption;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final row = Row(
      children: [
        Icon(icon, size: 22, color: colors.mutedForeground),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.small,
              ),
              if (caption case final text?)
                Text(
                  text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.muted,
                ),
            ],
          ),
        ),
        if (trailing case final control?)
          control
        else if (onTap != null)
          Icon(ShellIcons.caretRight, size: 16, color: colors.mutedForeground),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: ShadCard(
        padding: EdgeInsets.zero,
        shadows: const [],
        child: onTap == null
            ? Padding(padding: const EdgeInsets.all(16), child: row)
            : ShadButton.ghost(
                onPressed: onTap,
                width: double.infinity,
                height: 32 + MediaQuery.textScalerOf(context).scale(54),
                expands: true,
                padding: const EdgeInsets.all(16),
                child: row,
              ),
      ),
    );
  }
}
