import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lux/core/core_config.dart'
    show
        readLastNotifiedUpdateVersion,
        readMacNotificationPrompted,
        shouldSkipUpdateCheck,
        writeLastNotifiedUpdateVersion,
        writeLastUpdateCheckAt,
        writeMacNotificationPrompted,
        writePendingUpdateVersion;
import 'package:lux/model/app.dart';
import 'package:lux/pages/connections_page.dart';
import 'package:lux/pages/log_page.dart';
import 'package:lux/pages/proxies_page.dart';
import 'package:lux/pages/rules_page.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/updater.dart'
    show
        UpdateInfo,
        checkForUpdate,
        clearUpdaterMessengerKey,
        setUpdaterMessengerKey,
        showUpdateDialog;
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/window_surface.dart';
import 'package:lux/widget/app_header_bar.dart';
import 'package:lux/widget/app_sidebar.dart';
import 'package:lux/widget/command_palette_dialog.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/mac_notification_prompt.dart';
import 'package:lux/widget/macos_limited_mode_banner.dart';
import 'package:lux/widget/os_compat_banner.dart';
import 'package:lux/widget/windows_service_banner.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import 'core/core_manager.dart';

class Dashboard extends StatefulWidget {
  final String baseUrl;
  final String urlStr;
  final String homeDir;
  final CoreManager coreManager;
  final GlobalKey<ScaffoldMessengerState>? contentMessengerKey;

  const Dashboard(this.homeDir, this.baseUrl, this.urlStr, this.coreManager,
      {super.key, this.contentMessengerKey});

  @override
  State<Dashboard> createState() => _DashboardState();
}

/// Background update-check interval while Lux stays open in the menu bar / tray.
const backgroundUpdateCheckInterval = Duration(hours: 2);

/// Executes one background update check with per-version notification dedupe.
///
/// Always updates the pending-update marker (for sidebar/tray badges), clears
/// markers when up-to-date, and invokes [onNotifyNewVersion] at most once per
/// newly discovered version so periodic checks never nag repeatedly.
Future<bool> runBackgroundUpdateCheck({
  required Future<UpdateInfo?> Function() fetchUpdate,
  required Future<void> Function() markChecked,
  required Future<void> Function(String?) setPendingVersion,
  required Future<String?> Function() getLastNotifiedVersion,
  required Future<void> Function(String?) setLastNotifiedVersion,
  required Future<void> Function(UpdateInfo info) onNotifyNewVersion,
}) async {
  final info = await fetchUpdate();
  await markChecked();
  if (info == null) return false;
  if (!info.hasUpdate) {
    await setPendingVersion(null);
    await setLastNotifiedVersion(null);
    return false;
  }
  await setPendingVersion(info.latestVersion);
  final lastNotified = await getLastNotifiedVersion();
  if (lastNotified == info.latestVersion) {
    return false;
  }
  await setLastNotifiedVersion(info.latestVersion);
  await onNotifyNewVersion(info);
  return true;
}

class _DashboardState extends State<Dashboard> with WindowListener {
  String curProxyInfo = "";
  int _selectedTab = 0;
  String? _settingsInitialFilter;
  Timer? _periodicUpdateTimer;
  bool _updateCheckInFlight = false;
  late final GlobalKey<ScaffoldMessengerState> _contentMessengerKey =
      widget.contentMessengerKey ?? GlobalKey<ScaffoldMessengerState>();

  static const _allTabs = [
    AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
    AppSidebarTab(glyph: LuxGlyph.rules, label: 'Rules'),
    AppSidebarTab(glyph: LuxGlyph.connections, label: 'Connections'),
    AppSidebarTab(glyph: LuxGlyph.logs, label: 'Log'),
    AppSidebarTab(glyph: LuxGlyph.settings, label: 'Settings'),
  ];

  static const _simpleTabs = [
    AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
    AppSidebarTab(glyph: LuxGlyph.settings, label: 'Settings'),
  ];

  static const _restrictedTabs = [
    AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
  ];

  @override
  void initState() {
    super.initState();
    setUpdaterMessengerKey(_contentMessengerKey);
    windowManager.addListener(this);
    _runUpdateCheck();
    _maybePromptMacOSNotifications();
    _periodicUpdateTimer = Timer.periodic(
      backgroundUpdateCheckInterval,
      (_) => _runUpdateCheck(isPeriodic: true),
    );
  }

  /// On first install on macOS, asks once to allow system notifications once
  /// the window is visible. If notifications are already enabled, records the
  /// flag quietly; if declined, the sidebar button stays visible while off.
  Future<void> _maybePromptMacOSNotifications() async {
    if (!notifier.isMacOSPlatform) return;
    await Future.delayed(const Duration(milliseconds: 1200));
    if (!mounted) return;
    final enabled = await notifier.refreshMacOSNotificationStatus();
    if (!mounted) return;
    if (enabled) {
      await writeMacNotificationPrompted(true);
      return;
    }
    if (await readMacNotificationPrompted()) return;
    await writeMacNotificationPrompted(true);
    if (!mounted) return;
    await showMacOSNotificationPromptDialog(
      context,
      messengerKey: _contentMessengerKey,
    );
  }

  /// Checks for updates on startup (15s delay) and every 2 hours while running.
  /// Deduped per released version so each new version alerts the user once via
  /// OS notification + in-app notice without nagging on repeated checks.
  Future<void> _runUpdateCheck({bool isPeriodic = false}) async {
    if (mounted) {
      final restricted = Provider.of<AppStateModel>(context, listen: false)
          .isRestrictedStandardUser;
      if (restricted) return;
    }
    if (_updateCheckInFlight) return;
    _updateCheckInFlight = true;
    try {
      if (!isPeriodic) {
        await Future.delayed(const Duration(seconds: 15));
        if (!mounted) return;
      }

      if (await shouldSkipUpdateCheck(
          minHours: backgroundUpdateCheckInterval.inHours)) {
        return;
      }

      for (int attempt = 0; attempt < 3; attempt++) {
        try {
          await runBackgroundUpdateCheck(
            fetchUpdate: checkForUpdate,
            markChecked: writeLastUpdateCheckAt,
            setPendingVersion: writePendingUpdateVersion,
            getLastNotifiedVersion: readLastNotifiedUpdateVersion,
            setLastNotifiedVersion: writeLastNotifiedUpdateVersion,
            onNotifyNewVersion: (info) async {
              unawaited(notifier.show(
                'Lux ${info.latestVersion} is available. Click to update.',
                notifierPayloadNewRelease,
              ));
              if (mounted) {
                await showUpdateDialog(context, info);
              }
            },
          );
          return;
        } catch (_) {
          if (attempt < 2) {
            await Future.delayed(Duration(seconds: 10 * (attempt + 1)));
          }
        }
      }
    } finally {
      _updateCheckInFlight = false;
    }
  }

  @override
  void dispose() {
    clearUpdaterMessengerKey(_contentMessengerKey);
    _periodicUpdateTimer?.cancel();
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowClose() async {
    if (Platform.isMacOS) {
      if (await windowManager.isFullScreen()) {
        await windowManager.setFullScreen(false);
        await Future.delayed(const Duration(seconds: 1));
      }
      await windowManager.hide();
      await windowManager.setSkipTaskbar(true);
    } else {
      await windowManager.hide();
      await windowManager.setSkipTaskbar(true);
    }
  }

  void onCurProxyInfoChange(String info) {
    if (!mounted || info == curProxyInfo) return;
    setState(() => curProxyInfo = info);
  }

  void _selectTab(int index, {String? settingsFilter}) {
    final restricted = Provider.of<AppStateModel>(context, listen: false)
        .isRestrictedStandardUser;
    final targetIndex = restricted ? 0 : index;
    setState(() {
      _selectedTab = targetIndex;
      if (targetIndex == 4) {
        _settingsInitialFilter = settingsFilter;
      } else {
        _settingsInitialFilter = null;
      }
    });
  }

  void _openCommandPalette() {
    final restricted = Provider.of<AppStateModel>(context, listen: false)
        .isRestrictedStandardUser;
    if (restricted) return;
    showLuxCommandPalette(
      context,
      coreManager: widget.coreManager,
      onNavigate: (tabIndex, {String? settingsFilter}) =>
          _selectTab(tabIndex, settingsFilter: settingsFilter),
      messengerKey: _contentMessengerKey,
      onProxySelected: onCurProxyInfoChange,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final tier =
        context.select<AppStateModel, WindowSurfaceTier>((m) => m.surfaceTier);
    final visualTier =
        context.select<AppStateModel, VisualEffectsTier>((m) => m.visualTier);
    final advancedMode =
        context.select<AppStateModel, bool>((m) => m.advancedMode);
    final isRestricted =
        context.select<AppStateModel, bool>((m) => m.isRestrictedStandardUser);
    final isMac = Platform.isMacOS;

    // Restricted standard users (Community / Shared PC policy) are locked to
    // Proxies (index 0). In Simple Mode, only Proxies (0) and Settings (4)
    // are visible.
    final effectiveTab = isRestricted
        ? 0
        : ((!advancedMode && _selectedTab != 0 && _selectedTab != 4)
            ? 0
            : _selectedTab);
    final visibleTabs = isRestricted
        ? _restrictedTabs
        : (advancedMode ? _allTabs : _simpleTabs);
    final sidebarSelectedIndex = isRestricted
        ? 0
        : (advancedMode ? effectiveTab : (effectiveTab == 4 ? 1 : 0));

    Widget buildCurrentPage() {
      switch (effectiveTab) {
        case 0:
          return ProxiesPage(
            coreManager: widget.coreManager,
            curProxyInfo: curProxyInfo,
            onCurProxyInfoChange: onCurProxyInfoChange,
            dashboardUrl: widget.urlStr,
          );
        case 1:
          return RulesPage(
            coreManager: widget.coreManager,
            onOpenBypassCidrs: () => _selectTab(4, settingsFilter: 'tun'),
          );
        case 2:
          return ConnectionsPage(coreManager: widget.coreManager);
        case 3:
          return LogPage(coreManager: widget.coreManager);
        case 4:
          return SettingsPage(
            coreManager: widget.coreManager,
            dashboardUrl: widget.urlStr,
            initialCategory: _settingsInitialFilter,
          );
        default:
          return const SizedBox();
      }
    }

    return CallbackShortcuts(
      bindings: isRestricted
          ? const <ShortcutActivator, VoidCallback>{}
          : <ShortcutActivator, VoidCallback>{
              SingleActivator(LogicalKeyboardKey.keyK,
                  meta: isMac, control: !isMac): _openCommandPalette,
              SingleActivator(LogicalKeyboardKey.comma,
                  meta: isMac, control: !isMac): () => _selectTab(4),
              SingleActivator(LogicalKeyboardKey.digit1,
                  meta: isMac, control: !isMac): () => _selectTab(0),
              if (advancedMode) ...{
                SingleActivator(LogicalKeyboardKey.digit2,
                    meta: isMac, control: !isMac): () => _selectTab(1),
                SingleActivator(LogicalKeyboardKey.digit3,
                    meta: isMac, control: !isMac): () => _selectTab(2),
                SingleActivator(LogicalKeyboardKey.digit4,
                    meta: isMac, control: !isMac): () => _selectTab(3),
                SingleActivator(LogicalKeyboardKey.digit5,
                    meta: isMac, control: !isMac): () => _selectTab(4),
              } else ...{
                SingleActivator(LogicalKeyboardKey.digit2,
                    meta: isMac, control: !isMac): () => _selectTab(4),
              },
            },
      child: FocusScope(
        autofocus: true,
        child: Focus(
          autofocus: true,
          child: Scaffold(
          backgroundColor:
              tier.isTranslucent ? Colors.transparent : tokens.canvasOpaque,
          body: LayoutBuilder(
            builder: (context, constraints) {
              final compactSidebar = constraints.maxWidth < 700;
              return Row(
                children: [
                  AppSidebar(
                    tabs: visibleTabs,
                    selectedIndex: sidebarSelectedIndex,
                    onSelected: (i) {
                      if (isRestricted) {
                        _selectTab(0);
                      } else if (advancedMode) {
                        _selectTab(i);
                      } else {
                        _selectTab(i == 1 ? 4 : 0);
                      }
                    },
                    coreManager: widget.coreManager,
                    compact: compactSidebar,
                    messengerKey: _contentMessengerKey,
                    onOpenCommandPalette: _openCommandPalette,
                  ),
                  Expanded(
                    child: ScaffoldMessenger(
                      key: _contentMessengerKey,
                      child: Scaffold(
                        backgroundColor: tokens.canvasFor(tier),
                        body: Column(
                          children: [
                            DragToMoveArea(
                              child: AppHeaderBar(
                                coreManager: widget.coreManager,
                                urlStr: widget.urlStr,
                                curProxyInfo: curProxyInfo,
                                onCurProxyInfoChange: onCurProxyInfoChange,
                              ),
                            ),
                            WindowsServiceBanner(
                                coreManager: widget.coreManager),
                            MacosLimitedModeBanner(
                                coreManager: widget.coreManager),
                            const OsCompatBanner(),
                            Expanded(
                              child: visualTier.enablePageTransitions
                                  ? AnimatedSwitcher(
                                      duration:
                                          visualTier.pageTransitionDuration,
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeOut,
                                      transitionBuilder: (child, anim) {
                                        return FadeTransition(
                                          opacity: anim,
                                          child: SlideTransition(
                                            position: Tween<Offset>(
                                              begin: const Offset(0, 0.012),
                                              end: Offset.zero,
                                            ).animate(anim),
                                            child: child,
                                          ),
                                        );
                                      },
                                      child: KeyedSubtree(
                                        key: ValueKey(effectiveTab),
                                        child: buildCurrentPage(),
                                      ),
                                    )
                                  : KeyedSubtree(
                                      key: ValueKey(effectiveTab),
                                      child: buildCurrentPage(),
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    ),
    );
  }
}
