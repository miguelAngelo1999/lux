import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/core/policy_config.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/policy_writer.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/telemetry.dart' as telem;
import 'package:lux/util/utils.dart' show convertLocale, getHomeDir;
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/updater.dart'
    show
        checkForUpdate,
        showUpdateConfirmDialog,
        showUpdateProgressDialog,
        startUpdate,
        updateProgressDialogOpenNotifier,
        updateStateNotifier,
        UpdateState,
        UpdateInfo;
import 'package:lux/widget/backup_proxies_dialog.dart';
import 'package:lux/widget/lux_horizontal_wheel_scroll.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/lux_scroll_edge_fade.dart';
import 'package:lux/widget/luxwig_easter_egg_dialog.dart';
import 'package:lux/widget/os_compat_banner.dart';
import 'package:lux/widget/setting_tiles.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';
import 'package:window_manager/window_manager.dart';

/// Single-pane Settings styled after macOS System Settings:
/// - No double sidebar — full content width with grouped hairline cards.
/// - Top sticky live search + horizontal category filter pills (`All` shows
///   every group in one smooth scroll; tapping any pill focuses that section).
/// - Updates sit right at the top of `All` so checking/installing takes 1 click.
class SettingsPage extends StatefulWidget {
  final CoreManager coreManager;
  final String dashboardUrl;
  final String? initialCategory;

  const SettingsPage({
    super.key,
    required this.coreManager,
    this.dashboardUrl = '',
    this.initialCategory,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> with WindowListener {
  Setting? _setting;
  bool _isReconnecting = false;
  bool _isSaving = false;
  Timer? _recoveryTimer;
  List<String> _interfaces = [];

  /// `'all'` renders every category card in one scrollable page; any other id
  /// filters to that single category.
  String _selectedCategory = 'all';
  String _query = '';
  final _searchCtrl = TextEditingController();
  final _searchFocusNode = FocusNode();
  final _filterScrollCtrl = ScrollController();
  final Map<String, GlobalKey> _pillKeys = {};

  telem.TelemetryLevel _telemetryLevel = telem.TelemetryLevel.ops;
  String _telemetryUuid = '';
  bool _sendingTelemetryTest = false;
  bool _uuidCopied = false;

  bool _checkingUpdate = false;
  bool _enablingWindowsService = false;
  bool _flushingDns = false;
  bool _resettingProxy = false;
  bool _closingConnections = false;
  bool _repairingCerts = false;
  String _appVersion = '';
  String _pendingUpdateVersion = '';
  String _languagePref = 'system';
  String _promptCredsOnLoginMode = 'off';
  // Shared / Community PC Policy (Admin) editor state
  bool _policyCardExpanded = false;
  bool _policyCardToggledByUser = false;
  String _policyPromptCreds = 'login';
  bool _policyPromptAdmins = true;
  bool _policyRestrictStandardUsers = true;
  bool _policyClearCredsOnLogoff = true;
  bool _policyAllowProxySwitching = true;
  bool _policyLockQuit = false;
  bool _policyAllUsersAutostart = true;
  String _policyDefaultMode = 'mixed';
  bool _policyBusy = false;
  UpdateInfo? _cachedUpdateInfo;

  MitmStatus? _mitmStatus;
  MitmTelemetry? _mitmTelemetry;
  bool _mitmBusy = false;
  bool _showAutoSplices = false;

  // Undercover 7-tap version easter egg state (no UI visibility until unlocked).
  int _versionTapCount = 0;
  DateTime? _lastVersionTap;

  void _handleVersionEasterEggTap() {
    final now = DateTime.now();
    if (_lastVersionTap == null ||
        now.difference(_lastVersionTap!) > const Duration(seconds: 4)) {
      _versionTapCount = 1;
    } else {
      _versionTapCount += 1;
    }
    _lastVersionTap = now;
    if (_versionTapCount >= 7) {
      _versionTapCount = 0;
      _lastVersionTap = null;
      showLuxWigEasterEggDialog(context, widget.coreManager);
    }
  }

  static const _categories = [
    (id: 'updates', glyph: LuxGlyph.download, label: 'Updates'),
    (id: 'general', glyph: LuxGlyph.settings, label: 'General'),
    (id: 'network', glyph: LuxGlyph.globe, label: 'Network'),
    (id: 'tun', glyph: LuxGlyph.route, label: 'TUN / Mixed'),
    (id: 'dns', glyph: LuxGlyph.shield, label: 'DNS'),
    (id: 'recovery', glyph: LuxGlyph.refresh, label: 'Recovery'),
    (id: 'privacy', glyph: LuxGlyph.lock, label: 'Privacy'),
    (id: 'advanced', glyph: LuxGlyph.bolt, label: 'Advanced'),
  ];

  @override
  void initState() {
    super.initState();
    if (widget.initialCategory != null &&
        _categories.any((c) => c.id == widget.initialCategory)) {
      _selectedCategory = widget.initialCategory!;
    }
    final initialAppState = Provider.of<AppStateModel>(context, listen: false);
    _policyCardExpanded = initialAppState.isPolicyManaged;
    if (initialAppState.isPolicyManaged) {
      _policyPromptAdmins = initialAppState.policyStatus.policy.promptAdmins;
    }
    windowManager.addListener(this);
    _load();
    _searchCtrl.addListener(
        () => setState(() => _query = _searchCtrl.text.trim().toLowerCase()));
  }

  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialCategory != oldWidget.initialCategory &&
        widget.initialCategory != null &&
        _categories.any((c) => c.id == widget.initialCategory)) {
      setState(() => _selectedCategory = widget.initialCategory!);
      _scrollSelectedPillIntoView(widget.initialCategory!);
    }
  }

  @override
  void onWindowFocus() {
    if (!_isSaving) _load();
  }

  @override
  void dispose() {
    _recoveryTimer?.cancel();
    windowManager.removeListener(this);
    _searchCtrl.dispose();
    _searchFocusNode.dispose();
    _filterScrollCtrl.dispose();
    super.dispose();
  }

  void _scrollSelectedPillIntoView(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final pillCtx = _pillKeys[id]?.currentContext;
      if (pillCtx == null) return;
      final visualTier =
          Provider.of<AppStateModel>(context, listen: false).visualTier;
      Scrollable.ensureVisible(
        pillCtx,
        alignment: 0.5,
        duration: visualTier.enablePageTransitions
            ? const Duration(milliseconds: 220)
            : Duration.zero,
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _focusSearch() {
    _searchFocusNode.requestFocus();
    if (_searchCtrl.text.isNotEmpty) {
      _searchCtrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchCtrl.text.length,
      );
    }
  }

  bool _isConnectionError(dynamic e) {
    if (e is DioException) {
      if (e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return true;
      }
      final errStr = e.error?.toString() ?? '';
      if (errStr.contains('SocketException') ||
          errStr.contains('Connection refused') ||
          errStr.contains('errno = 61')) {
        return true;
      }
    }
    if (e is SocketException) return true;
    final s = e.toString();
    return s.contains('Connection refused') ||
        s.contains('SocketException') ||
        s.contains('connection error');
  }

  Future<void> _load() async {
    _recoveryTimer?.cancel();
    try {
      final setting = await widget.coreManager.getSetting();
      final ifaces = await widget.coreManager.getSettingInterfaces();
      MitmStatus? mitmStatus;
      try {
        mitmStatus = await widget.coreManager.getMitmStatus();
      } catch (_) {}
      final level = await readTelemetryLevel();
      final parsedLevel = telem.telemetryLevelFromString(level);
      final uuid = parsedLevel == telem.TelemetryLevel.off
          ? (await readTelemetryUuidIfExists() ?? '')
          : await readOrCreateTelemetryUuid();
      final rawVersion = await getAppVersionString();
      unawaited(readLocale().then((lang) {
        if (mounted && _languagePref != lang) {
          setState(() => _languagePref = lang);
        }
      }));
      unawaited(readPromptCredsOnLoginMode().then((mode) {
        if (mounted && _promptCredsOnLoginMode != mode) {
          setState(() => _promptCredsOnLoginMode = mode);
        }
      }));
      unawaited(widget.coreManager.getPolicyStatus().then((status) {
        if (!mounted || !status.managed) return;
        final p = status.policy;
        setState(() {
          if (!_policyCardToggledByUser) {
            _policyCardExpanded = true;
          }
          _policyPromptCreds = p.promptCredsOnLogin.isNotEmpty
              ? p.promptCredsOnLogin
              : 'off';
          _policyPromptAdmins = p.promptAdmins;
          _policyRestrictStandardUsers = p.restrictStandardUsers;
          _policyClearCredsOnLogoff = p.clearCredsOnLogoff;
          _policyAllowProxySwitching = p.allowProxySwitching;
          _policyLockQuit = p.lockQuit;
          _policyDefaultMode =
              p.defaultMode.isNotEmpty ? p.defaultMode : 'mixed';
        });
      }));
      var pending = await readPendingUpdateVersion();
      if (pending != null && pending.isNotEmpty) {
        if (!_isNewerThanCurrent(pending, rawVersion)) {
          await writePendingUpdateVersion(null);
          pending = null;
        }
      }
      if (!mounted) return;
      setState(() {
        _setting = setting;
        _interfaces = ifaces;
        _mitmStatus = mitmStatus ?? _mitmStatus;
        _telemetryLevel = telem.telemetryLevelFromString(level);
        _telemetryUuid = uuid;
        _appVersion = rawVersion;
        _pendingUpdateVersion = pending ?? '';
        _isReconnecting = false;
      });
      if (_selectedCategory != 'all') {
        _scrollSelectedPillIntoView(_selectedCategory);
      }
    } catch (e) {
      if (!mounted) return;
      if (_isConnectionError(e)) {
        setState(() => _isReconnecting = true);
        _attemptCoreRecoveryAndReload();
      } else {
        _notify('Could not load settings: $e', isError: true);
      }
    }
  }

  void _attemptCoreRecoveryAndReload([int attempt = 0]) {
    if (!mounted || attempt >= 5) return;
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(const Duration(seconds: 1), () async {
      if (!mounted) return;
      try {
        await widget.coreManager.ensureCoreRunning();
        final setting = await widget.coreManager.getSetting();
        final ifaces = await widget.coreManager.getSettingInterfaces();
        if (!mounted) return;
        setState(() {
          _setting = setting;
          _interfaces = ifaces;
          _isReconnecting = false;
        });
      } catch (_) {
        if (mounted) {
          _attemptCoreRecoveryAndReload(attempt + 1);
        }
      }
    });
  }

  bool _isNewerThanCurrent(String candidate, String current) {
    try {
      return Version.parse(candidate).compareTo(Version.parse(current)) > 0;
    } catch (_) {
      return candidate != current;
    }
  }

  Future<void> _save(Setting updated) async {
    setState(() => _isSaving = true);
    try {
      await widget.coreManager.saveSetting(updated);
      if (mounted) setState(() => _setting = updated);
    } catch (e) {
      if (!mounted) return;
      if (e is CoreElevationCancelledError) {
        _notify(tl(context, e.message), isError: true);
        await _load();
      } else if (_isConnectionError(e)) {
        _notify(tl(context, 'Reconnecting to Lux core...'), isError: false);
        _attemptCoreRecoveryAndReload();
      } else {
        _notify('Could not save: $e', isError: true);
        await _load();
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  void _notify(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: Duration(milliseconds: isError ? 4000 : 2500),
          backgroundColor: isError ? Colors.red : null,
        ),
      );
  }

  // ── Rows by category ───────────────────────────────────────────────────────

  List<SettingRow> _rowsFor(
    String categoryId, {
    bool advancedMode = true,
    OsCompatInfo? osCompat,
    bool isPolicyManaged = false,
    bool isRestrictedStandardUser = false,
  }) {
    final s = _setting!;
    final saving = _isSaving;
    final isTun = s.mode == ProxyMode.tun || s.mode == ProxyMode.mixed;

    switch (categoryId) {
      case 'updates':
        return [
          SettingRow(
            title: 'Check for Updates',
            keywords: ['version', 'upgrade', 'appcast'],
            build: (ctx) => _updateHeroRow(ctx),
          ),
          SettingRow(
            title: 'Latest updates',
            keywords: ['latest', 'insider', 'beta', 'early', 'pre-release', 'test'],
            build: (ctx) => FutureBuilder<bool>(
              future: readBetaUpdatesEnabled(),
              builder: (ctx, snap) {
                final isLatest = snap.data ?? false;
                return switchTile(
                  title: 'Latest updates',
                  subtitle: isLatest
                      ? 'Latest updates active. You receive the newest builds early, plus all stable releases.'
                      : 'Get the latest builds as soon as they are ready, before the regular stable release.',
                  value: isLatest,
                  onChanged: (v) async {
                    final statusMsg = v
                        ? tl(context, 'Latest updates enabled')
                        : tl(context, 'Latest updates disabled');
                    final upToDateMsg = tl(context, 'You are up to date');
                    setState(() => _checkingUpdate = true);
                    try {
                      await writeBetaUpdatesEnabled(v);
                      await clearLastUpdateCheckAt();
                      _notify(statusMsg);
                      await _load();
                      final info = await checkForUpdate();
                      _cachedUpdateInfo = info;
                      if (!mounted) return;
                      if (info != null && info.hasUpdate) {
                        await writePendingUpdateVersion(info.latestVersion);
                        if (!mounted) return;
                        setState(() {
                          _pendingUpdateVersion = info.latestVersion;
                          _checkingUpdate = false;
                        });
                        await showUpdateConfirmDialog(context, info);
                      } else {
                        await writePendingUpdateVersion(null);
                        if (!mounted) return;
                        setState(() {
                          _pendingUpdateVersion = '';
                          _checkingUpdate = false;
                        });
                        _notify(upToDateMsg);
                      }
                    } catch (e) {
                      if (mounted) {
                        _notify('Update check failed: $e', isError: true);
                      }
                    } finally {
                      if (mounted) setState(() => _checkingUpdate = false);
                    }
                  },
                );
              },
            ),
          ),
        ];

      case 'general':
        return [
          SettingRow(
            title: 'Interface Mode',
            keywords: ['simple', 'advanced', 'power', 'mode', 'ui', 'beginner'],
            build: (ctx) {
              final isAdv = ctx.select<AppStateModel, bool>((m) => m.advancedMode);
              return segmentedTile<bool>(
                context: ctx,
                title: 'Interface Mode',
                subtitle: isAdv
                    ? 'Full controls: routing rules, logs, DNS, and backup proxy failover.'
                    : 'Clean everyday view: Proxies and essential settings only.',
                value: isAdv,
                options: const [false, true],
                label: (v) => v ? 'Advanced' : 'Simple',
                onChanged: (v) async {
                  await writeAdvancedMode(v);
                  if (!mounted) return;
                  // ignore: use_build_context_synchronously
                  Provider.of<AppStateModel>(context, listen: false)
                      .updateAdvancedMode(v);
                },
              );
            },
          ),
          SettingRow(
            title: 'Theme',
            keywords: ['dark', 'light', 'appearance', 'obsidian', 'porcelain'],
            build: (ctx) => _themeTile(ctx),
          ),
          SettingRow(
            title: 'Visual Effects',
            keywords: [
              'visual',
              'effects',
              'performance',
              'cpu',
              'memory',
              'ram',
              'animations',
              'reduced',
              'sparkline',
              'battery',
            ],
            build: (ctx) {
              final mode = ctx.select<AppStateModel, VisualEffectsMode>(
                (m) => m.visualEffectsMode,
              );
              final tier = ctx.select<AppStateModel, VisualEffectsTier>(
                (m) => m.visualTier,
              );
              final hw = ctx.select<AppStateModel, HardwareVisualProfile>(
                (m) => m.hardwareProfile,
              );
              final tierLabel = switch (tier) {
                VisualEffectsTier.full => tl(ctx, 'Full'),
                VisualEffectsTier.balanced => tl(ctx, 'Balanced'),
                VisualEffectsTier.reduced => tl(ctx, 'Reduced'),
              };
              final sub = switch (mode) {
                VisualEffectsMode.auto => tier == VisualEffectsTier.reduced
                    ? '${tl(ctx, 'Auto')}: $tierLabel — ${tl(ctx, 'saving CPU & memory')}'
                    : '${tl(ctx, 'Auto')}: $tierLabel (${hw.describeHardware(singularCore: tl(ctx, 'core'), pluralCores: tl(ctx, 'cores'))})',
                VisualEffectsMode.full => tl(
                    ctx,
                    'All luxury visuals enabled (sparkline, pulse, transitions, glass fade).',
                  ),
                VisualEffectsMode.reduced => tl(
                    ctx,
                    'Minimal animations and effects to save CPU and memory.',
                  ),
              };
              return segmentedTile<VisualEffectsMode>(
                context: ctx,
                title: 'Visual Effects',
                subtitle: sub,
                value: mode,
                options: const [
                  VisualEffectsMode.auto,
                  VisualEffectsMode.full,
                  VisualEffectsMode.reduced,
                ],
                label: (v) => switch (v) {
                  VisualEffectsMode.auto => 'Auto',
                  VisualEffectsMode.full => 'Full',
                  VisualEffectsMode.reduced => 'Reduced',
                },
                onChanged: (v) async {
                  await writeVisualEffectsMode(v);
                  if (!mounted) return;
                  // ignore: use_build_context_synchronously
                  Provider.of<AppStateModel>(context, listen: false)
                      .updateVisualEffectsMode(v);
                },
              );
            },
          ),
          SettingRow(
            title: 'Language',
            keywords: ['idioma', 'locale', 'translation', 'portuguese', 'i18n'],
            build: (ctx) => _languageTile(ctx),
          ),
          SettingRow(
            title: 'Auto Launch',
            keywords: ['startup', 'login', 'boot'],
            build: (_) => switchTile(
              title: 'Auto Launch',
              subtitle: 'Start Lux when you log in',
              value: s.autoLaunch,
              onChanged: saving ? null : (v) => _save(s.copyWith(autoLaunch: v)),
            ),
          ),
          SettingRow(
            title: 'Auto Connect',
            keywords: ['connect', 'startup'],
            build: (_) => switchTile(
              title: 'Auto Connect',
              subtitle: 'Connect proxy when Lux opens',
              value: s.autoConnect,
              onChanged:
                  saving ? null : (v) => _save(s.copyWith(autoConnect: v)),
            ),
          ),
          if (!isPolicyManaged && !_policyCardExpanded)
            SettingRow(
              title: 'Prompt for credentials on login',
              keywords: [
                'credentials',
                'password',
                'login',
                'shared',
                'community',
              ],
              build: (ctx) => segmentedTile<String>(
                context: ctx,
                title: 'Prompt for credentials on login',
                subtitle: _promptCredsOnLoginMode == 'login' && !s.autoLaunch
                    ? 'For shared or community computers: clears saved proxy passwords '
                        'and asks for new credentials before connecting. Launch at '
                        'Login is off, so Lux prompts every time you open it — '
                        'credentials are never reused.'
                    : 'For shared or community computers: clears saved proxy passwords '
                        'and asks for new credentials before connecting.',
                value: _promptCredsOnLoginMode,
                options: const ['off', 'login', 'always'],
                label: (v) => switch (v) {
                  'login' => 'On login & restart',
                  'always' => 'On every app open',
                  _ => 'Off',
                },
                onChanged: (v) async {
                  // Persist to lux_prefs.json (the app reads this on launch) AND
                  // mirror into core config.json so the Go core's AutoStartOnBoot
                  // and the Windows LuxCoreService see the same mode.
                  await writePromptCredsOnLoginMode(v);
                  await _save(s.copyWith(promptCredsOnLogin: v));
                  if (!mounted) return;
                  setState(() => _promptCredsOnLoginMode = v);
                },
              ),
            ),
          SettingRow(
            title: 'Sensitive Info Mode',
            keywords: ['privacy', 'hide', 'ip', 'screenshot'],
            build: (_) => switchTile(
              title: 'Sensitive Info Mode',
              subtitle: 'Hide IP addresses and proxy names in UI',
              value: s.sensitiveInfoMode ?? false,
              onChanged: saving
                  ? null
                  : (v) => _save(s.copyWith(sensitiveInfoMode: v)),
            ),
          ),
          if (!isRestrictedStandardUser)
            SettingRow(
              title: 'Shared / Community PC Policy (Admin)',
              keywords: [
                'shared',
                'community',
                'policy',
                'admin',
                'standard',
                'restrict',
                'kiosk',
                'multi-user',
                'autostart',
                'logoff',
                'credentials',
                'password',
                'login',
                'prompt',
              ],
              build: (ctx) => _sharedPcPolicyTile(ctx),
            ),
          if (widget.coreManager.isWindows)
            SettingRow(
              title: 'Background Service',
              keywords: [
                'windows',
                'service',
                'admin',
                'uac',
                'uwp',
                'store',
                'icloud',
                'limited',
                'mixed',
                'tun',
                'elevation',
              ],
              build: (ctx) => _windowsServiceTile(ctx),
            ),
          if (osCompat != null && osCompat.shouldShowCompatNotice)
            SettingRow(
              title: 'Compatibility Mode',
              keywords: [
                'compatibility',
                'legacy',
                'os',
                'windows 7',
                'macos',
                'monterey',
                'intel',
                'blur',
                'launchagent',
                'wintun',
                'fallback',
              ],
              build: (ctx) => _osCompatTile(ctx, osCompat),
            ),
        ];

      case 'network':
        return [
          SettingRow(
            title: 'Proxy Mode',
            keywords: ['tun', 'system', 'mixed'],
            build: (ctx) => segmentedTile<ProxyMode>(
              context: ctx,
              title: 'Proxy Mode',
              subtitle: _proxyModeExplanation(s.mode),
              value: s.mode,
              options: const [ProxyMode.system, ProxyMode.mixed, ProxyMode.tun],
              label: getModeLabel,
              onChanged: saving ? null : (v) => _save(s.copyWith(mode: v)),
            ),
          ),
          SettingRow(
            title: 'Auto Home/Office',
            keywords: [
              'auto',
              'switch',
              'home',
              'office',
              'network',
              'detect',
              'bypass',
              'captive',
              'portal',
              'airport',
              'hotel',
              'pac',
            ],
            build: (ctx) => FutureBuilder<bool>(
              future: readAutoSwitchEnabled(),
              builder: (ctx, snap) => switchTile(
                title: 'Auto Home/Office',
                subtitle:
                    'Uses your work proxy when reachable (including PAC & SOCKS5) '
                    'and direct internet at home. Captive Wi-Fi login assist always '
                    'works automatically.',
                value: snap.data ?? false,
                onChanged: (v) async {
                  final enabledMsg = tl(context, 'Auto Home/Office enabled');
                  final disabledMsg = tl(context, 'Auto Home/Office disabled');
                  await writeAutoSwitchEnabled(v);
                  await widget.coreManager.setNetSwitchEnabled(v);
                  if (v) {
                    final lastId = await readLastUserProxyId();
                    await widget.coreManager.syncNetSwitchConfig(lastId);
                  }
                  if (!mounted) return;
                  _notify(v ? enabledMsg : disabledMsg);
                  setState(() {});
                },
              ),
            ),
          ),
          if (advancedMode)
            SettingRow(
              title: 'Stay connected',
              keywords: [
                'stay',
                'connected',
                'failover',
                'backup',
                'never give up',
                'retry',
                'health',
              ],
              build: (ctx) => FutureBuilder<bool>(
                future: readStayConnectedEnabled(),
                builder: (ctx, snap) => switchTile(
                  title: 'Stay connected',
                  subtitle:
                      'If your proxy stops working, move new connections to a backup '
                      'proxy while letting active downloads finish, and return once '
                      'yours is stable.',
                  value: snap.data ?? false,
                  onChanged: (v) async {
                    final enabledMsg = tl(context, 'Stay connected enabled');
                    final disabledMsg = tl(context, 'Stay connected disabled');
                    await writeStayConnectedEnabled(v);
                    await widget.coreManager.setStayConnectedEnabled(v);
                    if (v) {
                      final lastId = await readLastUserProxyId();
                      final mode = await readBackupMode();
                      final ids = await readBackupProxyIds();
                      await widget.coreManager.syncNetSwitchConfig(
                        lastId,
                        stayConnected: true,
                        backupMode: mode,
                        backupProxyIds: ids,
                      );
                    }
                    if (!mounted) return;
                    _notify(v ? enabledMsg : disabledMsg);
                    setState(() {});
                  },
                ),
              ),
            ),
          if (advancedMode)
            SettingRow(
              title: 'Backup proxies',
              keywords: ['backup', 'failover', 'stay connected', 'pool', 'selected'],
              build: (ctx) => FutureBuilder<(String, List<String>)>(
                future: Future.wait([readBackupMode(), readBackupProxyIds()])
                    .then((r) => (r[0] as String, r[1] as List<String>)),
                builder: (ctx, snap) {
                  final mode = snap.data?.$1 ?? 'all';
                  final ids = snap.data?.$2 ?? const <String>[];
                  final sub = mode == 'selected'
                      ? tl(ctx, 'Only selected proxies ({count} selected)')
                          .replaceAll('{count}', '${ids.length}')
                      : tl(ctx, 'All saved proxies in list order');
                  return actionTile(
                    context: ctx,
                    title: 'Backup proxies',
                    subtitle: sub,
                    buttonLabel: 'Configure',
                    glyph: LuxGlyph.swap,
                    onPressed: () async {
                      final list = await widget.coreManager.getProxyList();
                      if (!mounted) return;
                      final choice = await showDialog<BackupPoolChoice>(
                        context: context,
                        builder: (_) => BackupProxiesDialog(
                          proxies: list.proxies,
                          initialMode: mode,
                          initialSelectedIds: ids,
                        ),
                      );
                      if (choice == null) return;
                      await writeBackupMode(choice.mode);
                      await writeBackupProxyIds(choice.proxyIds);
                      await widget.coreManager.setBackupConfig(
                        mode: choice.mode,
                        proxyIds: choice.proxyIds,
                      );
                      if (!mounted) return;
                      _notify(
                        choice.mode == 'selected'
                            ? tl(context, 'Backup proxies updated ({count} selected)')
                                .replaceAll('{count}', '${choice.proxyIds.length}')
                            : tl(context, 'Backup proxies set to all saved proxies'),
                      );
                      setState(() {});
                    },
                  );
                },
              ),
            ),
          if (advancedMode)
            SettingRow(
              title: 'Default Interface',
              keywords: ['en0', 'wifi', 'ethernet', 'adapter'],
              build: (_) => dropdownTile<String>(
                title: 'Default Interface',
                value: s.defaultInterface,
                options: ['', ..._interfaces],
                label: (v) => v.isEmpty ? 'Auto' : v,
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(defaultInterface: v)),
              ),
            ),
          if (advancedMode)
            SettingRow(
              title: 'Local Server Port',
              keywords: ['1090', 'listen', 'http proxy'],
              build: (_) => numberTile(
                title: 'Local Server Port',
                value: s.localServerPort,
                subtitle: 'Port Lux listens on for proxy traffic',
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(localServerPort: v)),
              ),
            ),
          if (advancedMode)
            SettingRow(
              title: 'Allow LAN',
              keywords: ['share', 'network', 'other devices'],
              build: (_) => switchTile(
                title: 'Allow LAN',
                subtitle: 'Allow other devices to connect via LAN',
                value: s.allowLan,
                onChanged: saving ? null : (v) => _save(s.copyWith(allowLan: v)),
              ),
            ),
          if (advancedMode)
            SettingRow(
              title: 'HTTPS Inspection (MITM)',
              keywords: [
                'mitm',
                'https',
                'inspection',
                'url',
                'certificate',
                'ca',
                'autosplice',
                'tls',
                'decrypt',
                'ssl',
              ],
              build: (ctx) => _mitmSectionTile(ctx),
            ),
          if (advancedMode)
            SettingRow(
              title: 'Send app identity to proxy',
              keywords: [
                'app',
                'identity',
                'header',
                'x-lux-app',
                'squid',
                'openswg',
                'hmac',
                'connect',
              ],
              build: (_) => switchTile(
                title: 'Send app identity to proxy',
                subtitle:
                    'Sends X-Lux-App headers on upstream proxy CONNECT only (never sent to websites).',
                value: s.sendAppIdentity,
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(sendAppIdentity: v)),
              ),
            ),
          if (advancedMode && s.sendAppIdentity)
            SettingRow(
              title: 'App identity secret (HMAC)',
              keywords: ['hmac', 'secret', 'x-lux-app', 'signature', 'openswg'],
              build: (_) => textFieldTile(
                title: 'App identity secret (HMAC)',
                value: s.appIdentitySecret,
                hint: 'Optional shared secret for OpenSWG / Squid',
                subtitle:
                    'Signs X-Lux-App CONNECT headers with HMAC-SHA256 to prevent spoofing.',
                obscure: true,
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(appIdentitySecret: v.trim())),
              ),
            ),
        ];

      case 'tun':
        if (!isTun) {
          return [
            SettingRow(
              title: 'TUN settings unavailable',
              build: (ctx) {
                final tokens = LuxTokens.of(ctx);
                return Padding(
                  padding: const EdgeInsets.all(14),
                  child: TText(
                    'These settings apply to TUN and Mixed mode. Switch Proxy '
                    'Mode to Mixed or TUN to enable them.',
                    style: TextStyle(fontSize: 12, color: tokens.textMuted),
                  ),
                );
              },
            ),
          ];
        }
        return [
          SettingRow(
            title: 'Block QUIC',
            keywords: ['http3', 'udp', '443', 'youtube'],
            build: (_) => switchTile(
              title: 'Block QUIC',
              subtitle: 'Disable HTTP/3 (fixes YouTube and some sites)',
              value: s.blockQuic ?? false,
              onChanged: saving ? null : (v) => _save(s.copyWith(blockQuic: v)),
            ),
          ),
          SettingRow(
            title: 'Find Process',
            keywords: ['process rules', 'app', 'connections'],
            build: (_) => switchTile(
              title: 'Find Process',
              subtitle:
                  'Identify which app made each connection (shows in Connections)',
              value: s.shouldFindProcess ?? false,
              onChanged: saving
                  ? null
                  : (v) => _save(s.copyWith(shouldFindProcess: v)),
            ),
          ),
          SettingRow(
            title: 'Bypass CIDRs',
            keywords: [
              'bypass',
              'cidr',
              'subnets',
              'ip',
              'lan',
              'route',
              'exclude',
              'tun'
            ],
            build: (ctx) => _bypassCidrsTile(ctx, s),
          ),
        ];

      case 'dns':
        return [
          SettingRow(
            title: 'Fake IP',
            keywords: ['dns', 'performance', 'resolve'],
            build: (_) => switchTile(
              title: 'Fake IP',
              subtitle: 'Forward DNS queries to proxy for better performance',
              value: s.fakeIp ?? false,
              onChanged: saving ? null : (v) => _save(s.copyWith(fakeIp: v)),
            ),
          ),
          SettingRow(
            title: 'Disable DNS Cache',
            keywords: ['cache', 'stale', 'resolve'],
            build: (_) => switchTile(
              title: 'Disable DNS Cache',
              subtitle: 'Always get latest DNS responses',
              value: s.disableDnsCache ?? false,
              onChanged: saving
                  ? null
                  : (v) => _save(s.copyWith(disableDnsCache: v)),
            ),
          ),
          SettingRow(
            title: 'Hijack DNS',
            keywords: ['system dns', 'networksetup', 'intercept'],
            build: (_) => switchTile(
              title: 'Hijack DNS',
              subtitle: 'Modify system DNS to route through Lux',
              value: s.hijackDns,
              onChanged: saving ? null : (v) => _save(s.copyWith(hijackDns: v)),
            ),
          ),
        ];

      case 'recovery':
        return [
          SettingRow(
            title: 'Flush DNS Cache',
            keywords: [
              'dns',
              'flush',
              'cache',
              'resolve',
              'website',
              'stale',
              'fakeip',
              'fix',
              'repair',
              'recovery',
            ],
            build: (ctx) => actionTile(
              context: ctx,
              title: 'Flush DNS Cache',
              subtitle:
                  'Clear stale DNS entries in Lux and the OS without disconnecting.',
              buttonLabel: 'Flush',
              glyph: LuxGlyph.refresh,
              busy: _flushingDns,
              onPressed: _flushingDns ? null : _runFlushDns,
            ),
          ),
          SettingRow(
            title: 'Reset Stuck Proxy & DNS',
            keywords: [
              'reset',
              'proxy',
              'stuck',
              'no internet',
              'offline',
              'direct',
              'crash',
              'network',
              'restore',
              'fix',
              'recovery',
            ],
            build: (ctx) => actionTile(
              context: ctx,
              title: 'Reset Stuck Proxy & DNS',
              subtitle:
                  'Restore direct internet if Lux closed unexpectedly and left proxy or DNS active.',
              buttonLabel: 'Reset',
              glyph: LuxGlyph.globe,
              busy: _resettingProxy,
              onPressed:
                  _resettingProxy ? null : () => _runResetStuckProxyAndDns(),
            ),
          ),
          SettingRow(
            title: 'Close Stuck Connections',
            keywords: [
              'connections',
              'stuck',
              'frozen',
              'hung',
              'sockets',
              'tabs',
              'sleep',
              'wake',
              'reset',
              'recovery',
            ],
            build: (ctx) => actionTile(
              context: ctx,
              title: 'Close Stuck Connections',
              subtitle:
                  'Drop hung sockets after sleep or proxy changes without restarting Wi-Fi.',
              buttonLabel: 'Close All',
              glyph: LuxGlyph.close,
              busy: _closingConnections,
              onPressed:
                  _closingConnections ? null : _runCloseStuckConnections,
            ),
          ),
          SettingRow(
            title: 'Repair App Certificates',
            keywords: [
              'certificate',
              'cert',
              'ca',
              'ssl',
              'tls',
              'node',
              'electron',
              'vscode',
              'antigravity',
              'python',
              'firefox',
              'npm',
              'mitm',
              'trust',
              'repair',
              'recovery',
            ],
            build: (ctx) => actionTile(
              context: ctx,
              title: 'Repair App Certificates',
              subtitle:
                  'Refresh trusted CA certificates for VS Code, Node.js, Electron, Python, and Firefox.',
              buttonLabel: 'Repair',
              glyph: LuxGlyph.shield,
              busy: _repairingCerts,
              onPressed: _repairingCerts ? null : _runRepairAppCertificates,
            ),
          ),
        ];

      case 'privacy':
        return [
          SettingRow(
            title: 'Anonymous usage data',
            keywords: ['telemetry', 'analytics', 'reporting', 'privacy'],
            build: (ctx) => _telemetryTile(ctx),
          ),
          SettingRow(
            title: 'Device ID',
            keywords: ['uuid', 'telemetry', 'support'],
            build: (ctx) => copyableTile(
              context: ctx,
              title: 'Device ID',
              value: _telemetryUuid.isEmpty
                  ? tl(ctx, 'not generated')
                  : _telemetryUuid,
              subtitle: 'Random, not linked to any account. Quote it in reports.',
              copied: _uuidCopied,
              onCopy: () async {
                await Clipboard.setData(ClipboardData(text: _telemetryUuid));
                if (!mounted) return;
                setState(() => _uuidCopied = true);
                Future.delayed(const Duration(seconds: 2), () {
                  if (mounted) setState(() => _uuidCopied = false);
                });
              },
            ),
          ),
        ];

      case 'advanced':
        return [
          SettingRow(
            title: 'Fastest proxy (latency test)',
            keywords: ['auto mode', 'fallback', 'url-test', 'latency', 'fastest'],
            build: (_) => switchTile(
              title: 'Fastest proxy (latency test)',
              subtitle:
                  'Core-level latency probing (url-test / fallback) across proxies',
              value: s.autoModeEnabled,
              onChanged: saving
                  ? null
                  : (v) => _save(s.copyWith(autoModeEnabled: v)),
            ),
          ),
          if (s.autoModeEnabled)
            SettingRow(
              title: 'Selection strategy',
              keywords: ['auto mode type', 'fallback', 'url-test'],
              build: (_) => dropdownTile<String>(
                title: 'Selection strategy',
                value: s.autoModeType.isEmpty ? 'fallback' : s.autoModeType,
                options: const ['fallback', 'url-test'],
                label: (v) =>
                    v == 'fallback' ? 'Fallback' : 'URL Test (fastest)',
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(autoModeType: v)),
              ),
            ),
          if (s.autoModeEnabled)
            SettingRow(
              title: 'Test URL',
              keywords: ['latency', 'probe'],
              build: (_) => textFieldTile(
                title: 'Test URL',
                value: s.autoModeUrl,
                hint: 'https://google.com',
                onChanged: saving
                    ? null
                    : (v) => _save(s.copyWith(autoModeUrl: v)),
              ),
            ),
          SettingRow(
            title: 'Configuration file',
            keywords: [
              'config',
              'config.json',
              'import',
              'export',
              'edit',
              'backup',
              'restore'
            ],
            build: (ctx) => _configFileRow(ctx),
          ),
          SettingRow(
            title: 'Update Server',
            keywords: ['appcast', 'url', 'custom', 'updates'],
            build: (ctx) => _appcastTile(ctx),
          ),
          if (widget.dashboardUrl.isNotEmpty)
            SettingRow(
              title: 'Web Dashboard',
              keywords: ['web', 'browser', 'dashboard', 'debug', 'advanced'],
              build: (ctx) => actionTile(
                context: ctx,
                title: 'Web Dashboard',
                subtitle: 'Open the built-in browser dashboard (advanced)',
                buttonLabel: 'Open',
                glyph: LuxGlyph.externalLink,
                onPressed: () => launchUrl(Uri.parse(widget.dashboardUrl)),
              ),
            ),
        ];
    }
    return [];
  }

  String _proxyModeExplanation(ProxyMode mode) {
    switch (mode) {
      case ProxyMode.system:
        return 'Sets system HTTP/HTTPS proxy — browsers & standard apps.';
      case ProxyMode.mixed:
        return 'System proxy plus TUN capture for all apps (recommended).';
      case ProxyMode.tun:
        return 'Virtual network interface capturing all system traffic.';
    }
  }

  Widget _updateHeroRow(BuildContext context) {
    final tokens = LuxTokens.of(context);
    return ValueListenableBuilder<UpdateState>(
      valueListenable: updateStateNotifier,
      builder: (ctx, updateState, _) {
        return ValueListenableBuilder<bool>(
          valueListenable: updateProgressDialogOpenNotifier,
          builder: (ctx, dialogOpen, _) {
        final isDownloading = updateState.isDownloading;
        final hasPending = _pendingUpdateVersion.isNotEmpty ||
            (updateState.updateInfo != null &&
                updateState.updateInfo!.hasUpdate);
        final targetVersion = _pendingUpdateVersion.isNotEmpty
            ? _pendingUpdateVersion
            : (updateState.updateInfo?.latestVersion ?? '');

        if (hasPending || isDownloading) {
          final progress = updateState.progress;
          final pct = progress != null ? (progress * 100).toInt() : null;
          final statusText = updateState.status;

          return ListTile(
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            title: Row(children: [
              TText(
                isDownloading ? 'Updating...' : 'Update available',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                decoration: BoxDecoration(
                  color: tokens.amber.withValues(alpha: 0.14),
                  border: Border.all(
                      color: tokens.amber.withValues(alpha: 0.45), width: 0.75),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  targetVersion,
                  style: luxMonoStyle(
                    fontSize: 10.5,
                    color: tokens.amber,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ]),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 2),
                Text(
                  '$_appVersion → $targetVersion',
                  style: luxMonoStyle(fontSize: 11, color: tokens.textMuted),
                ),
                if (isDownloading && !dialogOpen) ...[
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: (progress == null || progress < 0.02)
                          ? null
                          : progress,
                      minHeight: 4,
                      backgroundColor: tokens.subtlePillBg,
                      valueColor: AlwaysStoppedAnimation<Color>(tokens.amber),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    statusText.isNotEmpty
                        ? statusText
                        : (pct != null
                            ? '${tl(ctx, 'Downloading…')} $pct%'
                            : tl(ctx, 'Downloading…')),
                    style: TextStyle(fontSize: 11, color: tokens.amber),
                  ),
                ],
              ],
            ),
            trailing: _checkingUpdate
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.8, color: tokens.cobalt),
                  )
                : isDownloading
                    ? FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: tokens.amber,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          minimumSize: const Size(0, 29),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(7)),
                        ),
                        onPressed: () {
                          if (updateState.updateInfo != null) {
                            showUpdateProgressDialog(
                                context, updateState.updateInfo!);
                          }
                        },
                        child: Text(
                          pct != null ? '$pct%' : tl(context, 'Updating...'),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                      )
                    : FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: tokens.amber,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          minimumSize: const Size(0, 29),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(7)),
                        ),
                        onPressed: () async {
                          final upToDateMsg = tl(context, 'You are up to date');
                          UpdateInfo? info = _cachedUpdateInfo;
                          if (info == null ||
                              !info.hasUpdate ||
                              info.latestVersion != targetVersion) {
                            setState(() => _checkingUpdate = true);
                            try {
                              info = await checkForUpdate();
                              _cachedUpdateInfo = info;
                            } finally {
                              if (mounted) {
                                setState(() => _checkingUpdate = false);
                              }
                            }
                          }
                          if (!mounted) return;
                          if (info == null || !info.hasUpdate) {
                            await writePendingUpdateVersion(null);
                            if (!mounted) return;
                            setState(() => _pendingUpdateVersion = '');
                            _notify(upToDateMsg);
                            return;
                          }
                          final updateInfo = info;
                          await writePendingUpdateVersion(
                              updateInfo.latestVersion);
                          if (!mounted || !context.mounted) return;
                          setState(() =>
                              _pendingUpdateVersion = updateInfo.latestVersion);
                          await startUpdate(context, updateInfo,
                              showDialog: true);
                        },
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: const [
                            LuxIcon(LuxGlyph.download,
                                size: 12.5, color: Colors.white),
                            SizedBox(width: 5),
                            TText('Update', style: TextStyle(fontSize: 11.5)),
                          ],
                        ),
                      ),
          );
        }

        return GestureDetector(
          key: const Key('settings_version_easter_egg_hit'),
          behavior: HitTestBehavior.translucent,
          onTap: _handleVersionEasterEggTap,
          child: actionTile(
            context: ctx,
            title: 'Check for Updates',
            subtitle: '${tl(ctx, 'Current version')} $_appVersion',
            buttonLabel: 'Check',
            glyph: LuxGlyph.refresh,
            busy: _checkingUpdate,
            onPressed: _checkingUpdate ? null : _runUpdateCheck,
          ),
        );
          },
        );
      },
    );
  }

  Widget _configFileRow(BuildContext context) {
    final tokens = LuxTokens.of(context);
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      title: TText(
        'Configuration file',
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w400,
          color: tokens.textPrimary,
        ),
      ),
      subtitle: TText(
        'Export a backup, import one, or edit config.json directly.',
        style: TextStyle(fontSize: 11, color: tokens.textMuted),
      ),
      trailing: Wrap(
        spacing: 6,
        children: [
          OutlinedButton(
            onPressed: _exportConfig,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textPrimary,
              side: BorderSide(color: tokens.hairlineStrong, width: 0.75),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 29),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LuxIcon(LuxGlyph.upload, size: 12, color: tokens.textSecondary),
                const SizedBox(width: 5),
                const TText('Export', style: TextStyle(fontSize: 11.5)),
              ],
            ),
          ),
          OutlinedButton(
            onPressed: _editConfig,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textPrimary,
              side: BorderSide(color: tokens.hairlineStrong, width: 0.75),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 29),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LuxIcon(LuxGlyph.edit, size: 12, color: tokens.textSecondary),
                const SizedBox(width: 5),
                const TText('Edit', style: TextStyle(fontSize: 11.5)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ── Config import / export / edit ──────────────────────────────────────────

  Future<void> _exportConfig() async {
    try {
      final content = await widget.coreManager.exportConfig();
      final dir = await getApplicationSupportDirectory();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final file = File('${dir.path}/config-backup-$stamp.json');
      await file.writeAsString(content);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Config exported to ${file.path}'),
          duration: const Duration(seconds: 8),
          action: SnackBarAction(
            label: 'Copy path',
            onPressed: () => Clipboard.setData(ClipboardData(text: file.path)),
          ),
        ),
      );
    } catch (e) {
      _notify('Export failed: $e', isError: true);
    }
  }

  Future<void> _editConfig() async {
    String content;
    try {
      content = await widget.coreManager.exportConfig();
    } catch (e) {
      _notify('Could not load config: $e', isError: true);
      return;
    }
    if (!mounted) return;
    final ctrl = TextEditingController(text: content);
    final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(children: [
          LuxIcon(LuxGlyph.edit, size: 17),
          SizedBox(width: 8),
          TText('Edit config.json'),
        ]),
        content: SizedBox(
          width: 560,
          height: 440,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const TText(
                'Paste a backup here to import it, or edit and save. '
                'Invalid JSON will be rejected.',
                style: TextStyle(fontSize: 11),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: TextField(
                  controller: ctrl,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  style: luxMonoStyle(fontSize: 11),
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.all(8),
                    isDense: true,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const TText('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const TText('Save & Apply'),
          ),
        ],
      ),
    );

    if (save != true) return;
    try {
      jsonDecode(ctrl.text);
    } catch (e) {
      _notify('Not valid JSON — not saved.', isError: true);
      return;
    }
    try {
      await widget.coreManager.importConfig(ctrl.text);
      if (!mounted) return;
      _notify('Config applied. Restart the connection if needed.');
      Provider.of<AppStateModel>(context, listen: false).bumpProxyList();
    } catch (e) {
      final msg = e is DioException
          ? (e.response?.data is Map
              ? (e.response!.data['message'] ?? e.message)
              : e.message)
          : e.toString();
      _notify('Import rejected: $msg', isError: true);
    }
  }

  // ── Individual complex rows ────────────────────────────────────────────────

  Future<void> _applySharedPcPolicy() async {
    if (_policyBusy) return;
    setState(() => _policyBusy = true);
    try {
      final rawConfig = await widget.coreManager.getRawConfig();
      if (rawConfig == null) {
        _notify('Could not read current configuration from core.', isError: true);
        return;
      }
      final policy = MachinePolicy(
        version: 1,
        promptCredsOnLogin: _policyPromptCreds,
        promptAdmins: _policyPromptAdmins,
        restrictStandardUsers: _policyRestrictStandardUsers,
        clearCredsOnLogoff: _policyClearCredsOnLogoff,
        allowProxySwitching: _policyAllowProxySwitching,
        lockQuit: _policyLockQuit,
        defaultMode: _policyDefaultMode,
      );
      final corePath = '${Paths.assetsBin.path}${Platform.pathSeparator}${LuxCoreName.name}';
      final res = await applyMachinePolicyAsAdmin(
        policy: policy,
        rawConfig: rawConfig,
        enableAllUsersAutostart: _policyAllUsersAutostart,
        corePath: Platform.isMacOS ? corePath : null,
      );
      if (!mounted) return;
      if (res.ok) {
        await widget.coreManager.getPolicyStatus();
        if (mounted) {
          setState(() {
            _policyCardExpanded = true;
            _policyCardToggledByUser = false;
          });
        }
        _notify('Shared PC policy saved for all users.');
      } else if (res.cancelled) {
        _notify('Administrator authentication cancelled.');
      } else {
        _notify(
          res.error.isNotEmpty
              ? 'Failed to save policy: ${res.error}'
              : 'Failed to save shared PC policy.',
          isError: true,
        );
      }
    } catch (e) {
      if (mounted) _notify('Failed to save policy: $e', isError: true);
    } finally {
      if (mounted) setState(() => _policyBusy = false);
    }
  }

  Future<void> _removeSharedPcPolicy() async {
    if (_policyBusy) return;
    setState(() => _policyBusy = true);
    try {
      final res = await removeMachinePolicyAsAdmin();
      if (!mounted) return;
      if (res.ok) {
        await widget.coreManager.getPolicyStatus();
        _notify('Machine policy disabled and removed.');
      } else if (res.cancelled) {
        _notify('Administrator authentication cancelled.');
      } else {
        _notify(
          res.error.isNotEmpty
              ? 'Failed to remove policy: ${res.error}'
              : 'Failed to remove machine policy.',
          isError: true,
        );
      }
    } catch (e) {
      if (mounted) _notify('Failed to remove policy: $e', isError: true);
    } finally {
      if (mounted) setState(() => _policyBusy = false);
    }
  }

  Widget _sharedPcPolicyTile(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final policyStatus =
        context.select<AppStateModel, PolicyStatus>((m) => m.policyStatus);
    final visualTier =
        context.select<AppStateModel, VisualEffectsTier>((m) => m.visualTier);
    final isManaged = policyStatus.managed;

    return Column(
      key: const Key('settings-shared-pc-policy-card'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const Key('settings-shared-pc-policy-toggle'),
            onTap: () => setState(() {
              _policyCardExpanded = !_policyCardExpanded;
              _policyCardToggledByUser = true;
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  LuxIcon(LuxGlyph.shield, size: 15, color: tokens.cobalt),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TText(
                      'Shared / Community PC Policy (Admin)',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: (isManaged ? tokens.emerald : tokens.textMuted)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: (isManaged ? tokens.emerald : tokens.textMuted)
                            .withValues(alpha: 0.4),
                        width: 0.75,
                      ),
                    ),
                    child: TText(
                      isManaged ? 'Active' : 'Not configured',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        color: isManaged ? tokens.emerald : tokens.textMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  LuxIcon(
                    _policyCardExpanded
                        ? LuxGlyph.chevronUp
                        : LuxGlyph.chevronDown,
                    key: const Key('settings-shared-pc-policy-chevron'),
                    size: 14,
                    color: tokens.textMuted,
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: visualTier.enablePageTransitions
              ? const Duration(milliseconds: 180)
              : Duration.zero,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: !_policyCardExpanded
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TText(
                        'Locks standard OS accounts to username & password entry and shares your current proxies & rules (without saved credentials) for all users on this computer.',
                        style:
                            TextStyle(fontSize: 11.5, color: tokens.textMuted),
                      ),
                      const SizedBox(height: 12),
                      segmentedTile<String>(
                        context: context,
                        title: 'Require fresh credentials',
                        subtitle:
                            'Overrides local user preference for when Lux clears credentials and asks again.',
                        value: _policyPromptCreds,
                        options: const ['off', 'login', 'always'],
                        label: (v) => switch (v) {
                          'login' => 'On login & restart',
                          'always' => 'On every app open',
                          _ => 'Off',
                        },
                        onChanged: (v) =>
                            setState(() => _policyPromptCreds = v),
                      ),
                      if (_policyPromptCreds != 'off')
                        switchTile(
                          title: 'Also prompt administrator accounts',
                          subtitle:
                              'Require admins to enter fresh credentials on login or app open too',
                          value: _policyPromptAdmins,
                          onChanged: _policyBusy
                              ? null
                              : (v) =>
                                  setState(() => _policyPromptAdmins = v),
                        ),
                      switchTile(
                        title:
                            'Restrict standard users (username & password only)',
                        subtitle:
                            'Hide Settings, Rules, Logs, Add/Delete Proxy, mode switcher, and updates for non-admin accounts.',
                        value: _policyRestrictStandardUsers,
                        onChanged: _policyBusy
                            ? null
                            : (v) => setState(
                                () => _policyRestrictStandardUsers = v),
                      ),
                      switchTile(
                        title: 'Clear saved credentials on logoff / user switch',
                        subtitle:
                            'Wipes stored HTTP/SOCKS5 credentials when a user signs out, switches accounts, or exits Lux.',
                        value: _policyClearCredsOnLogoff,
                        onChanged: _policyBusy
                            ? null
                            : (v) =>
                                setState(() => _policyClearCredsOnLogoff = v),
                      ),
                      switchTile(
                        title: 'Allow standard users to switch saved proxies',
                        subtitle:
                            'Let standard users pick among administrator-provided proxies.',
                        value: _policyAllowProxySwitching,
                        onChanged: _policyBusy
                            ? null
                            : (v) =>
                                setState(() => _policyAllowProxySwitching = v),
                      ),
                      switchTile(
                        title: 'Lock quit for standard users',
                        subtitle:
                            'Hide the Quit menu item and block exit requests from standard users.',
                        value: _policyLockQuit,
                        onChanged: _policyBusy
                            ? null
                            : (v) => setState(() => _policyLockQuit = v),
                      ),
                      switchTile(
                        title: 'Start Lux automatically for all users at login',
                        subtitle:
                            'Registers a machine-wide login entry (HKLM Run on Windows, LaunchAgent on macOS).',
                        value: _policyAllUsersAutostart,
                        onChanged: _policyBusy
                            ? null
                            : (v) =>
                                setState(() => _policyAllUsersAutostart = v),
                      ),
                      segmentedTile<String>(
                        context: context,
                        title: 'Default mode for new users',
                        subtitle:
                            'Initial proxy mode written into the shared seed configuration.',
                        value: _policyDefaultMode,
                        options: const ['mixed', 'system', 'tun'],
                        label: (v) => switch (v) {
                          'system' => 'System',
                          'tun' => 'TUN',
                          _ => 'Mixed',
                        },
                        onChanged: (v) =>
                            setState(() => _policyDefaultMode = v),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilledButton.icon(
                            key: const Key(
                                'settings-apply-machine-policy-button'),
                            onPressed:
                                _policyBusy ? null : _applySharedPcPolicy,
                            icon: _policyBusy
                                ? const SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.6,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.admin_panel_settings,
                                    size: 15),
                            label: const TText(
                              'Save Policy & Share Current Proxies/Rules for All Users (Admin)',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                          if (isManaged)
                            OutlinedButton.icon(
                              key: const Key(
                                  'settings-remove-machine-policy-button'),
                              onPressed:
                                  _policyBusy ? null : _removeSharedPcPolicy,
                              icon: const Icon(Icons.delete_outline, size: 15),
                              label: const TText(
                                'Disable & Remove Machine Policy (Admin)',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _windowsServiceTile(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final limited =
        context.select<AppStateModel, bool>((m) => m.windowsLimitedMode);
    final statusColor = limited ? tokens.amber : tokens.emerald;

    return ListTile(
      key: const Key('settings_windows_service_tile'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      title: Row(
        children: [
          TText(
            'Background Service',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(
              color: statusColor.withValues(alpha: 0.14),
              border: Border.all(
                  color: statusColor.withValues(alpha: 0.45), width: 0.75),
              borderRadius: BorderRadius.circular(5),
            ),
            child: TText(
              limited ? 'Limited' : 'Active',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w500,
                color: statusColor,
              ),
            ),
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: TText(
          limited
              ? 'Limited mode: browsers and standard desktop apps work normally, but Microsoft Store / UWP apps (such as iCloud and Microsoft Store) and Mixed / TUN modes require one-time admin setup.'
              : 'Active — Microsoft Store / UWP apps and Mixed / TUN modes are enabled with no repeat UAC prompts.',
          style: TextStyle(fontSize: 11, color: tokens.textMuted),
        ),
      ),
      trailing: limited
          ? FilledButton(
              key: const Key('settings_windows_service_enable_btn'),
              onPressed: _enablingWindowsService
                  ? null
                  : () async {
                      setState(() => _enablingWindowsService = true);
                      try {
                        final ok =
                            await widget.coreManager.enableWindowsService();
                        if (!mounted) return;
                        _notify(
                          tl(
                            this.context,
                            ok
                                ? 'Background service enabled. Full functionality is now active.'
                                : 'Admin setup cancelled. Continuing in limited System mode.',
                          ),
                          isError: !ok,
                        );
                        if (ok) await _load();
                      } catch (e) {
                        if (!mounted) return;
                        _notify('$e', isError: true);
                      } finally {
                        if (mounted) {
                          setState(() => _enablingWindowsService = false);
                        }
                      }
                    },
              style: FilledButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                minimumSize: const Size(0, 29),
                textStyle: const TextStyle(fontSize: 11.5),
              ),
              child: _enablingWindowsService
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const TText('Enable now'),
            )
          : LuxIcon(LuxGlyph.check, size: 16, color: tokens.emerald),
    );
  }

  Widget _osCompatTile(BuildContext context, OsCompatInfo compat) {
    final tokens = LuxTokens.of(context);
    final lang =
        context.select<AppStateModel, String>((m) => m.locale.languageCode);
    final isAutoFallback = compat.autoAdaptedMode.isNotEmpty;
    final accent = isAutoFallback ? tokens.amber : tokens.cobalt;
    final reasons = compat.adaptationReasons;

    return ListTile(
      key: const Key('settings_os_compat_tile'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      title: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TText(
            'Compatibility Mode',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: tokens.textPrimary,
            ),
          ),
          if (compat.osName.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                border: Border.all(
                    color: accent.withValues(alpha: 0.45), width: 0.75),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                compat.osName,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                  color: accent,
                ),
              ),
            ),
          if (isAutoFallback)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: tokens.amber.withValues(alpha: 0.14),
                border: Border.all(
                    color: tokens.amber.withValues(alpha: 0.45), width: 0.75),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                '${TranslationCache.translate('Auto-adapted', lang)}: ${compat.autoAdaptedMode}',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                  color: tokens.amber,
                ),
              ),
            ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 5),
        child: reasons.isNotEmpty
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < reasons.length; i++)
                    Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : 2.5),
                      child: Text(
                        '• ${reasons[i]}',
                        style: TextStyle(
                          fontSize: 11,
                          color: tokens.textMuted,
                        ),
                      ),
                    ),
                ],
              )
            : Text(
                formatOsCompatSummary(compat, lang),
                style: TextStyle(fontSize: 11, color: tokens.textMuted),
              ),
      ),
      trailing: Icon(
        isAutoFallback ? Icons.tune_rounded : Icons.info_outline_rounded,
        size: 16,
        color: accent,
      ),
    );
  }

  Widget _bypassCidrsTile(BuildContext context, Setting s) {
    final tokens = LuxTokens.of(context);
    final cidrs = s.bypassCidrs;
    final saving = _isSaving;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        TText(
                          'Bypass CIDRs',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w400,
                            color: tokens.textPrimary,
                          ),
                        ),
                        if (cidrs.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: tokens.subtlePillBg,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                  color: tokens.hairline, width: 0.75),
                            ),
                            child: Text(
                              '${cidrs.length}',
                              style: luxMonoStyle(
                                fontSize: 10,
                                color: tokens.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    TText(
                      'Subnets routed outside the TUN tunnel (DIRECT). Proxy IPs are auto-bypassed.',
                      style: TextStyle(fontSize: 11, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton(
                onPressed: saving ? null : () => _showAddBypassCidrDialog(s),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.textPrimary,
                  side: BorderSide(color: tokens.hairlineStrong, width: 0.75),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 29),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(7)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    LuxIcon(LuxGlyph.plus,
                        size: 12, color: tokens.textSecondary),
                    const SizedBox(width: 5),
                    const TText('Add Subnet', style: TextStyle(fontSize: 11.5)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (cidrs.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: tokens.subtlePillBg,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: tokens.hairline, width: 0.75),
              ),
              child: Row(
                children: [
                  LuxIcon(LuxGlyph.alertCircle,
                      size: 13, color: tokens.textMuted),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TText(
                      'No custom bypass CIDRs configured. Upstream proxies and DIRECT rules are automatically excluded.',
                      style: TextStyle(fontSize: 11, color: tokens.textMuted),
                    ),
                  ),
                ],
              ),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: cidrs.map((cidr) {
                return Container(
                  padding: const EdgeInsets.fromLTRB(8, 3, 4, 3),
                  decoration: BoxDecoration(
                    color: tokens.subtlePillBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: tokens.hairline, width: 0.75),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        cidr,
                        style: luxMonoStyle(
                            fontSize: 11, color: tokens.textPrimary),
                      ),
                      const SizedBox(width: 4),
                      InkWell(
                        borderRadius: BorderRadius.circular(4),
                        onTap: saving
                            ? null
                            : () {
                                final updated = List<String>.from(cidrs)
                                  ..remove(cidr);
                                _save(s.copyWith(bypassCidrs: updated));
                              },
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: LuxIcon(LuxGlyph.close,
                              size: 11, color: tokens.textMuted),
                        ),
                      ),
                    ],
                  ),
                );
              }).toList(),
            ),
        ],
      ),
    );
  }

  Future<void> _showAddBypassCidrDialog(Setting s) async {
    final ctrl = TextEditingController();
    String? errorText;

    const presets = [
      '192.168.0.0/16',
      '10.0.0.0/8',
      '172.16.0.0/12',
      '100.64.0.0/10'
    ];

    final added = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Row(
            children: [
              LuxIcon(LuxGlyph.route, size: 18),
              SizedBox(width: 8),
              TText('Add Bypass CIDR'),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const TText(
                  'Enter an IPv4 CIDR subnet (e.g. 192.168.0.0/16) or single IP address to exclude from the TUN interface:',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  style: luxMonoStyle(fontSize: 12.5),
                  decoration: InputDecoration(
                    hintText: 'e.g. 192.168.1.0/24 or 10.0.0.1',
                    errorText: errorText,
                    border: const OutlineInputBorder(),
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    isDense: true,
                  ),
                  onSubmitted: (_) {
                    final val = ctrl.text.trim();
                    final validated = _validateAndNormalizeCidr(val);
                    if (validated == null) {
                      setDialogState(
                          () => errorText = 'Invalid IPv4 CIDR or IP address');
                    } else if (s.bypassCidrs.contains(validated)) {
                      setDialogState(() => errorText = 'CIDR already added');
                    } else {
                      Navigator.pop(ctx, validated);
                    }
                  },
                ),
                const SizedBox(height: 12),
                const TText('Presets:',
                    style: TextStyle(fontSize: 11, color: Colors.grey)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: presets.map((p) {
                    final already = s.bypassCidrs.contains(p);
                    return ActionChip(
                      label: Text(p, style: luxMonoStyle(fontSize: 10.5)),
                      padding: EdgeInsets.zero,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      onPressed: already
                          ? null
                          : () {
                              ctrl.text = p;
                              setDialogState(() => errorText = null);
                            },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const TText('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final val = ctrl.text.trim();
                final validated = _validateAndNormalizeCidr(val);
                if (validated == null) {
                  setDialogState(
                      () => errorText = 'Invalid IPv4 CIDR or IP address');
                } else if (s.bypassCidrs.contains(validated)) {
                  setDialogState(() => errorText = 'CIDR already added');
                } else {
                  Navigator.pop(ctx, validated);
                }
              },
              child: const TText('Add'),
            ),
          ],
        ),
      ),
    );

    if (added != null && added.isNotEmpty) {
      final updated = List<String>.from(s.bypassCidrs)..add(added);
      await _save(s.copyWith(bypassCidrs: updated));
      _notify('Added bypass CIDR: $added');
    }
  }

  String? _validateAndNormalizeCidr(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;

    final parts = text.split('/');
    if (parts.length > 2) return null;

    final ip = parts[0];
    final ipRegex = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');
    final match = ipRegex.firstMatch(ip);
    if (match == null) return null;

    for (var i = 1; i <= 4; i++) {
      final octet = int.tryParse(match.group(i)!);
      if (octet == null || octet < 0 || octet > 255) return null;
    }

    if (parts.length == 2) {
      final prefix = int.tryParse(parts[1]);
      if (prefix == null || prefix < 0 || prefix > 32) return null;
      return '$ip/$prefix';
    }

    return '$ip/32';
  }

  Widget _languageTile(BuildContext context) {
    final options = ['system', 'en', ...TranslationCache.availableLanguages];
    final current = options.contains(_languagePref) ? _languagePref : 'system';
    return dropdownTile<String>(
      title: 'Language',
      value: current,
      options: options,
      label: (v) {
        switch (v) {
          case 'system':
            return 'System';
          case 'en':
            return 'English';
          case 'pt':
            return 'Português';
          case 'es':
            return 'Español';
          case 'it':
            return 'Italiano';
          case 'fil':
            return 'Filipino';
          case 'zh':
            return '中文';
          default:
            return v;
        }
      },
      subtitle: 'Untranslated text stays in English',
      onChanged: (v) async {
        await setLocale(v);
        if (!mounted) return;
        setState(() => _languagePref = v);
        // ignore: use_build_context_synchronously
        Provider.of<AppStateModel>(context, listen: false)
            .updateLocale(convertLocale(v));
      },
    );
  }

  Future<void> _refreshMitmTelemetry() async {
    try {
      final tel = await widget.coreManager.getMitmTelemetry();
      if (mounted) setState(() => _mitmTelemetry = tel);
    } catch (_) {}
  }

  Future<void> _runMitmAction(
    Future<MitmStatus> Function() action, {
    String? successMessage,
  }) async {
    if (_mitmBusy) return;
    setState(() => _mitmBusy = true);
    try {
      final st = await action();
      if (!mounted) return;
      setState(() => _mitmStatus = st);
      if (_showAutoSplices) {
        unawaited(_refreshMitmTelemetry());
      }
      if (successMessage != null) {
        _notify(tl(context, successMessage));
      }
    } catch (e) {
      if (!mounted) return;
      _notify('${tl(context, 'HTTPS Inspection error')}: $e', isError: true);
    } finally {
      if (mounted) setState(() => _mitmBusy = false);
    }
  }

  Widget _mitmSectionTile(BuildContext context) {
    final tokens = LuxTokens.of(context);
    final st = _mitmStatus ?? const MitmStatus();
    final busy = _mitmBusy;

    final statusColor = st.active
        ? tokens.emerald
        : st.enabled && !st.caTrusted
            ? tokens.amber
            : tokens.textMuted;
    final statusLabel = st.active
        ? tl(context, 'Active')
        : st.enabled && !st.caTrusted
            ? tl(context, 'CA Not Trusted')
            : tl(context, 'Off');

    final shortFp = st.caFingerprint.length > 23
        ? '${st.caFingerprint.substring(0, 23)}…'
        : st.caFingerprint;

    return Padding(
      key: const Key('settings-mitm-section'),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        TText(
                          'HTTPS Inspection (MITM)',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: tokens.textPrimary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6.5, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(
                              color: statusColor.withValues(alpha: 0.4),
                              width: 0.75,
                            ),
                          ),
                          child: Text(
                            statusLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: statusColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    TText(
                      'Opt-in local TLS inspection for full-URL rules (URL-PREFIX, URL-KEYWORD, URL-REGEX). Uses a unique per-device CA.',
                      style: TextStyle(fontSize: 11, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Switch(
                key: const Key('settings-mitm-enable-switch'),
                value: st.enabled,
                onChanged: busy
                    ? null
                    : (v) async {
                        await _runMitmAction(
                          () => widget.coreManager.updateMitmConfig(enabled: v),
                          successMessage: v
                              ? (st.caTrusted
                                  ? 'HTTPS Inspection enabled'
                                  : 'HTTPS Inspection enabled — install the Lux CA to activate')
                              : 'HTTPS Inspection disabled',
                        );
                      },
              ),
            ],
          ),
          const SizedBox(height: 10),
          // Per-device Root CA trust bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: tokens.subtlePillBg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: tokens.hairline, width: 0.75),
            ),
            child: Row(
              children: [
                LuxIcon(
                  st.caTrusted ? LuxGlyph.shield : LuxGlyph.shieldAlert,
                  size: 14,
                  color: st.caTrusted ? tokens.emerald : tokens.amber,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        st.caTrusted
                            ? tl(context, 'Local MITM CA trusted by system')
                            : st.caExists
                                ? tl(context, 'Local MITM CA not installed in system store')
                                : tl(context, 'Local MITM CA not generated yet'),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: tokens.textPrimary,
                        ),
                      ),
                      if (shortFp.isNotEmpty)
                        Text(
                          'SHA-256: $shortFp${st.caNotAfter.isNotEmpty ? ' · exp ${st.caNotAfter}' : ''}',
                          style: luxMonoStyle(
                            fontSize: 10,
                            color: tokens.textMuted,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (busy)
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: tokens.cobalt,
                    ),
                  )
                else ...[
                  if (!st.caTrusted)
                    FilledButton(
                      key: const Key('settings-mitm-install-ca-btn'),
                      onPressed: () => _runMitmAction(
                        () => widget.coreManager.installMitmCA(),
                        successMessage: 'Local MITM CA installed and trusted',
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.cobalt,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(7)),
                      ),
                      child: const TText('Install CA',
                          style: TextStyle(
                              fontSize: 11, fontWeight: FontWeight.w500)),
                    )
                  else
                    OutlinedButton(
                      key: const Key('settings-mitm-uninstall-ca-btn'),
                      onPressed: () => _runMitmAction(
                        () => widget.coreManager.uninstallMitmCA(),
                        successMessage: 'Local MITM CA removed from system store',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: tokens.danger,
                        side: BorderSide(
                            color: tokens.danger.withValues(alpha: 0.4),
                            width: 0.75),
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(7)),
                      ),
                      child: const TText('Uninstall CA',
                          style: TextStyle(fontSize: 11)),
                    ),
                  if (st.caExists) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: tl(context, 'Regenerate a new random per-device CA'),
                      child: OutlinedButton(
                        key: const Key('settings-mitm-regen-ca-btn'),
                        onPressed: () => _runMitmAction(
                          () => widget.coreManager
                              .regenerateMitmCA(reinstall: false),
                          successMessage:
                              'New MITM CA generated — click Install CA to trust it',
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: tokens.textSecondary,
                          side: BorderSide(color: tokens.hairlineStrong, width: 0.75),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(7)),
                        ),
                        child: const TText('Regenerate',
                            style: TextStyle(fontSize: 11)),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          // Scope selector: Targeted vs Broad
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TText(
                      'Inspection Scope',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w400,
                        color: tokens.textPrimary,
                      ),
                    ),
                    Text(
                      st.scope == 'broad'
                          ? tl(context,
                              'Inspect all HTTPS except banking, OS auth, and bypass list.')
                          : '${tl(context, 'Targeted: decrypt only hosts in your URL rules')} (${st.targetedHosts.length})',
                      style: TextStyle(fontSize: 10.5, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: tokens.subtlePillBg,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: tokens.hairline, width: 0.75),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final sc in const ['targeted', 'broad'])
                      InkWell(
                        key: Key('settings-mitm-scope-$sc'),
                        borderRadius: BorderRadius.circular(5),
                        onTap: busy || st.scope == sc
                            ? null
                            : () => _runMitmAction(
                                  () => widget.coreManager
                                      .updateMitmConfig(scope: sc),
                                ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 9, vertical: 4),
                          decoration: BoxDecoration(
                            color: st.scope == sc
                                ? tokens.cardBg
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color: st.scope == sc
                                  ? tokens.hairlineStrong
                                  : Colors.transparent,
                              width: 0.75,
                            ),
                          ),
                          child: TText(
                            sc == 'targeted' ? 'Targeted' : 'Broad',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: st.scope == sc
                                  ? FontWeight.w500
                                  : FontWeight.w400,
                              color: st.scope == sc
                                  ? tokens.textPrimary
                                  : tokens.textSecondary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (st.hasUnanchoredRules && st.scope == 'targeted')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                tl(context,
                    'Some URL rules have no host prefix (e.g. /tracking). Switch to Broad scope or include a host so Targeted mode can decrypt them.'),
                style: TextStyle(fontSize: 10.5, color: tokens.amber),
              ),
            ),
          const SizedBox(height: 6),
          // Auto-splice + query redaction toggles
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TText(
                      'Auto-Splice incompatible apps',
                      style: TextStyle(fontSize: 12, color: tokens.textPrimary),
                    ),
                    TText(
                      'Automatically splices cert-pinned apps per app & host (protects REJECT rules).',
                      style: TextStyle(fontSize: 10.5, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              Switch(
                value: st.autoSplice,
                onChanged: busy
                    ? null
                    : (v) => _runMitmAction(
                          () => widget.coreManager
                              .updateMitmConfig(autoSplice: v),
                        ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TText(
                      'Redact URL queries in logs',
                      style: TextStyle(fontSize: 12, color: tokens.textPrimary),
                    ),
                    TText(
                      'Masks ?query=… in logs to keep tokens and search terms private.',
                      style: TextStyle(fontSize: 10.5, color: tokens.textMuted),
                    ),
                  ],
                ),
              ),
              Switch(
                value: st.redactUrlQuery,
                onChanged: busy
                    ? null
                    : (v) => _runMitmAction(
                          () => widget.coreManager
                              .updateMitmConfig(redactUrlQuery: v),
                        ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // Live Auto-Spliced & Incompatible Apps drawer
          InkWell(
            key: const Key('settings-mitm-autosplice-toggle'),
            borderRadius: BorderRadius.circular(7),
            onTap: () {
              final next = !_showAutoSplices;
              setState(() => _showAutoSplices = next);
              if (next) _refreshMitmTelemetry();
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  LuxIcon(
                    _showAutoSplices
                        ? LuxGlyph.chevronDown
                        : LuxGlyph.chevronRight,
                    size: 12,
                    color: tokens.textMuted,
                  ),
                  const SizedBox(width: 6),
                  TText(
                    'Auto-Spliced & Incompatible Apps',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: tokens.textSecondary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: (st.activeAutoSpliceCount > 0
                              ? tokens.amber
                              : tokens.textMuted)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      '${st.activeAutoSpliceCount}',
                      style: luxMonoStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: st.activeAutoSpliceCount > 0
                            ? tokens.amber
                            : tokens.textMuted,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (_showAutoSplices &&
                      (_mitmTelemetry?.activeAutoSplices.isNotEmpty ?? false))
                    TextButton(
                      onPressed: () async {
                        await widget.coreManager.clearMitmTelemetry();
                        await _refreshMitmTelemetry();
                        final updated = await widget.coreManager.getMitmStatus();
                        if (mounted) setState(() => _mitmStatus = updated);
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 24),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const TText('Clear all',
                          style: TextStyle(fontSize: 11)),
                    ),
                ],
              ),
            ),
          ),
          if (_showAutoSplices) _mitmTelemetryList(tokens),
        ],
      ),
    );
  }

  Widget _mitmTelemetryList(LuxTokens tokens) {
    final items = _mitmTelemetry?.activeAutoSplices ?? const [];
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 4, 2),
        child: TText(
          'No apps currently auto-spliced. Incompatible or certificate-pinned apps appear here automatically.',
          style: TextStyle(fontSize: 10.5, color: tokens.textMuted),
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        color: tokens.subtlePillBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tokens.hairline, width: 0.75),
      ),
      child: Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Container(height: 0.75, color: tokens.hairline),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${items[i].process.isNotEmpty ? '${items[i].process} · ' : ''}${items[i].host}',
                          style: luxMonoStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: tokens.textPrimary,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          '${items[i].fails} fails · ${items[i].spliceHits} spliced · ${(items[i].ttlRemainingSeconds / 60).ceil()}m left',
                          style: luxMonoStyle(
                              fontSize: 10, color: tokens.textMuted),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      await widget.coreManager
                          .clearMitmTelemetry(host: items[i].host);
                      await _refreshMitmTelemetry();
                      final updated = await widget.coreManager.getMitmStatus();
                      if (mounted) setState(() => _mitmStatus = updated);
                    },
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 24),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const TText('Clear', style: TextStyle(fontSize: 10.5)),
                  ),
                  TextButton(
                    onPressed: () => _runMitmAction(
                      () => widget.coreManager
                          .updateMitmBypass(items[i].host, action: 'add'),
                      successMessage: 'Added to MITM permanent bypass',
                    ),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 24),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child:
                        const TText('Bypass', style: TextStyle(fontSize: 10.5)),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _themeTile(BuildContext context) {
    final mode = context.select<AppStateModel, ThemeMode>((m) => m.theme);
    return segmentedTile<ThemeMode>(
      context: context,
      title: 'Theme',
      subtitle: 'Porcelain Light, Obsidian Dark, or follow system',
      value: mode,
      options: const [ThemeMode.light, ThemeMode.dark, ThemeMode.system],
      label: (m) => switch (m) {
        ThemeMode.light => 'Light',
        ThemeMode.dark => 'Dark',
        ThemeMode.system => 'System',
      },
      onChanged: (v) async {
        await writeTheme(v);
        if (!mounted) return;
        // ignore: use_build_context_synchronously
        Provider.of<AppStateModel>(context, listen: false).updateTheme(v);
      },
    );
  }

  Future<void> _sendOptInDiagnostics() async {
    try {
      final mgr = widget.coreManager;
      final connected = await mgr.getIsStarted().catchError((_) => false);
      final elevated = await mgr.isCoreAdmin().catchError((_) => false);
      String modeStr = 'unknown';
      bool? appId;
      bool? findProc;
      bool? luxToken;
      try {
        final s = await mgr.getSetting();
        final idStatus = mgr.lastAppIdentityStatus;
        appId = idStatus?.enabled ?? s.sendAppIdentity;
        findProc = idStatus?.findTcpProcess ??
            ((s.shouldFindProcess ?? false) || s.sendAppIdentity);
        luxToken = idStatus?.luxTokenLoaded ?? false;
        telem.setTelemetryProxyPort(s.localServerPort);
        modeStr = s.mode == ProxyMode.tun
            ? 'tun'
            : s.mode == ProxyMode.system
                ? 'system'
                : 'mixed';
      } catch (_) {}
      String proxyKind = 'none';
      try {
        final list = await mgr.getProxyList();
        final sel = list.proxies.where((p) => p.id == list.id).firstOrNull;
        if (sel != null) {
          final hasPac = (sel.pacUrl ?? '').trim().isNotEmpty;
          final hasServer = (sel.server ?? '').trim().isNotEmpty;
          proxyKind = hasPac
              ? (hasServer ? 'pac+server' : 'pac-only')
              : (hasServer ? 'fixed-${sel.type}' : sel.type);
        }
      } catch (_) {}

      telem.telemetryOp(
        'diagnostic-snapshot',
        'opt-in connected=$connected mode=$modeStr elevated=$elevated proxyKind=$proxyKind'
            '${appId != null ? " appId=$appId findProc=$findProc luxToken=$luxToken" : ""}',
        extra: {
          'connected': connected,
          'mode': modeStr,
          'elevated': elevated,
          'proxyKind': proxyKind,
          if (appId != null) 'appId': appId,
          if (findProc != null) 'findProc': findProc,
          if (luxToken != null) 'luxToken': luxToken,
          if (Platform.isWindows)
            'limited': mgr.appState.windowsLimitedMode,
        },
      );

      final dir = await getHomeDir();
      await telem.forwardBlackboxIncidents(
        dir,
        readWatermark: readLastBlackboxTelemetryAt,
        writeWatermark: writeLastBlackboxTelemetryAt,
        initialLookback: const Duration(hours: 6),
      );
      await telem.forwardRecentDiagnosticLogs(dir);
      await telem.flushTelemetry();
    } catch (_) {}
  }

  Widget _telemetryTile(BuildContext context) {
    final tokens = LuxTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        segmentedTile<telem.TelemetryLevel>(
          context: context,
          title: 'Anonymous usage data',
          subtitle: telem.telemetryLevelDescription(_telemetryLevel),
          value: _telemetryLevel,
          options: const [
            telem.TelemetryLevel.off,
            telem.TelemetryLevel.ops,
            telem.TelemetryLevel.full,
          ],
          label: (l) => switch (l) {
            telem.TelemetryLevel.off => 'Off',
            telem.TelemetryLevel.ops => 'Basic',
            telem.TelemetryLevel.full => 'Full',
          },
          onChanged: (v) async {
            final prev = _telemetryLevel;
            await writeTelemetryLevel(telem.telemetryLevelToString(v));
            final uuid = v == telem.TelemetryLevel.off
                ? _telemetryUuid
                : await readOrCreateTelemetryUuid();
            await telem.setTelemetryLevel(v, uuid: uuid);
            if (mounted) {
              setState(() {
                _telemetryLevel = v;
                _telemetryUuid = uuid;
              });
            }
            if (v != telem.TelemetryLevel.off && v != prev) {
              unawaited(_sendOptInDiagnostics());
            }
          },
        ),
        if (!telem.telemetryConfigured)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: TText(
              'No reporting endpoint is configured in this build, so nothing is '
              'sent regardless of this setting.',
              style: TextStyle(fontSize: 11, color: tokens.amber),
            ),
          )
        else if (_telemetryLevel != telem.TelemetryLevel.off)
          ValueListenableBuilder<telem.TelemetryStats>(
            valueListenable: telem.telemetryStatsNotifier,
            builder: (ctx, stats, _) {
              final hasError =
                  stats.lastError != null && stats.lastError!.isNotEmpty;
              final dotColor = hasError
                  ? tokens.danger
                  : stats.sentCount > 0
                      ? tokens.emerald
                      : tokens.cobalt;
              final activeLabel = tl(ctx, 'Active');
              final statusLine = hasError
                  ? '${tl(ctx, 'Last send failed')}: ${stats.lastError}'
                  : stats.sentCount > 0
                      ? '$activeLabel · ${stats.sentCount} ${tl(ctx, 'sent')}'
                          '${stats.lastRoute != null ? ' ${tl(ctx, 'via')} ${stats.lastRoute}' : ''}'
                          '${stats.lastFlushAt != null ? ' · ${_formatTelemetryAgo(ctx, stats.lastFlushAt!)}' : ''}'
                      : stats.bufferedCount > 0
                          ? '$activeLabel · ${stats.bufferedCount} ${tl(ctx, 'queued')}'
                          : '$activeLabel · ${tl(ctx, 'waiting for events')}';
              return Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                child: Row(
                  children: [
                    Container(
                      width: 6.5,
                      height: 6.5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: dotColor,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        statusLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: luxMonoStyle(
                          fontSize: 10.5,
                          color: hasError ? tokens.danger : tokens.textMuted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      height: 26,
                      child: OutlinedButton(
                        key: const Key('settings-telemetry-test-button'),
                        onPressed: _sendingTelemetryTest
                            ? null
                            : _runTelemetryTest,
                        style: OutlinedButton.styleFrom(
                          backgroundColor: tokens.subtlePillBg,
                          foregroundColor: tokens.textPrimary,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          minimumSize: const Size(0, 26),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          side: BorderSide(color: tokens.hairline, width: 0.75),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: _sendingTelemetryTest
                            ? SizedBox(
                                width: 11,
                                height: 11,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.5,
                                  color: tokens.cobalt,
                                ),
                              )
                            : const TText(
                                'Send test',
                                style: TextStyle(fontSize: 11),
                              ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  String _formatTelemetryAgo(BuildContext ctx, DateTime at) {
    final diff = DateTime.now().difference(at);
    if (diff.inSeconds < 15) return tl(ctx, 'just now');
    if (diff.inMinutes < 1) return '${diff.inSeconds}s';
    if (diff.inHours < 1) return '${diff.inMinutes}m';
    return '${diff.inHours}h';
  }

  Future<void> _runTelemetryTest() async {
    setState(() => _sendingTelemetryTest = true);
    try {
      final res = await telem.sendTestTelemetry();
      if (!mounted) return;
      if (res.ok) {
        _notify(
          '${tl(context, 'Telemetry OK')} · ${tl(context, 'sent')} ${tl(context, 'via')} ${res.route} (HTTP ${res.statusCode ?? 200})',
        );
      } else {
        _notify(
          '${tl(context, 'Telemetry failed')}: ${res.error ?? "HTTP ${res.statusCode}"}',
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _sendingTelemetryTest = false);
    }
  }

  Widget _appcastTile(BuildContext context) {
    return FutureBuilder<String?>(
      future: readCustomAppcastUrl(),
      builder: (ctx, snap) => textFieldTile(
        title: 'Update Server',
        value: snap.data ?? '',
        hint: 'leave empty for the default',
        subtitle: 'Appcast URL describing the newest build',
        onChanged: (v) async {
          final savedMsg = tl(context, 'Update server saved');
          await writeCustomAppcastUrl(v.trim().isEmpty ? null : v.trim());
          if (!mounted) return;
          _notify(savedMsg);
          setState(() {});
        },
      ),
    );
  }

  Future<void> _runUpdateCheck() async {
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
        _notify(upToDateMsg);
      } else {
        await writePendingUpdateVersion(info.latestVersion);
        if (!mounted) return;
        setState(() => _pendingUpdateVersion = info.latestVersion);
        await showUpdateConfirmDialog(context, info);
      }
    } catch (e) {
      _notify('Update check failed: $e', isError: true);
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  // ── Quick Recovery actions ─────────────────────────────────────────────────

  Future<void> _runFlushDns() async {
    final okMsg = tl(context, 'DNS cache flushed');
    final errPrefix = tl(context, 'DNS cache flush failed');
    setState(() => _flushingDns = true);
    try {
      final res = await widget.coreManager.flushDns();
      if (!mounted) return;
      _notify(
        res.ok ? okMsg : '$errPrefix: ${res.summary}',
        isError: !res.ok,
      );
    } catch (e) {
      if (!mounted) return;
      _notify('$errPrefix: $e', isError: true);
    } finally {
      if (mounted) setState(() => _flushingDns = false);
    }
  }

  Future<void> _runResetStuckProxyAndDns({bool skipConfirm = false}) async {
    final appStateModel = Provider.of<AppStateModel>(context, listen: false);
    final isStarted =
        appStateModel.isStarted || widget.coreManager.appState.isStarted;
    final okMsg = tl(context, 'System proxy and DNS restored');
    final warnPrefix = tl(context, 'Proxy reset warning');

    if (!skipConfirm && isStarted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const TText('Reset Stuck Proxy & DNS?'),
          content: const TText('Disconnect Lux and restore direct internet?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const TText('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const TText('Reset'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() => _resettingProxy = true);
    try {
      final res = await widget.coreManager.resetStuckProxyAndDns();
      if (res.stoppedProxy || isStarted) {
        appStateModel.updateIsStarted(false);
        widget.coreManager.appState.updateIsStarted(false);
      }
      if (!mounted) return;
      _notify(
        res.ok ? okMsg : '$warnPrefix: ${res.summary}',
        isError: !res.ok,
      );
    } catch (e) {
      if (!mounted) return;
      _notify('$warnPrefix: $e', isError: true);
    } finally {
      if (mounted) setState(() => _resettingProxy = false);
    }
  }

  Future<void> _runCloseStuckConnections() async {
    final okMsg = tl(context, 'Closed active connections');
    final errPrefix = tl(context, 'Could not close connections');
    setState(() => _closingConnections = true);
    try {
      await widget.coreManager.closeAllConnections();
      if (!mounted) return;
      _notify(okMsg);
    } catch (e) {
      if (!mounted) return;
      _notify('$errPrefix: $e', isError: true);
    } finally {
      if (mounted) setState(() => _closingConnections = false);
    }
  }

  Future<void> _runRepairAppCertificates() async {
    final appStateModel = Provider.of<AppStateModel>(context, listen: false);
    final isStarted =
        appStateModel.isStarted || widget.coreManager.appState.isStarted;
    final okMsg = tl(
      context,
      'App certificates repaired — restart VS Code, Node, or Electron apps if already open',
    );
    final errPrefix = tl(context, 'Certificate repair incomplete');

    setState(() => _repairingCerts = true);
    try {
      final res =
          await widget.coreManager.repairAppCertificates(isStarted: isStarted);
      if (!mounted) return;
      if (res.ok) {
        _notify(okMsg);
      } else {
        final missing = res.missingVars.isEmpty
            ? 'proxy_ca_bundle.pem'
            : res.missingVars.join(', ');
        _notify('$errPrefix: $missing', isError: true);
      }
    } catch (e) {
      if (!mounted) return;
      _notify('$errPrefix: $e', isError: true);
    } finally {
      if (mounted) setState(() => _repairingCerts = false);
    }
  }

  // ── Layout ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    if (_setting == null) {
      if (_isReconnecting) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 30,
                  height: 30,
                  child: CircularProgressIndicator(
                      strokeWidth: 2.2, color: tokens.cobalt),
                ),
                const SizedBox(height: 18),
                TText(
                  'Reconnecting to Lux core...',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: tokens.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                TText(
                  'The core process is starting up or reconnecting.',
                  style: TextStyle(fontSize: 12.5, color: tokens.textMuted),
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton(
                      onPressed: _load,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          LuxIcon(LuxGlyph.refresh,
                              size: 13.5, color: tokens.textPrimary),
                          const SizedBox(width: 6),
                          const TText('Retry'),
                        ],
                      ),
                    ),
                    OutlinedButton(
                      key: const Key('recovery-offline-reset-proxy'),
                      onPressed: _resettingProxy
                          ? null
                          : () => _runResetStuckProxyAndDns(skipConfirm: true),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_resettingProxy)
                            SizedBox(
                              width: 13.5,
                              height: 13.5,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.8,
                                color: tokens.cobalt,
                              ),
                            )
                          else
                            LuxIcon(LuxGlyph.globe,
                                size: 13.5, color: tokens.textPrimary),
                          const SizedBox(width: 6),
                          const TText('Reset Proxy & DNS'),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    final searching = _query.isNotEmpty;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        SingleActivator(
          LogicalKeyboardKey.keyF,
          meta: Platform.isMacOS,
          control: !Platform.isMacOS,
        ): _focusSearch,
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_query.isNotEmpty) {
            _searchCtrl.clear();
          } else {
            _searchFocusNode.unfocus();
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: Column(
          children: [
            if (_isReconnecting)
              Container(
                color: tokens.amber.withValues(alpha: 0.14),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                          strokeWidth: 1.8, color: tokens.amber),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: TText(
                        'Reconnecting to Lux core...',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                    TextButton(
                      onPressed: _load,
                      child: const TText('Retry'),
                    ),
                  ],
                ),
              ),
            _topFilterBar(tokens),
            Container(height: 0.75, color: tokens.hairline),
            Expanded(
              child:
                  searching ? _searchResults(tokens) : _groupedSettingsList(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topFilterBar(LuxTokens tokens) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: TextField(
                    key: const Key('settings-search-field'),
                    controller: _searchCtrl,
                    focusNode: _searchFocusNode,
                    textAlignVertical: TextAlignVertical.center,
                    style: TextStyle(fontSize: 12, color: tokens.textPrimary),
                    decoration: InputDecoration(
                      hintText: tl(context, 'Search settings'),
                      hintStyle:
                          TextStyle(fontSize: 12, color: tokens.textMuted),
                      prefixIcon: Center(
                        child: LuxIcon(
                          LuxGlyph.search,
                          key: const Key('settings-search-icon'),
                          size: 13.5,
                          color: tokens.textMuted,
                        ),
                      ),
                      prefixIconConstraints:
                          const BoxConstraints.tightFor(width: 32, height: 32),
                      suffixIconConstraints:
                          const BoxConstraints.tightFor(width: 30, height: 32),
                      isDense: true,
                      filled: true,
                      fillColor: tokens.cardBg,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 0),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide:
                            BorderSide(color: tokens.hairline, width: 0.75),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide:
                            BorderSide(color: tokens.cobalt, width: 1.0),
                      ),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                  width: 30, height: 32),
                              icon: LuxIcon(LuxGlyph.close,
                                  size: 12, color: tokens.textMuted),
                              onPressed: () => _searchCtrl.clear(),
                            ),
                    ),
                  ),
                ),
              ),
              if (_isSaving)
                Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: tokens.cobalt,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          // Horizontal category filter pills — replaces the cramped 2nd sidebar.
          Builder(builder: (ctx) {
            final adv = ctx.select<AppStateModel, bool>((m) => m.advancedMode);
            final visualTier = ctx.select<AppStateModel, VisualEffectsTier>(
              (m) => m.visualTier,
            );
            final cats = _categoriesForMode(adv);
            return LuxHorizontalWheelScroll(
              controller: _filterScrollCtrl,
              child: LuxScrollEdgeFade(
                axis: Axis.horizontal,
                startFade: 14,
                endFade: 24,
                child: SingleChildScrollView(
                  key: const Key('settings-filter-scroll'),
                  controller: _filterScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _filterPill(
                        tokens: tokens,
                        visualTier: visualTier,
                        id: 'all',
                        label: 'All',
                      ),
                      for (final c in cats) ...[
                        const SizedBox(width: 5),
                        _filterPill(
                          tokens: tokens,
                          visualTier: visualTier,
                          id: c.id,
                          label: c.label,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  static const _simpleCategoryIds = {
    'updates',
    'general',
    'network',
    'recovery',
    'privacy',
  };

  List<({String id, LuxGlyph glyph, String label})> _categoriesForMode(
      bool advancedMode) {
    if (advancedMode) return _categories;
    return _categories
        .where((c) => _simpleCategoryIds.contains(c.id))
        .toList();
  }

  Widget _filterPill({
    required LuxTokens tokens,
    required VisualEffectsTier visualTier,
    required String id,
    required String label,
  }) {
    final active = _selectedCategory == id && _query.isEmpty;
    final pillKey = _pillKeys.putIfAbsent(id, () => GlobalKey());

    return Material(
      key: pillKey,
      type: MaterialType.transparency,
      child: InkWell(
        key: Key('settings-filter-$id'),
        borderRadius: BorderRadius.circular(7),
        onTap: () {
          if (_query.isNotEmpty) _searchCtrl.clear();
          setState(() => _selectedCategory = id);
          _scrollSelectedPillIntoView(id);
        },
        child: AnimatedContainer(
          duration: visualTier.microAnimationDuration,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
          decoration: BoxDecoration(
            color: active
                ? tokens.cobalt.withValues(alpha: 0.14)
                : tokens.subtlePillBg,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active
                  ? tokens.cobalt.withValues(alpha: 0.45)
                  : tokens.hairline,
              width: 0.75,
            ),
          ),
          child: TText(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w500 : FontWeight.w400,
              color: active ? tokens.cobalt : tokens.textSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchResults(LuxTokens tokens) {
    final lang =
        context.select<AppStateModel, String>((m) => m.locale.languageCode);
    final adv = context.select<AppStateModel, bool>((m) => m.advancedMode);
    final osCompat =
        context.select<AppStateModel, OsCompatInfo?>((m) => m.osCompat);
    final isPolicyManaged =
        context.select<AppStateModel, bool>((m) => m.isPolicyManaged);
    final isRestricted =
        context.select<AppStateModel, bool>((m) => m.isRestrictedStandardUser);
    final cats = _categoriesForMode(adv);
    final sections = <Widget>[];
    for (final c in cats) {
      final hits = _rowsFor(
        c.id,
        advancedMode: adv,
        osCompat: osCompat,
        isPolicyManaged: isPolicyManaged,
        isRestrictedStandardUser: isRestricted,
      ).where((r) => r.matches(_query, languageCode: lang)).toList();
      if (hits.isEmpty) continue;
      sections.add(sectionHeader(context, c.label, glyph: c.glyph));
      sections.add(settingCard(
          context, hits.map((r) => r.build(context)).toList()));
    }

    if (sections.isEmpty) {
      return Center(
        child: Text(
          '${tl(context, 'No settings match')} "$_query"',
          style: TextStyle(fontSize: 12, color: tokens.textMuted),
        ),
      );
    }
    return LuxScrollEdgeFade(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
        children: sections,
      ),
    );
  }

  Widget _groupedSettingsList() {
    final adv = context.select<AppStateModel, bool>((m) => m.advancedMode);
    final osCompat =
        context.select<AppStateModel, OsCompatInfo?>((m) => m.osCompat);
    final isPolicyManaged =
        context.select<AppStateModel, bool>((m) => m.isPolicyManaged);
    final isRestricted =
        context.select<AppStateModel, bool>((m) => m.isRestrictedStandardUser);
    final cats = _categoriesForMode(adv);
    final selectedValid =
        _selectedCategory == 'all' || cats.any((c) => c.id == _selectedCategory);
    final effectiveSelected = selectedValid ? _selectedCategory : 'all';
    final visibleCats = effectiveSelected == 'all'
        ? cats
        : cats.where((c) => c.id == effectiveSelected).toList();

    return LuxScrollEdgeFade(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 28),
        children: [
          for (final c in visibleCats) ...[
            sectionHeader(context, c.label, glyph: c.glyph),
            settingCard(
              context,
              _rowsFor(
                c.id,
                advancedMode: adv,
                osCompat: osCompat,
                isPolicyManaged: isPolicyManaged,
                isRestrictedStandardUser: isRestricted,
              ).map((r) => r.build(context)).toList(),
            ),
          ],
          if (!adv) ...[
            const SizedBox(height: 16),
            settingCard(context, [
              actionTile(
                context: context,
                title: 'Need routing rules, DNS, logs, or backup proxies?',
                subtitle: 'Switch to Advanced mode for full power-user controls.',
                buttonLabel: 'Advanced',
                glyph: LuxGlyph.bolt,
                onPressed: () async {
                  await writeAdvancedMode(true);
                  if (!mounted) return;
                  Provider.of<AppStateModel>(context, listen: false)
                      .updateAdvancedMode(true);
                },
              ),
            ]),
          ],
        ],
      ),
    );
  }
}

String getModeLabel(ProxyMode m) {
  switch (m) {
    case ProxyMode.tun:
      return 'TUN';
    case ProxyMode.system:
      return 'System';
    case ProxyMode.mixed:
      return 'Mixed';
  }
}
