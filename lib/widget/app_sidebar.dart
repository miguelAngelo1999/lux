import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/updater.dart'
    show
        UpdateInfo,
        UpdateState,
        checkForUpdate,
        showUpdateConfirmDialog,
        showUpdateProgressDialog,
        startUpdate,
        updateStateNotifier;
import 'package:lux/util/window_surface.dart';
import 'package:lux/widget/app_bottom_bar.dart' show TrafficState, getModeLabel;
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/mac_notification_prompt.dart';
import 'package:lux/widget/status_pulse_dot.dart';
import 'package:lux/widget/traffic_sparkline.dart';
import 'package:provider/provider.dart';
import 'package:version/version.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:window_manager/window_manager.dart';

class AppSidebarTab {
  final LuxGlyph glyph;
  final String label;

  const AppSidebarTab({required this.glyph, required this.label});
}

/// Full-height translucent macOS Liquid Glass / Porcelain / Obsidian sidebar
/// with navigation destinations, interactive proxy-mode + traffic capsule,
/// and 1-click footer utilities (Check for Updates, Theme, Privacy Eye).
class AppSidebar extends StatefulWidget {
  final List<AppSidebarTab> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final CoreManager coreManager;
  final bool compact;
  final GlobalKey<ScaffoldMessengerState>? messengerKey;
  final VoidCallback? onOpenCommandPalette;

  const AppSidebar({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onSelected,
    required this.coreManager,
    this.compact = false,
    this.messengerKey,
    this.onOpenCommandPalette,
  });

  @override
  State<AppSidebar> createState() => _AppSidebarState();
}

class _TrafficSnapshot {
  final TrafficState? data;
  final List<double> downSamples;
  final List<double> upSamples;
  final int proxyDownSpeed;
  final int directDownSpeed;
  final int proxyUpSpeed;
  final int directUpSpeed;
  final int proxyDownTotal;
  final int proxyUpTotal;
  final int directDownTotal;
  final int directUpTotal;

  const _TrafficSnapshot({
    this.data,
    this.downSamples = const [],
    this.upSamples = const [],
    this.proxyDownSpeed = 0,
    this.directDownSpeed = 0,
    this.proxyUpSpeed = 0,
    this.directUpSpeed = 0,
    this.proxyDownTotal = 0,
    this.proxyUpTotal = 0,
    this.directDownTotal = 0,
    this.directUpTotal = 0,
  });

  bool matchesRaw(TrafficData raw) =>
      data != null &&
      proxyDownSpeed == raw.speed.proxy.download &&
      directDownSpeed == raw.speed.direct.download &&
      proxyUpSpeed == raw.speed.proxy.upload &&
      directUpSpeed == raw.speed.direct.upload &&
      proxyDownTotal == raw.total.proxy.download &&
      proxyUpTotal == raw.total.proxy.upload &&
      directDownTotal == raw.total.direct.download &&
      directUpTotal == raw.total.direct.upload;
}

class _AppSidebarState extends State<AppSidebar> with WindowListener {
  Setting? _setting;
  ProxyMode _proxyMode = ProxyMode.tun;
  bool _sensitiveInfo = false;
  bool _savingSetting = false;
  final ValueNotifier<_TrafficSnapshot> _trafficNotifier =
      ValueNotifier<_TrafficSnapshot>(const _TrafficSnapshot());
  final List<double> _downHistory = [];
  final List<double> _upHistory = [];
  static const int _maxTrafficSamples = 28;
  WebSocketChannel? _trafficChannel;
  StreamSubscription? _trafficSub;
  int _trafficConnectGen = 0;
  bool _isWindowHidden = false;
  int? _hoveredIndex;
  double? _lastSyncedWidth;

  // Quick update state in the sidebar footer.
  String _appVersion = '';
  String _pendingUpdateVersion = '';
  bool _checkingUpdate = false;
  UpdateInfo? _cachedUpdateInfo;

  Future<void> _refreshSettingsAndVersion() async {
    try {
      final value = await widget.coreManager.getSetting();
      if (mounted) {
        setState(() {
          _setting = value;
          _proxyMode = value.mode;
          _sensitiveInfo = value.sensitiveInfoMode ?? false;
        });
      }
    } catch (_) {}

    try {
      final rawVersion = await getAppVersionString();
      var pending = await readPendingUpdateVersion();
      if (pending != null &&
          pending.isNotEmpty &&
          !_isNewer(pending, rawVersion)) {
        await writePendingUpdateVersion(null);
        pending = null;
      }
      if (mounted) {
        setState(() {
          _appVersion = rawVersion;
          _pendingUpdateVersion = pending ?? '';
        });
      }
    } catch (_) {}
  }

  bool _isNewer(String candidate, String current) {
    try {
      return Version.parse(candidate).compareTo(Version.parse(current)) > 0;
    } catch (_) {
      return candidate != current;
    }
  }

  void _onCoreGenerationChanged() {
    if (!mounted) return;
    _refreshSettingsAndVersion();
    if (!_isWindowHidden && _trafficChannel == null) {
      _connectTrafficChannel();
    }
  }

  void _disconnectTrafficChannel() {
    _trafficConnectGen++;
    _trafficSub?.cancel();
    _trafficSub = null;
    final old = _trafficChannel;
    _trafficChannel = null;
    if (old != null) {
      try {
        unawaited(old.sink.close());
      } catch (_) {}
    }
    widget.coreManager.clearTrafficChannel();
  }

  void _onWindowVisibilityChanged() {
    _setWindowHidden(!WindowSurfaceBridge.windowVisibleNotifier.value);
  }

  void _setWindowHidden(bool hidden) {
    _isWindowHidden = hidden;
    if (hidden) {
      _disconnectTrafficChannel();
    } else if (mounted && _trafficChannel == null) {
      _connectTrafficChannel();
    }
  }

  void _handleTrafficMessage(dynamic message) {
    if (_isWindowHidden || !mounted) return;
    try {
      final value = TrafficData.fromJson(json.decode(message));
      final visualTier =
          Provider.of<AppStateModel>(context, listen: false).visualTier;
      final prev = _trafficNotifier.value;

      final downBps = value.speed.proxy.download + value.speed.direct.download;
      final upBps = value.speed.proxy.upload + value.speed.direct.upload;
      final hasTraffic = downBps > 0 || upBps > 0;
      final transitionToZero = !hasTraffic &&
          ((_downHistory.isNotEmpty && _downHistory.last > 0) ||
              (_upHistory.isNotEmpty && _upHistory.last > 0));
      final valuesChanged = !prev.matchesRaw(value);
      final sparklineNeedsClear = !visualTier.enableSparkline &&
          (_downHistory.isNotEmpty || _upHistory.isNotEmpty);

      if (!valuesChanged && !transitionToZero && !sparklineNeedsClear) {
        return;
      }

      List<double> nextDown = prev.downSamples;
      List<double> nextUp = prev.upSamples;
      if (visualTier.enableSparkline) {
        if (hasTraffic || transitionToZero) {
          _downHistory.add(downBps.toDouble());
          _upHistory.add(upBps.toDouble());
          if (_downHistory.length > _maxTrafficSamples) {
            _downHistory.removeAt(0);
          }
          if (_upHistory.length > _maxTrafficSamples) {
            _upHistory.removeAt(0);
          }
          nextDown = List<double>.unmodifiable(_downHistory);
          nextUp = List<double>.unmodifiable(_upHistory);
        }
      } else if (sparklineNeedsClear) {
        _downHistory.clear();
        _upHistory.clear();
        nextDown = const [];
        nextUp = const [];
      }

      _trafficNotifier.value = _TrafficSnapshot(
        data: TrafficState(rawData: value),
        downSamples: nextDown,
        upSamples: nextUp,
        proxyDownSpeed: value.speed.proxy.download,
        directDownSpeed: value.speed.direct.download,
        proxyUpSpeed: value.speed.proxy.upload,
        directUpSpeed: value.speed.direct.upload,
        proxyDownTotal: value.total.proxy.download,
        proxyUpTotal: value.total.proxy.upload,
        directDownTotal: value.total.direct.download,
        directUpTotal: value.total.direct.upload,
      );
    } catch (_) {}
  }

  void _connectTrafficChannel() {
    if (_isWindowHidden || !mounted) return;
    final gen = ++_trafficConnectGen;
    _trafficSub?.cancel();
    _trafficSub = null;
    widget.coreManager.getTrafficChannel().then((channel) async {
      if (channel == null || !mounted || _isWindowHidden || gen != _trafficConnectGen) {
        if (channel != null && (_isWindowHidden || !mounted)) {
          _disconnectTrafficChannel();
        }
        return;
      }
      try {
        await channel.ready;
      } catch (_) {
        if (gen == _trafficConnectGen) {
          _trafficChannel = null;
          widget.coreManager.clearTrafficChannel();
        }
        return;
      }
      if (!mounted || _isWindowHidden || gen != _trafficConnectGen) {
        try {
          unawaited(channel.sink.close());
        } catch (_) {}
        if (gen == _trafficConnectGen) {
          _trafficChannel = null;
          widget.coreManager.clearTrafficChannel();
        }
        return;
      }
      _trafficChannel = channel;
      _trafficSub = _trafficChannel?.stream.listen(
        _handleTrafficMessage,
        onError: (_) {
          if (gen != _trafficConnectGen) return;
          _trafficSub = null;
          _trafficChannel = null;
          widget.coreManager.clearTrafficChannel();
        },
        onDone: () {
          if (gen != _trafficConnectGen) return;
          _trafficSub = null;
          _trafficChannel = null;
          widget.coreManager.clearTrafficChannel();
        },
        cancelOnError: true,
      );
    }).catchError((_) {
      if (gen == _trafficConnectGen) {
        _trafficChannel = null;
        widget.coreManager.clearTrafficChannel();
      }
    });
  }

  void _showToast(SnackBar snackBar) {
    final messenger =
        widget.messengerKey?.currentState ?? ScaffoldMessenger.maybeOf(context);
    messenger
      ?..clearSnackBars()
      ..showSnackBar(snackBar);
  }

  Future<void> _switchProxyMode(ProxyMode nextMode) async {
    if (_savingSetting || nextMode == _proxyMode) return;
    setState(() => _savingSetting = true);
    try {
      final current = _setting ?? await widget.coreManager.getSetting();
      final updated = current.copyWith(mode: nextMode);
      await widget.coreManager.saveSetting(updated);
      if (mounted) {
        setState(() {
          _setting = updated;
          _proxyMode = nextMode;
        });
      }
    } catch (e) {
      if (!mounted) return;
      final msg = e is CoreElevationCancelledError
          ? tl(context, e.message)
          : 'Could not switch mode: $e';
      _showToast(SnackBar(content: Text(msg), backgroundColor: Colors.red));
      await _refreshSettingsAndVersion();
    } finally {
      if (mounted) setState(() => _savingSetting = false);
    }
  }

  Future<void> _toggleSensitiveInfo() async {
    if (_savingSetting) return;
    setState(() => _savingSetting = true);
    try {
      final current = _setting ?? await widget.coreManager.getSetting();
      final next = !(current.sensitiveInfoMode ?? false);
      final updated = current.copyWith(sensitiveInfoMode: next);
      await widget.coreManager.saveSetting(updated);
      if (!mounted) return;
      setState(() {
        _setting = updated;
        _sensitiveInfo = next;
      });
      _showToast(
        SnackBar(
          content: Text(next
              ? tl(context, 'Sensitive Info Mode enabled')
              : tl(context, 'Sensitive Info Mode disabled')),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (mounted) {
        _showToast(
          SnackBar(
              content: Text('Could not save: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _savingSetting = false);
    }
  }

  Future<void> _toggleTheme(BuildContext context) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final next = isDark ? ThemeMode.light : ThemeMode.dark;
    await writeTheme(next);
    if (!mounted) return;
    // ignore: use_build_context_synchronously
    Provider.of<AppStateModel>(context, listen: false).updateTheme(next);
  }

  Future<void> _handleUpdatePillTap(UpdateState updateState) async {
    if (_checkingUpdate) return;
    if (updateState.isDownloading && updateState.updateInfo != null) {
      await showUpdateProgressDialog(context, updateState.updateInfo!);
      return;
    }

    final hasPending = _pendingUpdateVersion.isNotEmpty ||
        (updateState.updateInfo?.hasUpdate ?? false);

    if (hasPending) {
      UpdateInfo? info = _cachedUpdateInfo ?? updateState.updateInfo;
      if (info == null || !info.hasUpdate) {
        setState(() => _checkingUpdate = true);
        try {
          info = await checkForUpdate();
          _cachedUpdateInfo = info;
        } finally {
          if (mounted) setState(() => _checkingUpdate = false);
        }
      }
      if (!mounted) return;
      if (info != null && info.hasUpdate) {
        await writePendingUpdateVersion(info.latestVersion);
        if (mounted) {
          setState(() => _pendingUpdateVersion = info!.latestVersion);
          await startUpdate(context, info, showDialog: true);
        }
        return;
      }
      await writePendingUpdateVersion(null);
      if (mounted) {
        setState(() => _pendingUpdateVersion = '');
        _showToast(
          SnackBar(
            content: Text(tl(context, 'You are up to date')),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    // Idle state: run an immediate 1-click update check.
    final upToDateMsg = tl(context, 'You are up to date');
    setState(() => _checkingUpdate = true);
    try {
      final info = await checkForUpdate();
      _cachedUpdateInfo = info;
      if (!mounted) return;
      if (info == null || !info.hasUpdate) {
        await writePendingUpdateVersion(null);
        if (!mounted) return;
        setState(() => _pendingUpdateVersion = '');
        _showToast(
          SnackBar(
            content: Text(upToDateMsg),
            duration: const Duration(seconds: 2),
          ),
        );
      } else {
        await writePendingUpdateVersion(info.latestVersion);
        if (!mounted) return;
        setState(() => _pendingUpdateVersion = info.latestVersion);
        await showUpdateConfirmDialog(context, info);
      }
    } catch (e) {
      if (mounted) {
        _showToast(
          SnackBar(
            content: Text('Update check failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _isWindowHidden = !WindowSurfaceBridge.windowVisibleNotifier.value;
    WindowSurfaceBridge.windowVisibleNotifier
        .addListener(_onWindowVisibilityChanged);
    _refreshSettingsAndVersion();
    unawaited(notifier.refreshMacOSNotificationStatus());
    windowManager.addListener(this);
    widget.coreManager.coreGeneration.addListener(_onCoreGenerationChanged);
    if (!_isWindowHidden) {
      _connectTrafficChannel();
    }
  }

  @override
  void onWindowFocus() {
    _setWindowHidden(false);
    _refreshSettingsAndVersion();
    unawaited(notifier.refreshMacOSNotificationStatus());
  }

  @override
  void onWindowMinimize() {
    _setWindowHidden(true);
  }

  @override
  void onWindowRestore() {
    _setWindowHidden(false);
  }

  @override
  void onWindowClose() {
    _setWindowHidden(true);
  }

  @override
  void dispose() {
    WindowSurfaceBridge.windowVisibleNotifier
        .removeListener(_onWindowVisibilityChanged);
    widget.coreManager.coreGeneration.removeListener(_onCoreGenerationChanged);
    windowManager.removeListener(this);
    _trafficConnectGen++;
    _trafficSub?.cancel();
    _trafficChannel?.sink.close();
    _trafficNotifier.dispose();
    super.dispose();
  }

  void _syncNativeWidth(double width) {
    if (_lastSyncedWidth == width) return;
    _lastSyncedWidth = width;
    WindowSurfaceBridge.syncSidebarWidth(width);
  }

  Future<void> _setAdvancedMode(BuildContext context, bool enabled) async {
    await writeAdvancedMode(enabled);
    if (!mounted) return;
    // ignore: use_build_context_synchronously
    Provider.of<AppStateModel>(context, listen: false)
        .updateAdvancedMode(enabled);
  }

  Widget _buildMacNotificationButton(BuildContext context, LuxTokens tokens) {
    return Tooltip(
      message: tl(context, 'macOS notifications are off — click to enable'),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const Key('sidebar-enable-notifications'),
          borderRadius: BorderRadius.circular(8),
          onTap: () => enableMacOSNotifications(
            context,
            messengerKey: widget.messengerKey,
          ),
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: tokens.amber.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: tokens.amber.withValues(alpha: 0.45),
                width: 0.75,
              ),
            ),
            child: Row(
              children: [
                LuxIcon(
                  LuxGlyph.bellOff,
                  size: 12,
                  color: tokens.amber,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: TText(
                    'Allow Notifications',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: tokens.amber,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModePill(
    BuildContext context,
    LuxTokens tokens,
    VisualEffectsTier visualTier,
    bool advancedMode,
  ) {

    Widget seg({
      required Key key,
      required String label,
      required bool active,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: key,
            borderRadius: BorderRadius.circular(6),
            onTap: onTap,
            child: AnimatedContainer(
              duration: visualTier.microAnimationDuration,
              height: 23,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: active ? tokens.activeNavBg : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: active ? tokens.activeNavBorder : Colors.transparent,
                  width: 0.75,
                ),
              ),
              child: TText(
                label,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                  color: active ? tokens.textPrimary : tokens.textMuted,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      );
    }

    return Tooltip(
      message: advancedMode
          ? tl(context,
              'Advanced mode — full controls for rules, logs, routing & backup failover')
          : tl(context,
              'Simple mode — clean everyday view. Switch to Advanced for rules, logs & backup failover.'),
      child: Container(
        key: const Key('sidebar-interface-mode'),
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: tokens.subtlePillBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: tokens.hairline, width: 0.75),
        ),
        child: Row(
          children: [
            seg(
              key: const Key('sidebar-mode-simple'),
              label: 'Simple',
              active: !advancedMode,
              onTap: () => _setAdvancedMode(context, false),
            ),
            seg(
              key: const Key('sidebar-mode-advanced'),
              label: 'Advanced',
              active: advancedMode,
              onTap: () => _setAdvancedMode(context, true),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final tier =
        context.select<AppStateModel, WindowSurfaceTier>((m) => m.surfaceTier);
    final isStarted =
        context.select<AppStateModel, bool>((m) => m.isStarted);
    final advancedMode =
        context.select<AppStateModel, bool>((m) => m.advancedMode);
    final isRestricted =
        context.select<AppStateModel, bool>((m) => m.isRestrictedStandardUser);
    final visualTier =
        context.select<AppStateModel, VisualEffectsTier>((m) => m.visualTier);
    final isLiquidGlass = tier == WindowSurfaceTier.liquidGlass;
    final sidebarWidth = widget.compact
        ? 156.0
        : (isLiquidGlass ? 180.0 : 176.0);
    _syncNativeWidth(sidebarWidth);
    final displayedTabs = isRestricted
        ? widget.tabs.where((t) => t.label == 'Proxies').toList()
        : widget.tabs;

    final innerContent = LayoutBuilder(
      builder: (context, constraints) {
        final showSparkline = visualTier.enableSparkline &&
            !widget.compact &&
            constraints.maxHeight >= 520;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
        // Top drag handle + authentic Lux logo (clear breathing room below
        // unified macOS traffic lights positioned at y=19..33).
        Padding(
          padding: EdgeInsets.fromLTRB(
            13,
            Platform.isMacOS ? (isLiquidGlass ? 40 : 46) : 16,
            13,
            12,
          ),
          child: Row(
            children: [
              Expanded(
                child: DragToMoveArea(
                  child: Row(
                    children: [
                      const LuxLogoMark(size: 19),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Lux',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w500,
                            letterSpacing: -0.2,
                            color: tokens.textPrimary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (!isRestricted &&
                  !widget.compact &&
                  widget.onOpenCommandPalette != null)
                Tooltip(
                  message: Platform.isMacOS
                      ? '${tl(context, 'Quick Actions')} (⌘K)'
                      : '${tl(context, 'Quick Actions')} (Ctrl+K)',
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      key: const Key('sidebar-command-palette-trigger'),
                      borderRadius: BorderRadius.circular(5),
                      onTap: widget.onOpenCommandPalette,
                      child: Container(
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
                          Platform.isMacOS ? '⌘K' : '^K',
                          style: luxMonoStyle(
                            fontSize: 9.5,
                            color: tokens.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        // Navigation items
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < displayedTabs.length; i++)
                  _buildNavItem(
                      context, tokens, visualTier, i, displayedTabs[i]),
              ],
            ),
          ),
        ),
        // macOS notification prompt button (shown only while notifications are off)
        if (notifier.isMacOSPlatform)
          ValueListenableBuilder<bool?>(
            valueListenable: notifier.macOSNotificationsEnabledNotifier,
            builder: (context, enabled, _) {
              if (enabled != false) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
                child: _buildMacNotificationButton(context, tokens),
              );
            },
          ),
        // Simple / Advanced interface mode switcher (hidden for restricted users)
        if (!isRestricted)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
            child: _buildModePill(context, tokens, visualTier, advancedMode),
          ),
        // Bottom live interactive telemetry & mode capsule
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
          child: _buildTelemetryCapsule(
            context,
            tokens,
            visualTier,
            isStarted,
            showSparkline: showSparkline,
            isRestricted: isRestricted,
          ),
        ),
        // 1-click footer utility bar: Check for Updates + Theme + Privacy eye
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
          child: _buildFooterUtilities(
            context,
            tokens,
            isRestricted: isRestricted,
          ),
        ),
      ],
        );
      },
    );

    if (isLiquidGlass) {
      // Sits directly over the native inset NSGlassEffectView (8px margin,
      // 16px corner radius) so real macOS Liquid Glass refracts cleanly.
      return SizedBox(
        key: const Key('app-sidebar'),
        width: sidebarWidth,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: tokens.sidebarTranslucent,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: tokens.specularRim, width: 0.75),
            ),
            child: innerContent,
          ),
        ),
      );
    }

    return Container(
      key: const Key('app-sidebar'),
      width: sidebarWidth,
      decoration: BoxDecoration(
        color: tokens.sidebarFor(tier),
        border: Border(right: BorderSide(color: tokens.hairline, width: 1)),
      ),
      child: innerContent,
    );
  }

  Widget _buildNavItem(
    BuildContext context,
    LuxTokens tokens,
    VisualEffectsTier visualTier,
    int index,
    AppSidebarTab tab,
  ) {
    final selected = index == widget.selectedIndex;
    final hovered = index == _hoveredIndex;

    final Color bg;
    if (selected) {
      bg = tokens.activeNavBg;
    } else if (hovered) {
      bg = tokens.subtlePillBg;
    } else {
      bg = Colors.transparent;
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Semantics(
        button: true,
        selected: selected,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hoveredIndex = index),
          onExit: (_) {
            if (_hoveredIndex == index) setState(() => _hoveredIndex = null);
          },
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: Key('sidebar-tab-${tab.label.toLowerCase()}'),
              borderRadius: BorderRadius.circular(8),
              hoverColor: Colors.transparent,
              splashColor: tokens.cobalt.withValues(alpha: 0.08),
              highlightColor: tokens.subtlePillBg,
              onTap: () => widget.onSelected(index),
              child: AnimatedContainer(
                duration: visualTier.microAnimationDuration,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color:
                        selected ? tokens.activeNavBorder : Colors.transparent,
                    width: 0.75,
                  ),
                ),
                child: Row(
                  children: [
                    LuxIcon(
                      tab.glyph,
                      size: 15,
                      strokeWidth: 1.35,
                      color: selected ? tokens.cobalt : tokens.textSecondary,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: TText(
                        tab.label,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight:
                              selected ? FontWeight.w500 : FontWeight.w400,
                          color: selected
                              ? tokens.textPrimary
                              : tokens.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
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

  String _modeDescription(ProxyMode mode) {
    switch (mode) {
      case ProxyMode.system:
        return tl(context, 'Browser & system-proxy apps');
      case ProxyMode.mixed:
        return tl(context, 'System proxy + TUN (recommended)');
      case ProxyMode.tun:
        return tl(context, 'Full-device virtual tunnel');
    }
  }

  Widget _buildTelemetryCapsule(
    BuildContext context,
    LuxTokens tokens,
    VisualEffectsTier visualTier,
    bool isStarted, {
    required bool showSparkline,
    bool isRestricted = false,
  }) {
    final modeLabel = getModeLabel(_proxyMode);

    return Container(
      key: const Key('sidebar-telemetry'),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      decoration: BoxDecoration(
        color: tokens.cardBg.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: tokens.hairline, width: 0.75),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Read-only managed mode chip for restricted standard users;
          // 1-click interactive Proxy Mode switcher otherwise.
          if (isRestricted)
            Padding(
              key: const Key('sidebar-mode-readonly-chip'),
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  LuxStatusPulseDot(
                    key: const Key('sidebar-status-dot'),
                    active: isStarted,
                    animate: false,
                    showGlow: visualTier.enableGlowShadows,
                    activeColor: tokens.emerald,
                    inactiveColor: tokens.textMuted,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      modeLabel,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: tokens.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  LuxIcon(
                    LuxGlyph.lock,
                    size: 10.5,
                    color: tokens.textMuted,
                  ),
                ],
              ),
            )
          else
            Tooltip(
              message: tr().proxyModeTooltip,
              child: PopupMenuButton<ProxyMode>(
              key: const Key('sidebar-mode-switcher'),
              tooltip: '',
              enabled: !_savingSetting,
              padding: EdgeInsets.zero,
              onSelected: _switchProxyMode,
              itemBuilder: (ctx) => [
                for (final mode in const [
                  ProxyMode.mixed,
                  ProxyMode.system,
                  ProxyMode.tun,
                ])
                  PopupMenuItem<ProxyMode>(
                    value: mode,
                    height: 44,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 14,
                          child: mode == _proxyMode
                              ? LuxIcon(LuxGlyph.check,
                                  size: 12.5, color: tokens.cobalt)
                              : const SizedBox.shrink(),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                getModeLabel(mode),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: mode == _proxyMode
                                      ? FontWeight.w500
                                      : FontWeight.w400,
                                  color: tokens.textPrimary,
                                ),
                              ),
                              Text(
                                _modeDescription(mode),
                                style: TextStyle(
                                  fontSize: 10,
                                  color: tokens.textMuted,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    LuxStatusPulseDot(
                      key: const Key('sidebar-status-dot'),
                      active: isStarted,
                      animate: false,
                      showGlow: visualTier.enableGlowShadows,
                      activeColor: tokens.emerald,
                      inactiveColor: tokens.textMuted,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        modeLabel,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: tokens.textPrimary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (_savingSetting)
                      SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.4,
                          color: tokens.cobalt,
                        ),
                      )
                    else
                      LuxIcon(
                        LuxGlyph.chevronDown,
                        size: 11,
                        color: tokens.textMuted,
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          ValueListenableBuilder<_TrafficSnapshot>(
            valueListenable: _trafficNotifier,
            builder: (context, snapshot, _) {
              final trafficData = snapshot.data;
              final up = trafficData?.upload != null
                  ? '${trafficData!.upload}/s'
                  : '0 B/s';
              final down = trafficData?.download != null
                  ? '${trafficData!.download}/s'
                  : '0 B/s';
              final total = trafficData?.total ?? '0 B';

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Tooltip(
                    message: trafficData?.uploadMsg ?? tr().bottomBarTip,
                    child: Row(
                      children: [
                        LuxIcon(
                          LuxGlyph.arrowUp,
                          size: 11,
                          color: tokens.textMuted,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            up,
                            style: luxMonoStyle(
                              fontSize: 10.5,
                              color: tokens.textSecondary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 3),
                  Tooltip(
                    message: trafficData?.downloadMsg ?? tr().bottomBarTip,
                    child: Row(
                      children: [
                        LuxIcon(
                          LuxGlyph.arrowDown,
                          size: 11,
                          color: tokens.textMuted,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            down,
                            style: luxMonoStyle(
                              fontSize: 10.5,
                              color: tokens.textSecondary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (showSparkline) ...[
                    const SizedBox(height: 5),
                    LuxTrafficSparkline(
                      key: const Key('sidebar-traffic-sparkline'),
                      downSamples: snapshot.downSamples,
                      upSamples: snapshot.upSamples,
                      showGradient: visualTier.enableSparklineGradient,
                      height: 18,
                    ),
                    const SizedBox(height: 4),
                  ] else ...[
                    const SizedBox(height: 5),
                    Container(height: 0.75, color: tokens.hairline),
                    const SizedBox(height: 4),
                  ],
                  Tooltip(
                    message: trafficData?.totalMsg ?? tr().bottomBarTip,
                    child: Text(
                      total,
                      style: luxMonoStyle(
                        fontSize: 10,
                        color: tokens.textMuted,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildFooterUtilities(
    BuildContext context,
    LuxTokens tokens, {
    bool isRestricted = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Row(
      children: [
        // 1-click Version / Update pill (hidden for restricted standard users)
        if (!isRestricted) ...[
          Expanded(
            child: ValueListenableBuilder<UpdateState>(
            valueListenable: updateStateNotifier,
            builder: (context, updateState, _) {
              final isDownloading = updateState.isDownloading;
              final hasPending = _pendingUpdateVersion.isNotEmpty ||
                  (updateState.updateInfo?.hasUpdate ?? false);
              final targetVer = _pendingUpdateVersion.isNotEmpty
                  ? _pendingUpdateVersion
                  : (updateState.updateInfo?.latestVersion ?? '');
              final pct = updateState.progress != null
                  ? (updateState.progress! * 100).round()
                  : null;

              final highlight = isDownloading || hasPending;
              final String label;
              if (isDownloading) {
                label = pct != null ? '$pct%' : tl(context, 'Updating...');
              } else if (hasPending) {
                label = '↑ $targetVer';
              } else if (_appVersion.isNotEmpty) {
                label = 'v$_appVersion';
              } else {
                label = tl(context, 'Updates');
              }

              return Tooltip(
                message: hasPending
                    ? '${tl(context, 'Update available')}: $targetVer'
                    : tl(context, 'Check for Updates'),
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    key: const Key('sidebar-update-pill'),
                    borderRadius: BorderRadius.circular(7),
                    onTap: () => _handleUpdatePillTap(updateState),
                    child: Container(
                      height: 26,
                      padding: const EdgeInsets.symmetric(horizontal: 5.5),
                      decoration: BoxDecoration(
                        color: highlight
                            ? tokens.amber.withValues(alpha: 0.14)
                            : tokens.subtlePillBg,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: highlight
                              ? tokens.amber.withValues(alpha: 0.45)
                              : tokens.hairline,
                          width: 0.75,
                        ),
                      ),
                      child: Row(
                        children: [
                          if (_checkingUpdate || isDownloading)
                            SizedBox(
                              width: 10,
                              height: 10,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.4,
                                color: highlight ? tokens.amber : tokens.cobalt,
                              ),
                            )
                          else
                            LuxIcon(
                              highlight ? LuxGlyph.download : LuxGlyph.refresh,
                              size: 10.5,
                              color:
                                  highlight ? tokens.amber : tokens.textMuted,
                            ),
                          const SizedBox(width: 3.5),
                          Expanded(
                            child: Text(
                              label,
                              style: luxMonoStyle(
                                fontSize: 9.8,
                                fontWeight: highlight
                                    ? FontWeight.w500
                                    : FontWeight.w400,
                                color: highlight
                                    ? tokens.amber
                                    : tokens.textSecondary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(width: 4),
        ],
        if (isRestricted) const Spacer(),
        // 1-click Theme toggle (Porcelain Light <-> Obsidian Dark)
        Tooltip(
          message: isDark
              ? tl(context, 'Switch to Light theme')
              : tl(context, 'Switch to Dark theme'),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const Key('sidebar-theme-toggle'),
              borderRadius: BorderRadius.circular(7),
              onTap: () => _toggleTheme(context),
              child: Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: tokens.subtlePillBg,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: tokens.hairline, width: 0.75),
                ),
                child: Center(
                  child: LuxIcon(
                    isDark ? LuxGlyph.sun : LuxGlyph.moon,
                    size: 12.5,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        // 1-click Sensitive Info Mode toggle (privacy eye)
        Tooltip(
          message: tl(context, 'Sensitive Info Mode'),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const Key('sidebar-privacy-toggle'),
              borderRadius: BorderRadius.circular(7),
              onTap: _toggleSensitiveInfo,
              child: Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: _sensitiveInfo
                      ? tokens.cobalt.withValues(alpha: 0.14)
                      : tokens.subtlePillBg,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: _sensitiveInfo
                        ? tokens.cobalt.withValues(alpha: 0.45)
                        : tokens.hairline,
                    width: 0.75,
                  ),
                ),
                child: Center(
                  child: LuxIcon(
                    _sensitiveInfo ? LuxGlyph.eyeOff : LuxGlyph.eye,
                    size: 12.5,
                    color: _sensitiveInfo ? tokens.cobalt : tokens.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
