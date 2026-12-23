import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:lux/widget/app_bottom_bar.dart' show getModeLabel;
import 'package:lux/widget/lux_icons.dart';
import 'package:provider/provider.dart';

/// Opens a centered Raycast/Spotlight-style quick-action command palette
/// (`⌘K` on macOS, `Ctrl+K` on Windows/Linux).
Future<void> showLuxCommandPalette(
  BuildContext context, {
  required CoreManager coreManager,
  required void Function(int tabIndex, {String? settingsFilter}) onNavigate,
  GlobalKey<ScaffoldMessengerState>? messengerKey,
  void Function(String proxyLabel)? onProxySelected,
}) {
  final appState = Provider.of<AppStateModel>(context, listen: false);
  if (appState.isRestrictedStandardUser) {
    return Future<void>.value();
  }
  final visualTier = appState.visualTier;
  final isDark = Theme.of(context).brightness == Brightness.dark;

  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Command Palette',
    barrierColor: Colors.black.withValues(alpha: isDark ? 0.48 : 0.24),
    transitionDuration: visualTier.enablePageTransitions
        ? const Duration(milliseconds: 140)
        : Duration.zero,
    pageBuilder: (dialogContext, _, __) => LuxCommandPaletteDialog(
      coreManager: coreManager,
      onNavigate: onNavigate,
      messengerKey: messengerKey,
      onProxySelected: onProxySelected,
      parentMessenger: ScaffoldMessenger.maybeOf(context),
    ),
    transitionBuilder: (context, animation, _, child) {
      if (!visualTier.enablePageTransitions) return child;
      final curved =
          CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.97, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _PaletteAction {
  final String id;
  final String category;
  final String title;
  final String? displayTitle;
  final String? badge;
  final List<String> keywords;
  final LuxGlyph glyph;
  final Future<void> Function() run;

  const _PaletteAction({
    required this.id,
    required this.category,
    required this.title,
    this.displayTitle,
    required this.glyph,
    required this.run,
    this.badge,
    this.keywords = const [],
  });

  bool matches(String query, String lang) {
    if (query.isEmpty) return true;
    final q = query.toLowerCase();
    final tTitle = TranslationCache.translate(title, lang).toLowerCase();
    final tCat = TranslationCache.translate(category, lang).toLowerCase();
    return title.toLowerCase().contains(q) ||
        tTitle.contains(q) ||
        (displayTitle?.toLowerCase().contains(q) ?? false) ||
        category.toLowerCase().contains(q) ||
        tCat.contains(q) ||
        keywords.any((k) => k.toLowerCase().contains(q));
  }
}

class LuxCommandPaletteDialog extends StatefulWidget {
  final CoreManager coreManager;
  final void Function(int tabIndex, {String? settingsFilter}) onNavigate;
  final GlobalKey<ScaffoldMessengerState>? messengerKey;
  final void Function(String proxyLabel)? onProxySelected;
  final ScaffoldMessengerState? parentMessenger;

  const LuxCommandPaletteDialog({
    super.key,
    required this.coreManager,
    required this.onNavigate,
    this.messengerKey,
    this.onProxySelected,
    this.parentMessenger,
  });

  @override
  State<LuxCommandPaletteDialog> createState() =>
      _LuxCommandPaletteDialogState();
}

class _LuxCommandPaletteDialogState extends State<LuxCommandPaletteDialog> {
  final _searchCtrl = TextEditingController();
  late final FocusNode _searchFocus = FocusNode(
    onKeyEvent: _handleSearchKeyEvent,
  );
  final _listScrollCtrl = ScrollController();
  final Map<String, GlobalKey> _itemKeys = {};

  String _query = '';
  int _selectedIndex = 0;
  List<ProxyItem> _proxies = const [];
  String _selectedProxyId = '';
  ProxyMode? _currentMode;
  List<_PaletteAction> _lastActions = const [];

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      if (!mounted) return;
      setState(() {
        _query = _searchCtrl.text.trim();
        _selectedIndex = 0;
      });
    });
    _loadInitialData();
  }

  Future<void> _loadInitialData() async {
    ProxyList? list;
    Setting? setting;
    try {
      list = await widget.coreManager.getProxyList();
    } catch (_) {}
    try {
      setting = await widget.coreManager.getSetting();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      if (list != null) {
        _proxies = list.proxies;
        _selectedProxyId = list.id;
      }
      if (setting != null) {
        _currentMode = setting.mode;
      }
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _listScrollCtrl.dispose();
    super.dispose();
  }

  KeyEventResult _handleSearchKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelection(1, _lastActions.length);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelection(-1, _lastActions.length);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (mounted) Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    final kb = HardwareKeyboard.instance;
    final modPressed =
        Platform.isMacOS ? kb.isMetaPressed : kb.isControlPressed;
    if (key == LogicalKeyboardKey.keyK && modPressed) {
      if (mounted) Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _toast(String msg, {bool isError = false}) {
    final primary = widget.messengerKey?.currentState;
    final fallback = widget.parentMessenger;
    final messenger = (primary != null && primary.mounted)
        ? primary
        : (fallback != null && fallback.mounted ? fallback : null);
    if (messenger == null) return;
    messenger
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: isError ? Colors.red : null,
          duration: Duration(milliseconds: isError ? 3500 : 2200),
        ),
      );
  }

  List<_PaletteAction> _buildActions(BuildContext context, AppStateModel state) {
    final isStarted = state.isStarted;
    final adv = state.advancedMode;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visualMode = state.visualEffectsMode;
    final lang = state.locale.languageCode;
    String trStr(String key) => TranslationCache.translate(key, lang);

    final actions = <_PaletteAction>[
      _PaletteAction(
        id: 'conn-toggle',
        category: 'Connection',
        title: isStarted ? 'Disconnect Lux' : 'Connect Lux',
        badge: isStarted ? 'Connected' : null,
        keywords: const ['connect', 'disconnect', 'toggle', 'start', 'stop', 'vpn'],
        glyph: LuxGlyph.power,
        run: () async {
          try {
            await widget.coreManager.toggleConnection(!isStarted);
          } catch (e) {
            final msg = e is CoreElevationCancelledError
                ? trStr(e.message)
                : '${trStr('Could not toggle connection')}: $e';
            _toast(msg, isError: true);
          }
        },
      ),
      _PaletteAction(
        id: 'rec-flush-dns',
        category: 'Recovery',
        title: 'Flush DNS Cache',
        keywords: const ['dns', 'flush', 'cache', 'resolve', 'recovery'],
        glyph: LuxGlyph.refresh,
        run: () async {
          final res = await widget.coreManager.flushDns();
          _toast(
            res.ok ? trStr('DNS cache flushed') : res.summary,
            isError: !res.ok,
          );
        },
      ),
      _PaletteAction(
        id: 'rec-reset-proxy',
        category: 'Recovery',
        title: 'Reset Stuck Proxy & DNS',
        keywords: const ['reset', 'proxy', 'no internet', 'direct', 'recovery'],
        glyph: LuxGlyph.globe,
        run: () async {
          final res = await widget.coreManager.resetStuckProxyAndDns();
          _toast(
            res.ok ? trStr('System proxy and DNS restored') : res.summary,
            isError: !res.ok,
          );
        },
      ),
      _PaletteAction(
        id: 'rec-close-conns',
        category: 'Recovery',
        title: 'Close Stuck Connections',
        keywords: const ['close', 'connections', 'frozen', 'hung', 'sockets'],
        glyph: LuxGlyph.close,
        run: () async {
          try {
            await widget.coreManager.closeAllConnections();
            _toast(trStr('Closed active connections'));
          } catch (e) {
            _toast('${trStr('Could not close connections')}: $e', isError: true);
          }
        },
      ),
      _PaletteAction(
        id: 'rec-repair-certs',
        category: 'Recovery',
        title: 'Repair App Certificates',
        keywords: const ['cert', 'ca', 'node', 'electron', 'vscode', 'firefox', 'ssl'],
        glyph: LuxGlyph.shield,
        run: () async {
          final res = await widget.coreManager
              .repairAppCertificates(isStarted: state.isStarted);
          if (res.ok) {
            _toast(
              trStr(
                'App certificates repaired — restart VS Code, Node, or Electron apps if already open',
              ),
            );
          } else {
            _toast(
              '${trStr('Certificate repair incomplete')}: ${res.missingVars.join(', ')}',
              isError: true,
            );
          }
        },
      ),
      for (final m in const [
        (mode: ProxyMode.mixed, title: 'Switch to Mixed Mode', kw: 'mixed tun system'),
        (mode: ProxyMode.system, title: 'Switch to System Mode', kw: 'system browser proxy'),
        (mode: ProxyMode.tun, title: 'Switch to TUN Mode', kw: 'tun virtual interface'),
      ])
        _PaletteAction(
          id: 'mode-${m.mode.name}',
          category: 'Proxy Mode',
          title: m.title,
          badge: _currentMode == m.mode ? 'Active' : null,
          keywords: ['mode', ...m.kw.split(' ')],
          glyph: LuxGlyph.swap,
          run: () async {
            try {
              final cur = await widget.coreManager.getSetting();
              await widget.coreManager.saveSetting(cur.copyWith(mode: m.mode));
              _toast('${trStr('Switched to')} ${getModeLabel(m.mode)}');
            } catch (e) {
              final msg = e is CoreElevationCancelledError
                  ? trStr(e.message)
                  : '${trStr('Could not switch mode')}: $e';
              _toast(msg, isError: true);
            }
          },
        ),
      _PaletteAction(
        id: 'nav-proxies',
        category: 'Navigation',
        title: 'Open Proxies',
        keywords: const ['proxies', 'servers', 'list'],
        glyph: LuxGlyph.proxies,
        run: () async => widget.onNavigate(0),
      ),
      if (adv)
        _PaletteAction(
          id: 'nav-rules',
          category: 'Navigation',
          title: 'Open Rules',
          keywords: const ['rules', 'routing', 'bypass'],
          glyph: LuxGlyph.rules,
          run: () async => widget.onNavigate(1),
        ),
      if (adv)
        _PaletteAction(
          id: 'nav-connections',
          category: 'Navigation',
          title: 'Open Connections',
          keywords: const ['connections', 'traffic', 'sockets'],
          glyph: LuxGlyph.connections,
          run: () async => widget.onNavigate(2),
        ),
      if (adv)
        _PaletteAction(
          id: 'nav-logs',
          category: 'Navigation',
          title: 'Open Logs',
          keywords: const ['logs', 'console', 'debug'],
          glyph: LuxGlyph.logs,
          run: () async => widget.onNavigate(3),
        ),
      _PaletteAction(
        id: 'nav-settings',
        category: 'Navigation',
        title: 'Open Settings',
        keywords: const ['settings', 'preferences'],
        glyph: LuxGlyph.settings,
        run: () async => widget.onNavigate(4),
      ),
      _PaletteAction(
        id: 'nav-recovery',
        category: 'Navigation',
        title: 'Open Settings → Recovery',
        keywords: const ['recovery', 'repair', 'troubleshooting', 'settings'],
        glyph: LuxGlyph.refresh,
        run: () async => widget.onNavigate(4, settingsFilter: 'recovery'),
      ),
      _PaletteAction(
        id: 'nav-updates',
        category: 'Navigation',
        title: 'Open Settings → Updates',
        keywords: const ['update', 'version', 'upgrade', 'settings'],
        glyph: LuxGlyph.download,
        run: () async => widget.onNavigate(4, settingsFilter: 'updates'),
      ),
      _PaletteAction(
        id: 'ui-theme',
        category: 'Appearance & Performance',
        title: isDark ? 'Switch to Light Theme' : 'Switch to Dark Theme',
        keywords: const ['theme', 'dark', 'light', 'appearance'],
        glyph: isDark ? LuxGlyph.sun : LuxGlyph.moon,
        run: () async {
          final next = isDark ? ThemeMode.light : ThemeMode.dark;
          await writeTheme(next);
          state.updateTheme(next);
        },
      ),
      _PaletteAction(
        id: 'ui-adv',
        category: 'Appearance & Performance',
        title: adv ? 'Switch to Simple Mode' : 'Switch to Advanced Mode',
        keywords: const ['simple', 'advanced', 'interface', 'mode'],
        glyph: LuxGlyph.bolt,
        run: () async {
          final next = !adv;
          await writeAdvancedMode(next);
          state.updateAdvancedMode(next);
        },
      ),
      for (final vm in VisualEffectsMode.values)
        _PaletteAction(
          id: 'perf-${vm.name}',
          category: 'Appearance & Performance',
          title: switch (vm) {
            VisualEffectsMode.auto => 'Visual Effects: Auto',
            VisualEffectsMode.full => 'Visual Effects: Full',
            VisualEffectsMode.reduced => 'Visual Effects: Reduced',
          },
          badge: visualMode == vm ? 'Active' : null,
          keywords: const [
            'visual',
            'effects',
            'performance',
            'cpu',
            'memory',
            'ram',
            'battery',
            'reduced',
            'animations',
          ],
          glyph: LuxGlyph.bolt,
          run: () async {
            await writeVisualEffectsMode(vm);
            state.updateVisualEffectsMode(vm);
          },
        ),
      for (final p in _proxies)
        () {
          final label = p.name.isNotEmpty
              ? p.name
              : '${p.server ?? ''}:${p.port ?? ''}';
          return _PaletteAction(
            id: 'proxy-${p.id}',
            category: 'Proxies',
            title: 'Switch proxy',
            displayTitle: '${trStr('Switch proxy')}: $label',
            badge: p.id == _selectedProxyId ? 'Current' : null,
            keywords: [
              'proxy',
              'switch',
              trStr('Switch proxy'),
              p.name,
              p.server ?? '',
              p.type,
            ],
            glyph: LuxGlyph.proxies,
            run: () async {
              try {
                await widget.coreManager.selectProxy(p.id);
                state.updateSelectedProxyId(p.id);
                widget.onProxySelected?.call(label);
                await writeLastUserProxyId(p.id);
                await widget.coreManager.notifyManualSelect(p.id, label);
                _toast('${trStr('Switched proxy to')} $label');
              } catch (e) {
                _toast('${trStr('Could not switch proxy')}: $e', isError: true);
              }
            },
          );
        }(),
    ];

    return actions.where((a) => a.matches(_query, lang)).toList();
  }

  void _moveSelection(int delta, int count) {
    if (count <= 0) return;
    final cur = _selectedIndex.clamp(0, count - 1);
    final next = (cur + delta).clamp(0, count - 1);
    setState(() {
      _selectedIndex = next;
    });
    if (next >= 0 && next < _lastActions.length) {
      final targetId = _lastActions[next].id;
      final visualTier =
          Provider.of<AppStateModel>(context, listen: false).visualTier;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final itemCtx = _itemKeys[targetId]?.currentContext;
        if (itemCtx == null) return;
        Scrollable.ensureVisible(
          itemCtx,
          alignmentPolicy: delta > 0
              ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
              : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          duration: visualTier.enablePageTransitions
              ? const Duration(milliseconds: 80)
              : Duration.zero,
        );
      });
    }
  }

  Future<void> _executeAction(_PaletteAction action) async {
    if (mounted) Navigator.of(context).pop();
    await action.run();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final state = context.watch<AppStateModel>();
    if (state.isRestrictedStandardUser) {
      return const SizedBox.shrink();
    }
    final actions = _buildActions(context, state);
    _lastActions = actions;
    final clampedIdx =
        actions.isEmpty ? 0 : _selectedIndex.clamp(0, actions.length - 1);
    final isMac = Platform.isMacOS;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 420),
        child: Material(
          color: tokens.cardBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(13),
            side: BorderSide(color: tokens.specularRim, width: 0.9),
          ),
          elevation: state.visualTier.enableGlowShadows ? 12 : 4,
          clipBehavior: Clip.antiAlias,
          child: CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                  _moveSelection(1, actions.length),
              const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                  _moveSelection(-1, actions.length),
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  Navigator.of(context).pop(),
              SingleActivator(
                LogicalKeyboardKey.keyK,
                meta: isMac,
                control: !isMac,
              ): () => Navigator.of(context).pop(),
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    children: [
                      LuxIcon(
                        LuxGlyph.search,
                        size: 14,
                        color: tokens.textMuted,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: TextField(
                          key: const Key('command-palette-search'),
                          controller: _searchCtrl,
                          focusNode: _searchFocus,
                          autofocus: true,
                          style: TextStyle(
                            fontSize: 13,
                            color: tokens.textPrimary,
                          ),
                          decoration: InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.zero,
                            hintText: tl(
                              context,
                              'Type a command, proxy, or setting...',
                            ),
                            hintStyle: TextStyle(
                              fontSize: 12.5,
                              color: tokens.textMuted,
                            ),
                          ),
                          onSubmitted: (_) {
                            if (actions.isNotEmpty) {
                              _executeAction(actions[clampedIdx]);
                            }
                          },
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5.5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.subtlePillBg,
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(
                            color: tokens.hairline,
                            width: 0.75,
                          ),
                        ),
                        child: Text(
                          isMac ? 'esc' : 'ESC',
                          style: luxMonoStyle(
                            fontSize: 9.5,
                            color: tokens.textMuted,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(height: 0.75, color: tokens.hairline),
                Flexible(
                  child: actions.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 28),
                          child: TText(
                            'No matching commands',
                            style: TextStyle(
                              fontSize: 12,
                              color: tokens.textMuted,
                            ),
                          ),
                        )
                      : SingleChildScrollView(
                          controller: _listScrollCtrl,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (var i = 0; i < actions.length; i++)
                                () {
                                  final act = actions[i];
                                  final selected = i == clampedIdx;
                                  final translatedCat =
                                      TranslationCache.translate(
                                    act.category,
                                    state.locale.languageCode,
                                  );
                                  final showHeader = i == 0 ||
                                      actions[i - 1].category != act.category;
                                  final itemKey = _itemKeys.putIfAbsent(
                                    act.id,
                                    () => GlobalKey(),
                                  );
                                  final titleStyle = TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: selected
                                        ? FontWeight.w500
                                        : FontWeight.w400,
                                    color: tokens.textPrimary,
                                  );

                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (showHeader)
                                        Padding(
                                          padding: EdgeInsets.fromLTRB(
                                            8,
                                            i == 0 ? 2 : 8,
                                            8,
                                            3,
                                          ),
                                          child: Text(
                                            translatedCat,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w500,
                                              color: tokens.textMuted,
                                            ),
                                          ),
                                        ),
                                      KeyedSubtree(
                                        key: itemKey,
                                        child: InkWell(
                                          key: Key(
                                            'command-palette-item-${act.id}',
                                          ),
                                          borderRadius:
                                              BorderRadius.circular(7),
                                          onTap: () => _executeAction(act),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 7.5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: selected
                                                  ? tokens.cobalt
                                                      .withValues(alpha: 0.14)
                                                  : Colors.transparent,
                                              borderRadius:
                                                  BorderRadius.circular(7),
                                              border: Border.all(
                                                color: selected
                                                    ? tokens.cobalt
                                                        .withValues(alpha: 0.35)
                                                    : Colors.transparent,
                                                width: 0.75,
                                              ),
                                            ),
                                            child: Row(
                                              children: [
                                                LuxIcon(
                                                  act.glyph,
                                                  size: 13.5,
                                                  color: selected
                                                      ? tokens.cobalt
                                                      : tokens.textSecondary,
                                                ),
                                                const SizedBox(width: 9),
                                                Expanded(
                                                  child: act.displayTitle != null
                                                      ? Text(
                                                          act.displayTitle!,
                                                          style: titleStyle,
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                        )
                                                      : TText(
                                                          act.title,
                                                          style: titleStyle,
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                        ),
                                                ),
                                                if (act.badge != null) ...[
                                                  const SizedBox(width: 8),
                                                  Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 6,
                                                      vertical: 1.5,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color:
                                                          tokens.subtlePillBg,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              5),
                                                      border: Border.all(
                                                        color: tokens.hairline,
                                                        width: 0.75,
                                                      ),
                                                    ),
                                                    child: TText(
                                                      act.badge!,
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        color:
                                                            tokens.textSecondary,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                }(),
                            ],
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
