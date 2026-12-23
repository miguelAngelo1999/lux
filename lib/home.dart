import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/dashboard.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/tr.dart';
import 'package:lux/tray.dart';
import 'package:lux/util/app_log.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/telemetry.dart' as telem;
import 'package:lux/util/updater.dart'
    show checkForUpdate, showUpdateConfirmDialog, updateStateNotifier;
import 'package:flutter/services.dart';
import 'package:lux/util/process_manager.dart';
import 'package:lux/util/windows_service.dart';
import 'package:lux/widget/error/core_run_error_handler.dart';
import 'package:lux/widget/quick_edit_window.dart';
import 'package:lux/widget/proxy_edit_dialog.dart';
import 'package:lux/util/utils.dart';
import 'package:lux/widget/progress_indicator.dart';
import 'package:path/path.dart' as path;
import 'package:power_monitor/power_monitor.dart';
import 'package:provider/provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:window_manager/window_manager.dart';

import 'core/core_config.dart';
import 'core/policy_config.dart';
import 'util/cert_trust.dart';

/// Decides how Flutter's `AppLifecycleListener.onExitRequested` should behave.
///
/// On Windows, clicking the window's `X` button sends `WM_CLOSE`, which
/// Flutter's `WindowsLifecycleManager` dispatches to `onExitRequested` even when
/// `window_manager.setPreventClose(true)` is enabled. Calling `safeExit()` there
/// killed `lux_core.exe` (dropping active AnyDesk/TCP sessions) and caused the
/// watchdog to respawn the core 4 seconds later while the app hid to tray.
///
/// When [isWindows] is true, [explicitExitRequested] is false, and
/// [isPreventClose] returns true, this hides the window to the tray and returns
/// [AppExitResponse.cancel] without touching `lux_core` or stopping telemetry.
@visibleForTesting
Future<AppExitResponse> decideAppExitResponse({
  required bool isWindows,
  required bool isMacOS,
  required bool explicitExitRequested,
  required Future<bool> Function() isPreventClose,
  required Future<void> Function() hideToTray,
  required Future<void> Function() flushTelemetry,
  required Future<void> Function() safeExitCore,
}) async {
  if (isWindows && !explicitExitRequested) {
    bool preventClose = false;
    try {
      preventClose = await isPreventClose();
    } catch (_) {}
    if (preventClose) {
      appLog(
        'APP',
        'window close intercepted — hiding to tray without stopping lux_core',
      );
      try {
        await hideToTray();
      } catch (_) {}
      return AppExitResponse.cancel;
    }
  }

  await flushTelemetry();
  if (isMacOS || isWindows) {
    await safeExitCore();
  }
  return AppExitResponse.exit;
}

class Home extends StatefulWidget {
  final ClientMode clientMode;

  /// True when the OS launched Lux at login/restart. Threaded from main.dart
  /// so the shared/community-computer credentials prompt can distinguish an
  /// OS login launch from a user-initiated open. Defaults to false so existing
  /// callers and tests stay backwards-compatible.
  final bool isLaunchFromStartUp;

  const Home(this.clientMode, {super.key, this.isLaunchFromStartUp = false});

  @override
  State<Home> createState() => _HomeState();
}

Future<void> initClient(CoreManager? coreManager) async {
  await setAutoConnect(coreManager);
  await setAutoLaunch(coreManager);
}

/// Coordinates periodic watchdog health checks, offline skipping, and the
/// safety-net auto-resume if an OS connectivity event was missed.
class WatchdogController {
  WatchdogController({
    Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Duration retryDelayBase = const Duration(milliseconds: 500),
    Duration captivePortalMaxPause = const Duration(minutes: 4),
    DateTime Function()? now,
    void Function(String msg)? showNotification,
    VoidCallback? onRecovered,
    bool Function()? isSystemSleeping,
  })  : _checkConnectivity =
            checkConnectivity ?? (() => Connectivity().checkConnectivity()),
        _retryDelayBase = retryDelayBase,
        _captivePortalMaxPause = captivePortalMaxPause,
        _now = now ?? DateTime.now,
        _showNotification = showNotification,
        _onRecovered = onRecovered,
        _isSystemSleeping = isSystemSleeping;

  final Future<List<ConnectivityResult>> Function() _checkConnectivity;
  final Duration _retryDelayBase;
  final Duration _captivePortalMaxPause;
  final DateTime Function() _now;
  final void Function(String msg)? _showNotification;
  final VoidCallback? _onRecovered;
  final bool Function()? _isSystemSleeping;

  int restartFails = 0;
  static const int maxRestarts = 3;
  bool _inFlight = false;

  Future<bool> _isCaptivePortalStillActive(
      CoreManager coreManager, AppStateModel appState) async {
    if (!appState.pausedForCaptivePortal) return false;
    final pausedAt = appState.captivePortalPausedAt;
    if (pausedAt != null &&
        _now().difference(pausedAt) >= _captivePortalMaxPause) {
      appLog('WATCHDOG',
          'pausedForCaptivePortal exceeded ${_captivePortalMaxPause.inMinutes}m ceiling — clearing flag and recovering');
      appState.pausedForCaptivePortal = false;
      return false;
    }
    try {
      final status = await coreManager.getNetSwitchStatus();
      if (status['state'] == 'captive_portal') {
        appLog('WATCHDOG',
            'confirmed lux_core still in captive_portal — skipping tick');
        return true;
      }
      appLog('WATCHDOG',
          'stale pausedForCaptivePortal flag (core state=${status['state']}) — clearing and continuing');
    } catch (e) {
      appLog('WATCHDOG',
          'getNetSwitchStatus failed while pausedForCaptivePortal ($e) — clearing flag to recover');
    }
    appState.pausedForCaptivePortal = false;
    return false;
  }

  Future<void> tick(CoreManager coreManager, AppStateModel appState) async {
    if (_inFlight) {
      appLog('WATCHDOG', 'watchdog tick already in progress — skipping');
      return;
    }
    _inFlight = true;
    try {
      await _tickInner(coreManager, appState);
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _tickInner(CoreManager coreManager, AppStateModel appState) async {
    if (!appState.userWantsRunning) return;
    if (coreManager.isRestartingCore ||
        coreManager.isStartingCore ||
        coreManager.isStoppingCore ||
        (_isSystemSleeping?.call() ?? false)) {
      appLog('WATCHDOG', 'core start/stop/sleep transition in progress — skipping tick');
      return;
    }
    if (await _isCaptivePortalStillActive(coreManager, appState)) {
      return;
    }

    final connectivityResult = await _checkConnectivity();
    if (!appState.userWantsRunning || appState.pausedForCaptivePortal) {
      return;
    }
    if (!CoreManager.isOnlineConnectivity(connectivityResult)) {
      appLog('WATCHDOG',
          'offline ($connectivityResult) — skipping restart, preserving userWantsRunning');
      return;
    }

    // Safety net: if an OS connectivity event was missed while paused for no
    // network, trigger the auto-resume flow now that connectivity is online.
    if (appState.pausedForNoNetwork) {
      appLog('WATCHDOG',
          'online while pausedForNoNetwork=true — triggering auto-resume');
      await coreManager.triggerAutoResume();
      return;
    }

    bool coreProcessAlive = true;
    bool isStarted = false;
    try {
      final status = await coreManager.getManagerStatus();
      if (status.isTransitioning) {
        appLog('WATCHDOG', 'core manager is transitioning — skipping tick');
        return;
      }
      isStarted = status.isStarted;
    } catch (e) {
      // Confirm via lightweight /ping before declaring the daemon dead: a
      // transient busy period must not cause the watchdog to kill a healthy core.
      if (await coreManager.isAlive()) {
        appLog(
          'WATCHDOG',
          'status probe failed (${CoreManager.formatCoreError(e)}) but /ping is alive — core is busy, skipping restart',
        );
        return;
      }
      coreProcessAlive = false;
      appLog(
        'WATCHDOG',
        'core unreachable (${CoreManager.formatCoreError(e)}) — process appears down',
      );
    }

    if (coreProcessAlive && isStarted) {
      // Healthy — clear the failure streak.
      restartFails = 0;
      return;
    }

    // Core or proxy is down but the user wants it running. Attempt a restart,
    // but cap consecutive failures so a core that cannot stay up (bad config,
    // auth rejected, TUN setup failing) does not loop forever every 30s.
    if (restartFails >= maxRestarts) {
      appLog('WATCHDOG',
          'core failed to stay up after $maxRestarts restarts — giving up');
      telem.telemetryError(
        'watchdog-gave-up',
        'core failed to stay up after $maxRestarts restarts',
      );
      appState.userWantsRunning = false;
      restartFails = 0;
      _showNotification?.call(
          'Lux could not stay connected. Check your proxy and credentials, then reconnect.');
      return;
    }

    restartFails++;
    appLog('WATCHDOG',
        'core stopped unexpectedly (daemonDown=${!coreProcessAlive}) — restarting (attempt $restartFails/$maxRestarts)');
    telem.telemetryError(
      'watchdog-restart',
      'core stopped unexpectedly (daemonDown=${!coreProcessAlive}, attempt=$restartFails/$maxRestarts)',
    );

    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        if (!coreProcessAlive) {
          appLog('WATCHDOG', 'respawning lux_core process (retry $attempt/3)');
          await coreManager.restartCore();
          coreProcessAlive = true;
        }

        await coreManager.start();
        final confirmed = await coreManager.getIsStarted();
        if (confirmed) {
          appLog('WATCHDOG',
              'core reconnected and proxy running on attempt $attempt');
          restartFails = 0;
          appState.updateIsStarted(true);
          _onRecovered?.call();
          return;
        }
      } catch (err) {
        if (err is CoreElevationCancelledError ||
            CoreManager.isNotElevatedError(err)) {
          appLog('WATCHDOG',
              'elevation required or cancelled ($err) — stopping retries');
          appState.userWantsRunning = false;
          restartFails = 0;
          _showNotification?.call(
              'Administrator permission is required for Mixed/TUN mode.');
          return;
        }
        appLog('WATCHDOG', 'restart attempt $attempt failed: $err');
        if (attempt < 3) {
          await Future.delayed(_retryDelayBase * attempt);
        }
      }
    }
  }
}

/// Applies a `net_switch` WebSocket event from `lux_core` to [appState] and
/// returns the optional notification message to display.
///
/// Extracted as a top-level helper so captive-portal pause/resume state
/// transitions can be unit-tested directly without spinning up the full Home UI.
String? applyNetSwitchEvent(
  Map<String, dynamic> data,
  AppStateModel appState, {
  VoidCallback? onConnectionStateChanged,
  VoidCallback? onCaptiveResumeFailed,
}) {
  // Never let a late/in-flight net_switch event override a deliberate manual OFF.
  if (!appState.userWantsRunning) {
    appState.pausedForCaptivePortal = false;
    return null;
  }

  final state = data['state'] as String? ?? '';
  final proxyName = data['proxyName'] as String? ?? '';
  final portalUrl =
      (data['portalUrl'] ?? data['captivePortalUrl']) as String? ?? '';
  final resumed = data['resumed'] == true;

  switch (state) {
    case 'captive_portal':
      appState.pausedForCaptivePortal = true;
      appState.captivePortalUrl = portalUrl;
      appState.updateIsStarted(false);
      onConnectionStateChanged?.call();
      return 'Captive Wi-Fi detected — sign in; Lux will resume automatically';
    case 'failover':
      appState.pausedForCaptivePortal = false;
      if (data['resumed'] == true) {
        appState.updateIsStarted(true);
      }
      appState.bumpProxyList();
      onConnectionStateChanged?.call();
      final prefName = data['preferredProxyName'] as String? ?? '';
      if (prefName.isNotEmpty && proxyName.isNotEmpty) {
        return "$prefName isn't working — switched to $proxyName";
      }
      return proxyName.isNotEmpty
          ? 'Switched to backup proxy $proxyName'
          : 'Switched to backup proxy';
    case 'corporate':
      final wasCaptive = appState.pausedForCaptivePortal;
      appState.pausedForCaptivePortal = false;
      if (wasCaptive || resumed) {
        appState.updateIsStarted(true);
      }
      appState.bumpProxyList();
      onConnectionStateChanged?.call();
      if (data['returnedToPreferred'] == true && proxyName.isNotEmpty) {
        return '$proxyName is back — switched back';
      }
      if (wasCaptive || resumed) {
        return proxyName.isNotEmpty
            ? 'Lux resumed via $proxyName'
            : 'Lux resumed';
      }
      return proxyName.isNotEmpty
          ? 'Proxy switched to $proxyName'
          : 'Proxy switched';
    case 'direct':
      final wasCaptive = appState.pausedForCaptivePortal;
      appState.pausedForCaptivePortal = false;
      if (wasCaptive || resumed) {
        appState.updateIsStarted(true);
      }
      appState.bumpProxyList();
      onConnectionStateChanged?.call();
      return 'No proxy reachable — using direct connection';
    case 'no_internet':
      final wasCaptive = appState.pausedForCaptivePortal;
      appState.pausedForCaptivePortal = false;
      if (wasCaptive) {
        appState.updateIsStarted(resumed);
        if (!resumed && appState.userWantsRunning) {
          // Handoff to auto-resume so Lux comes back once Wi-Fi returns.
          appState.pausedForNoNetwork = true;
          onCaptiveResumeFailed?.call();
        }
        onConnectionStateChanged?.call();
      }
      return 'No internet connection';
    default:
      return null;
  }
}

/// Handles wake-from-sleep network recovery: if offline at wake, preserves
/// [AppStateModel.userWantsRunning] and marks [AppStateModel.pausedForNoNetwork]
/// so Lux auto-resumes as soon as Wi-Fi/Ethernet associates.
Future<bool> handlePowerWake({
  required CoreManager coreManager,
  required AppStateModel appState,
  required bool needRestart,
  Future<List<ConnectivityResult>> Function()? checkConnectivity,
  VoidCallback? onNoConnection,
}) async {
  final check = checkConnectivity ?? (() => Connectivity().checkConnectivity());
  if (needRestart) {
    final connectivityResult = await check();
    if (!CoreManager.isOnlineConnectivity(connectivityResult)) {
      appState.pausedForNoNetwork = true;
      onNoConnection?.call();
      appLog('WAKE',
          'offline at wake ($connectivityResult) — set pausedForNoNetwork=true');
      coreManager.startPausedPoll();
      return false;
    }
    appState.pausedForNoNetwork = true;
    coreManager.scheduleAutoResume();
    return true;
  }

  if (appState.pausedForNoNetwork && appState.userWantsRunning) {
    final connectivityResult = await check();
    if (CoreManager.isOnlineConnectivity(connectivityResult)) {
      coreManager.scheduleAutoResume();
      return true;
    }
  }
  return false;
}

class _HomeState extends State<Home>
    with
        TrayListener,
        WindowListener,
        PowerMonitorListener,
        WidgetsBindingObserver {
  String baseUrl = "";
  String urlStr = "";
  String homeDir = "";
  CoreManager? coreManager;
  final GlobalKey<ScaffoldMessengerState> _dashboardMessengerKey =
      GlobalKey<ScaffoldMessengerState>();
  ValueNotifier<bool> isCoreReady = ValueNotifier<bool>(false);
  Widget? dashboardWidget;
  WebSocketChannel? eventChannel;
  StreamSubscription? _eventChannelSub;
  late final AppLifecycleListener _listener;
  bool _explicitExitRequested = false;
  var needRestart = false;
  bool _isSystemSleeping = false;
  int _powerEpoch = 0;
  Future<void>? _sleepStopFuture;
  dynamic coreError;
  bool _quickEditMode = false;
  bool _reportedAppStart = false;
  bool _credentialDialogOpen = false;
  // One-shot guard for the shared/community-computer login credentials prompt.
  // Set the first time the core becomes ready in this process so the clear +
  // prompt never runs again on tray restore, watchdog restart, or sleep/wake.
  bool _handledLoginCredsPrompt = false;
  // Consumed once per process from lux_prefs.json. True when this launch is an
  // in-app-update relaunch, so the shared-computer flow must NOT prompt (it
  // would log the active user out mid-session right after they updated).
  // Stored on state so _launchCore() and _runStartupConnectFlow() observe the
  // exact same value — the prefs marker is removed on first read.
  bool _isPostUpdateRelaunch = false;
  bool _consumedPostUpdateRelaunch = false;
  final DateTime _appStartedAt = DateTime.now();
  Timer? _watchdogTimer;
  Timer? _telemetryBlackboxTimer;
  Timer? _telemetryHeartbeatTimer;
  Timer? _telemetryConnTimer;
  Timer? _telemetryStartupFlushTimer;
  late final WatchdogController _watchdogController = WatchdogController(
    showNotification: (msg) {
      if (mounted) {
        notifier.show(tl(context, msg));
      }
    },
    onRecovered: () {
      if (mounted) _refreshTray();
    },
    isSystemSleeping: () =>
        _isSystemSleeping || _sleepStopFuture != null || needRestart,
  );
  // Mirrors AppStateModel.isStarted so the tray tooltip can be refreshed the
  // moment the live connection state changes (auto-connect, watchdog restart,
  // net-switch), not only on explicit user actions. Prevents the tray showing
  // a stale "Disconnected" while actually connected.
  AppStateModel? _appStateForTray;
  bool? _lastTrayConnected;
  void _onAppStateChanged() {
    final s = _appStateForTray;
    if (s == null) return;
    if (_lastTrayConnected == s.isStarted) return;
    _lastTrayConnected = s.isStarted;
    _refreshTray();
  }
  // Connectivity subscription for auto-switch trigger
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  // Monotonic generation counter for the core WebSocket event channel so
  // concurrent reconnects never listen to the same single-subscription stream
  // twice or let a stale channel's onDone trigger spurious watchdog recovery.
  int _eventChannelGen = 0;
  // Auto-switch trigger debounce timer
  Timer? _autoSwitchDebounce;
  final _quickEditChannel = const MethodChannel('lux_quick_edit');

  Future<void> _handleNativeQuickEdit(MethodCall call) async {
    if (call.method == 'onSave' && coreManager != null) {
      final args = Map<String, dynamic>.from(call.arguments as Map);
      final proxyId = args['proxyId'] as String;
      final username = args['username'] as String;
      final password = args['password'] as String;
      final passwordMode = args['passwordMode'] as String? ?? 'persistent';
      final ttlMinutes = args['ttlMinutes'] as int? ?? 60;
      try {
        final detail = await coreManager!.getProxyDetail(proxyId);
        if (detail == null) return;
        final updated = Map<String, dynamic>.from(detail.raw);
        updated['username'] = username;
        updated['password'] = password;
        updated['passwordMode'] = passwordMode;
        if (passwordMode == 'timed') {
          updated['passwordTTLMinutes'] = ttlMinutes;
        }
        await coreManager!.updateProxy(proxyId, updated);
        _refreshTray();
      } catch (e) {
        debugPrint('Quick edit save error: $e');
      }
    }
  }

  String? _lastTrayPendingUpdateVersion;
  bool _trayRefreshInFlight = false;
  bool _trayRefreshQueued = false;

  void _onUpdateStateChanged() {
    if (!mounted) return;
    final updateInfo = updateStateNotifier.value.updateInfo;
    final nextPending =
        (updateInfo != null && updateInfo.hasUpdate) ? updateInfo.latestVersion : null;
    // Ignore download progress ticks (thousands of chunks per DMG download) —
    // only rebuild the tray when the available update version actually changes.
    if (nextPending == _lastTrayPendingUpdateVersion) return;
    _lastTrayPendingUpdateVersion = nextPending;
    _refreshTray();
  }

  Future<void> _handleUpdateNotificationTap() async {
    if (!mounted) return;
    if (_quickEditMode) {
      setState(() => _quickEditMode = false);
      await windowManager.setSize(const Size(800, 650));
      await windowManager.center();
    }
    await windowManager.setSkipTaskbar(false);
    await windowManager.show();
    await windowManager.focus();
    final cachedInfo = updateStateNotifier.value.updateInfo;
    final info = (cachedInfo != null && cachedInfo.hasUpdate)
        ? cachedInfo
        : await checkForUpdate();
    if (!mounted) return;
    if (info != null && info.hasUpdate) {
      await showUpdateConfirmDialog(context, info);
    }
  }

  // Reload proxy list and connection state into tray menu (coalesced so
  // rapid state transitions never stack concurrent HTTP requests/FDs).
  Future<void> _refreshTray() async {
    if (_trayRefreshInFlight) {
      _trayRefreshQueued = true;
      return;
    }
    _trayRefreshInFlight = true;
    try {
      do {
        _trayRefreshQueued = false;
        final updateInfo = updateStateNotifier.value.updateInfo;
        final pendingVersion = (updateInfo != null && updateInfo.hasUpdate)
            ? updateInfo.latestVersion
            : await readPendingUpdateVersion();
        _lastTrayPendingUpdateVersion = pendingVersion;
        final appState = mounted
            ? Provider.of<AppStateModel>(context, listen: false)
            : null;
        final isRestricted = appState?.isRestrictedStandardUser ?? false;
        final allowProxySwitching = appState?.allowProxySwitching ?? true;
        final lockQuit = appState?.isQuitLocked ?? false;
        if (coreManager == null) {
          initSystemTray(
            pendingUpdateVersion: pendingVersion,
            isRestricted: isRestricted,
            allowProxySwitching: allowProxySwitching,
            lockQuit: lockQuit,
          );
          continue;
        }
        try {
          final isStarted = await coreManager!.getIsStarted();
          final proxyList = await coreManager!.getProxyList();
          initSystemTray(
            isConnected: isStarted,
            proxies: proxyList.proxies,
            selectedProxyId: proxyList.id,
            pendingUpdateVersion: pendingVersion,
            isRestricted: isRestricted,
            allowProxySwitching: allowProxySwitching,
            lockQuit: lockQuit,
          );
        } catch (_) {
          initSystemTray(
            pendingUpdateVersion: pendingVersion,
            isRestricted: isRestricted,
            allowProxySwitching: allowProxySwitching,
            lockQuit: lockQuit,
          );
        }
      } while (_trayRefreshQueued && mounted);
    } finally {
      _trayRefreshInFlight = false;
    }
  }

  bool _certDialogOpen = false;

  /// Raised by CoreManager.checkCertTrustOnConnect when the selected proxy
  /// uses a CA the system does not trust yet.
  Future<void> _onCertPrompt() async {
    final req = coreManager?.certPrompt.value;
    if (req == null || _certDialogOpen || !mounted) return;
    coreManager!.certPrompt.value = null;
    _certDialogOpen = true;
    try {
      final trust = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(children: [
            Icon(Icons.security, size: 20, color: Colors.orange),
            SizedBox(width: 8),
            Flexible(
                child: TText('Certificate not trusted',
                    style: TextStyle(fontSize: 15))),
          ]),
          content: Text(
            '"${req.proxyName}" inspects secure traffic with a certificate '
            'this computer does not trust yet'
            '${req.cert.issuer.isNotEmpty ? ' (${req.cert.issuer})' : ''}.\n\n'
            'Websites will show certificate errors until you trust it. '
            'Trust this certificate now?',
            style: const TextStyle(fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const TText('Skip'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const TText('Trust Certificate'),
            ),
          ],
        ),
      );
      if (trust != true || !mounted) return;
      final messenger =
          _dashboardMessengerKey.currentState ?? ScaffoldMessenger.of(context);
      try {
        final ok = await coreManager!.trustCertFromPrompt(req);
        messenger.showSnackBar(SnackBar(
          duration: Duration(seconds: ok ? 4 : 6),
          content: TText(ok
              ? 'Certificate installed and trusted. Proxy is ready.'
              : 'Certificate installed but still reported untrusted. Try the proxy test on the Proxies page.'),
        ));
      } on CertTrustException catch (e) {
        messenger.showSnackBar(SnackBar(content: Text(e.message)));
      } catch (e) {
        messenger.showSnackBar(
            SnackBar(content: Text('Certificate installation failed: $e')));
      }
    } finally {
      _certDialogOpen = false;
    }
  }

  void _init(AppStateModel appState) async {
    trayManager.addListener(this);
    // Refresh the tray whenever the live connection state changes, so the
    // tooltip never goes stale (false "Disconnected" while connected).
    _appStateForTray = appState;
    _lastTrayConnected = appState.isStarted;
    appState.addListener(_onAppStateChanged);
    updateStateNotifier.addListener(_onUpdateStateChanged);
    notifier.onUpdateNotificationTap = _handleUpdateNotificationTap;
    unawaited(windowManager.setPreventClose(true));
    var corePath = path.join(Paths.assetsBin.path, LuxCoreName.name);

    // Resolve boot-critical values in parallel so lux_core spawns as early as
    // possible after OS login (before other apps start making network requests).
    WindowsServiceClient? winSvcClient;
    Future<WindowsServiceHealth?>? winSvcReadyFuture;
    if (Platform.isWindows) {
      winSvcClient = WindowsServiceClient();
      winSvcReadyFuture = winSvcClient
          .getReadyUpToDateService(corePath)
          .catchError((_) => null);
    }

    final bootResults = await Future.wait<Object?>([
      getHomeDir(),
      readOrCreateApiSecret(),
      getAppVersion(),
      TranslationCache.load(),
      if (winSvcReadyFuture != null) winSvcReadyFuture,
    ]);
    var curHomeDir = bootResults[0] as String;
    var secret = bootResults[1] as String;
    final Version currentVersion = Version.parse(bootResults[2] as String);
    final winSvcHealth =
        winSvcReadyFuture != null ? bootResults[4] as WindowsServiceHealth? : null;

    // M4: Ensure logs/ is created by the desktop user BEFORE spawning lux_core
    // (which runs elevated on macOS and would otherwise create logs/ as root).
    try {
      Directory(path.join(curHomeDir, 'logs')).createSync(recursive: true);
    } catch (_) {}
    await initAppLog(curHomeDir);
    appLog('APP', 'init started homeDir=$curHomeDir');

    // W4: Adopt a pre-started LuxCoreService worker's port ONLY when /status
    // confirms both homeDir and userSid match the current desktop user (so
    // Fast User Switching never hijacks another user's worker).
    bool canAdoptWorker = false;
    if (winSvcClient != null &&
        winSvcHealth != null &&
        winSvcHealth.running &&
        winSvcHealth.corePort >= 1024) {
      canAdoptWorker = await winSvcClient
          .doesRunningCoreMatchCurrentUser(winSvcHealth, curHomeDir);
    }
    final int port = canAdoptWorker
        ? winSvcHealth!.corePort
        : await findAvailablePort(8000, 9000);

    var needElevate = true;
    var homeDirArg = '-home_dir=$curHomeDir';
    if (Platform.isWindows) {
      homeDirArg = '-home_dir="$curHomeDir"';
      needElevate = true;
    }

    // Shared/community-computer flow: when this launch WILL prompt for fresh
    // credentials, omit `-auto_start` so lux_core never connects under the
    // previous user's saved password before the new user signs in. Consume the
    // post-update relaunch marker ONCE here so _launchCore() and
    // _runStartupConnectFlow() observe the identical boolean.
    final isPostUpdateRelaunch = await _consumePostUpdateRelaunchOnce();
    var willPromptCredsOnLaunch = false;
    try {
      final localMode = await readPromptCredsOnLoginMode();
      final machinePolicy = await readLocalMachinePolicy();
      final isAdmin = await isCurrentUserOsAdmin();
      final mode = effectivePromptCredsOnLoginMode(
        localPrefsMode: localMode,
        machinePolicy: machinePolicy,
        isAdmin: isAdmin,
      );
      final autoLaunch = await readAutoLaunch();
      willPromptCredsOnLaunch = shouldPromptCredsOnLaunch(
        mode: mode,
        isLaunchFromStartUp: widget.isLaunchFromStartUp,
        autoLaunchEnabled: autoLaunch,
        isPostUpdateRelaunch: isPostUpdateRelaunch,
      );
      // Pre-core starts before GET /policy returns osSessionId, so omit
      // `-auto_start` whenever mode is 'login' or 'always' to avoid racing
      // ahead with old credentials. If _runStartupConnectFlow determines it is
      // a same-session reopen, it falls through to initClient / setAutoConnect.
      if (!isPostUpdateRelaunch && (mode == 'login' || mode == 'always')) {
        willPromptCredsOnLaunch = true;
      }
    } catch (e) {
      appLog('LOGIN-CREDS', 'failed to compute willPrompt, assuming off: $e');
    }

    final coreArgs = <String>[
      homeDirArg,
      '-port=$port',
      '-secret=$secret',
      if (!willPromptCredsOnLaunch) '-auto_start',
    ];
    final process = ProcessManager(
      corePath,
      coreArgs,
      needElevate,
      serviceClient: winSvcClient,
      skipInitialPortScan: true,
    );
    var curBaseUrl = '127.0.0.1:$port';
    var curHttpUrl = 'http://$curBaseUrl';
    var curUrlStr =
        '$curHttpUrl/?client_version=$currentVersion&token=$secret&theme=${appState.theme == ThemeMode.dark ? 'dark' : 'light'}';
    debugPrint("dashboard url: $curUrlStr");
    coreManager = CoreManager(
      curBaseUrl,
      process,
      secret,
      () {
        _onCoreReady(appState);
      },
      appState: appState,
      onConnectionStateChanged: _refreshTray,
    );

    coreManager!.certPrompt.addListener(_onCertPrompt);

    setState(() {
      homeDir = curHomeDir;
      baseUrl = curHttpUrl;
      urlStr = curUrlStr;
    });

    if (Platform.isWindows || Platform.isMacOS) {
      // _refreshTray() builds the tray with the real connection state. Do NOT
      // precede it with a bare initSystemTray() — that defaults
      // isConnected:false and flashes a wrong "Disconnected" tooltip.
      _refreshTray();
    }

    isCoreReady.addListener(() {
      if (isCoreReady.value) {
        // On the FIRST core-ready in this process, the shared/community-computer
        // option may clear saved passwords and prompt instead of auto-connecting.
        // Every later transition (watchdog restart, etc.) runs the normal path.
        // _runStartupConnectFlow() owns the getIsStarted()/updateIsStarted sync
        // so it only runs on the normal (non-prompt) path. Running it here as a
        // sibling would re-arm userWantsRunning/isStarted concurrently with the
        // shared-computer creds prompt clearing passwords and stopping the core.
        _runStartupConnectFlow();
        _refreshTray();
        // Sync auto-switch config to lux_core on startup
        _syncAutoSwitchOnReady();
        if (Platform.isWindows) {
          _ensureUwpLoopback();
        }
      }
    });
    _launchCore();

    // Initialize telemetry concurrently so disk/UUID reads never delay lux_core.
    unawaited(() async {
      final telemetryLevelStr = await readTelemetryLevel();
      final telemetryLevel = telem.telemetryLevelFromString(telemetryLevelStr);
      final telemetryUuid = telemetryLevel == telem.TelemetryLevel.off
          ? (await readTelemetryUuidIfExists() ?? '')
          : await readOrCreateTelemetryUuid();
      await telem.initTelemetry(
        uuid: telemetryUuid,
        level: telemetryLevel,
      );
    }());
  }

  void _launchCore() {
    setState(() {
      coreError = null;
    });
    coreManager?.startInitialCore().catchError((e) {
      if (!mounted) return;
      setState(() {
        coreError = e;
      });
    });
  }

  Future<void> _fallbackToSystemMode() async {
    final mgr = coreManager;
    if (mgr == null || mgr.coreProcess == null) return;
    setState(() {
      coreError = null;
    });
    try {
      if (Platform.isMacOS) {
        await writeMacosElevationDeclined(true);
        telem.telemetryOp(
            'macos-limited', 'fell back to unprivileged System mode');
        await mgr.runUnprivilegedMacOS();
      } else {
        mgr.coreProcess!.needElevate = false;
        await writeWindowsServiceDeclined(true);
        mgr.appState.updateWindowsLimitedMode(true);
        telem.telemetryOp(
            'windows-limited', 'fell back to non-elevated System mode');
        await mgr.run();
        final current = await mgr.getSetting();
        if (current.mode != ProxyMode.system) {
          await mgr.saveSetting(current.copyWith(mode: ProxyMode.system));
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        coreError = e;
      });
    }
  }

  /// Windows only: UWP loopback exemptions (`CheckNetIsolation.exe`) require
  /// administrator / `LocalSystem` privileges.
  ///
  /// When `lux_core.exe` is running elevated via `LuxCoreService`, `lux_core`
  /// itself owns UWP loopback exemption (`pkg/sysproxy/loopback_windows.go`)
  /// and runs `CheckNetIsolation` as `LocalSystem`, so non-elevated `lux.exe`
  /// must NOT spawn a redundant failing PowerShell pass that swallows stderr.
  Future<void> _ensureUwpLoopback() async {
    if (!Platform.isWindows) return;
    final mgr = coreManager;
    if (mgr == null) return;
    try {
      final coreElevated = await mgr.isCoreAdmin();
      if (coreElevated) {
        appLog('UWP',
            'lux_core is running elevated (LuxCoreService) — UWP loopback exemptions are managed by lux_core');
        return;
      }
      // Core is running non-elevated (limited mode). Running CheckNetIsolation
      // without elevation always fails with Access Denied, so skip cleanly and
      // log the real state rather than hiding errors with 2>$null.
      appLog('UWP',
          'skipping UWP loopback exemption: lux_core is non-elevated (limited mode); enable background service in Settings for Store/iCloud apps');
    } catch (e) {
      appLog('UWP', 'failed to verify core elevation for UWP loopback: $e');
    }
  }

  void _onCoreReady(AppStateModel appState) {
    setState(() {
      isCoreReady.value = true;
    });
    if (appState.osCompat == null) {
      unawaited(coreManager?.refreshOsCompat());
    }
    unawaited(coreManager?.getPolicyStatus().then((_) {
      if (mounted) _refreshTray();
    }));
    unawaited(_reportStartupTelemetry(appState));
    unawaited(_scanBlackboxForTelemetry());
    _eventChannelSub?.cancel();
    _eventChannelSub = null;
    eventChannel = null;
    // Always discard and close any cached single-subscription WebSocketChannel
    // before opening a fresh one so concurrent core-ready / watchdog recoveries
    // never hit "Bad state: Stream has already been listened to."
    coreManager?.clearEventChannel();
    final eventGen = ++_eventChannelGen;
    coreManager?.getEventChannel().then((channel) async {
      if (channel == null || eventGen != _eventChannelGen) return;
      // Required by web_socket_channel 3.x: core events would otherwise be
      // dropped before the socket is open, with no error surfaced.
      await channel.ready;
      if (!mounted || eventGen != _eventChannelGen) return;
      eventChannel = channel;
      _eventChannelSub = eventChannel?.stream.listen((rawData) async {
          if (rawData is! String) {
            return;
          }
          final message = json.decode(rawData);
          if (message is! Map<String, dynamic>) {
            return;
          }
          if (!(message.containsKey('type') && message['type'] is String)) {
            return;
          }

          switch (message['type']) {
            case "set_theme":
              {
                if (!(message.containsKey('value') &&
                    message['value'] is String)) {
                  return;
                }
                appState.updateTheme(convertTheme(message['value']));
              }
            case "set_language":
              {
                if (!(message.containsKey('value') &&
                    message['value'] is String)) {
                  return;
                }
                appState.updateLocale(convertLocale(message['value']));
                if (Platform.isWindows) {
                  // Rebuild via _refreshTray so the tooltip keeps the REAL
                  // connection state. A bare initSystemTray() defaults
                  // isConnected:false and wrongly showed "Disconnected".
                  _refreshTray();
                }
              }
            case "set_auto_launch":
              {
                if (!(message.containsKey('value') &&
                    message['value'] is bool)) {
                  return;
                }
                if (message['value']) {
                  await launchAtStartup.enable();
                } else {
                  await launchAtStartup.disable();
                }
              }
            case 'open_home_dir':
              {
                if (!appState.isRestrictedStandardUser) {
                  launchUrl(Uri.file(homeDir));
                }
              }
            case 'open_web_dashboard':
              {
                if (!appState.isRestrictedStandardUser) {
                  launchUrl(Uri.parse(urlStr));
                }
              }
            case 'exit_app':
              {
                if (appState.isQuitLocked) {
                  return;
                }
                _explicitExitRequested = true;
                _cancelAllTimers();
                notifier.suppressDuringShutdown();
                await _clearCredentialsIfPolicyRequires(
                  appState,
                  isLogoffOrUserSwitch: false,
                );
                await telem
                    .flushTelemetry(stopTimer: true)
                    .timeout(const Duration(seconds: 3), onTimeout: () {});
                await coreManager?.exitCore();
                exitApp();
              }
            case 'credential-expired':
              {
                final data = message['data'] as Map<String, dynamic>?;
                final proxyIds = (data?['proxyIds'] as List?)
                        ?.map((e) => e.toString())
                        .toList() ??
                    [];
                if (proxyIds.isNotEmpty) {
                  telem.telemetryError('credential-expired',
                      'All proxies exhausted after credential expiry',
                      extra: {'proxyIds': proxyIds});
                  _handleCredentialExpired(proxyIds);
                }
              }
            case 'proxy-switch':
              {
                final data = message['data'] as Map<String, dynamic>?;
                final name = data?['name'] as String? ?? 'another proxy';
                telem.telemetryOp('proxy-switch', 'Switched to $name');
                if (mounted) {
                  (_dashboardMessengerKey.currentState ??
                          ScaffoldMessenger.of(context))
                      .showSnackBar(
                    SnackBar(
                      content: Text(
                          'Switched to $name (previous credentials expired)'),
                      duration: const Duration(seconds: 5),
                    ),
                  );
                }
              }
            case 'net_switch':
              {
                final data = message['data'] as Map<String, dynamic>?;
                if (data == null) break;
                final swState = data['state']?.toString() ?? '';
                if (swState.isNotEmpty) {
                  telem.telemetryOp('net-switch', 'state=$swState');
                }
                final msg = applyNetSwitchEvent(
                  data,
                  appState,
                  onConnectionStateChanged: _refreshTray,
                  onCaptiveResumeFailed: () => coreManager?.scheduleAutoResume(),
                );
                if (msg != null && mounted) {
                  final proxyName = data['proxyName'] as String? ?? '';
                  final String localized;
                  if (msg.startsWith('Lux resumed via ') &&
                      proxyName.isNotEmpty) {
                    localized = tl(context, 'Lux resumed via {name}')
                        .replaceAll('{name}', proxyName);
                  } else if (msg.startsWith('Proxy switched to ') &&
                      proxyName.isNotEmpty) {
                    localized = tl(context, 'Proxy switched to {name}')
                        .replaceAll('{name}', proxyName);
                  } else {
                    localized = tl(context, msg);
                  }
                  notifier.show(localized);
                }
              }
          }
        },
          // When the core restarts (e.g. saving a proxy calls manager.Close()+
          // Start() server-side), this WebSocket drops. Without onError/onDone
          // the resulting stream error was unhandled and escaped to the global
          // PlatformDispatcher handler. Swallow it and drop the stale channel so
          // it reconnects on next core-ready, instead of surfacing a crash-like
          // error to the user.
          onError: (Object e) {
            if (eventGen != _eventChannelGen) return;
            appLog('EVENT', 'event channel error (core restart?): $e');
            eventChannel = null;
            coreManager?.clearEventChannel();
          },
          onDone: () {
            if (eventGen != _eventChannelGen) return;
            appLog('EVENT', 'event channel closed');
            eventChannel = null;
            coreManager?.clearEventChannel();
            if (coreManager?.isRestartingCore == true) {
              appLog('EVENT',
                  'event channel closed during controlled core restart — skipping watchdog');
              return;
            }
            if (mounted) {
              final s = Provider.of<AppStateModel>(context, listen: false);
              // If lux_core exited while paused for captive portal, clear the
              // captive flag so watchdog recovery is not stuck.
              s.pausedForCaptivePortal = false;
              if (s.userWantsRunning) {
                appLog('EVENT',
                    'core event channel closed while running — triggering watchdog recovery');
                _watchdog();
              }
            }
          },
          cancelOnError: true,
        );
      }).catchError((Object e) {
        if (eventGen != _eventChannelGen) return;
        appLog('EVENT', 'event channel connect failed: $e');
        eventChannel = null;
        coreManager?.clearEventChannel();
      });
  }

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(onExitRequested: _handleExitRequest);
    WidgetsBinding.instance.addObserver(this);
    windowManager.addListener(this);
    powerMonitor.addListener(this);
    // Listen for save callbacks from native quick edit panel
    _quickEditChannel.setMethodCallHandler(_handleNativeQuickEdit);
    _init(Provider.of<AppStateModel>(context, listen: false));
    // Watchdog: restart the core if it stops unexpectedly while the user
    // had it running. Checks every 30 seconds.
    _watchdogTimer = Timer.periodic(const Duration(seconds: 30), (_) => _watchdog());
    // Periodic telemetry maintenance:
    // - Scan blackbox.json + recent core/app diagnostic logs every 2 minutes.
    // - Emit one lightweight health heartbeat every 6 hours for long-running sessions.
    // - In `full` mode only, sample deduplicated routing domains every 60 seconds.
    _telemetryBlackboxTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => unawaited(_scanBlackboxForTelemetry()),
    );
    _telemetryHeartbeatTimer = Timer.periodic(
      const Duration(hours: 6),
      (_) => unawaited(_emitTelemetryHeartbeat()),
    );
    _telemetryConnTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(_sampleConnectionsForTelemetry()),
    );
    // Subscribe to connectivity changes for auto-switch trigger.
    // Fires on interface changes (WiFi on/off, Ethernet plug/unplug).
    _connectivitySub = Connectivity().onConnectivityChanged.listen((_) {
      _scheduleAutoSwitchTrigger('connectivity-change');
    });
  }

  /// Debounced network probe trigger. Waits 3s after the event to let the
  /// network settle, then asks lux_core to run a probe cycle.
  ///
  /// Fires even when `autoSwitchEnabled` is OFF as long as Lux is running (or
  /// paused for captive portal) — `lux_core` enforces whether direct fallback
  /// is permitted vs. captive-portal-only sign-in assist.
  void _scheduleAutoSwitchTrigger(String reason) {
    _autoSwitchDebounce?.cancel();
    _autoSwitchDebounce = Timer(const Duration(seconds: 3), () async {
      if (coreManager == null || !mounted) return;
      final appState = Provider.of<AppStateModel>(context, listen: false);
      final active = appState.isStarted ||
          appState.userWantsRunning ||
          appState.pausedForCaptivePortal;
      // Never probe while Lux is deliberately stopped, even if autoSwitchEnabled is ON.
      if (!active) return;
      appLog('AUTO-SWITCH', 'trigger: $reason (active=$active)');
      try {
        await coreManager!.triggerNetSwitch(reason: reason);
      } catch (e) {
        appLog('AUTO-SWITCH', 'triggerNetSwitch failed: $e');
      }
    });
  }

  /// On core ready: push persisted auto-switch config (enabled flag +
  /// lastUserProxyId) into lux_core so the state machine has the right
  /// baseline from the first probe cycle, sync any active captive-portal state,
  /// and run an initial startup probe.
  Future<void> _syncAutoSwitchOnReady() async {
    if (coreManager == null) return;
    final enabled = await readAutoSwitchEnabled();
    final stayConnected = await readStayConnectedEnabled();
    final backupMode = await readBackupMode();
    final backupProxyIds = await readBackupProxyIds();
    final lastId = await readLastUserProxyId();
    try {
      await coreManager!.setNetSwitchEnabled(enabled);
      await coreManager!.syncNetSwitchConfig(
        lastId,
        stayConnected: stayConnected,
        backupMode: backupMode,
        backupProxyIds: backupProxyIds,
      );
    } catch (e) {
      appLog('AUTO-SWITCH', 'startup config sync failed: $e');
      return;
    }
    try {
      final status = await coreManager!.getNetSwitchStatus();
      if (mounted) {
        final appState = Provider.of<AppStateModel>(context, listen: false);
        final isCaptive = status['state'] == 'captive_portal' &&
            appState.userWantsRunning;
        appState.pausedForCaptivePortal = isCaptive;
        if (isCaptive) {
          appState.captivePortalUrl =
              (status['captivePortalUrl'] ?? status['portalUrl']) as String?;
          appState.updateIsStarted(false);
          _refreshTray();
        }
      }
    } catch (e) {
      appLog('AUTO-SWITCH', 'startup status sync failed: $e');
    }
    _scheduleAutoSwitchTrigger('startup');
  }

  /// Watchdog — restarts the core if it stopped unexpectedly while the user
  /// wanted it running. Runs every 30 seconds.
  Future<void> _watchdog() async {
    if (!mounted ||
        _explicitExitRequested ||
        coreManager == null ||
        coreManager!.isExiting ||
        !isCoreReady.value) {
      return;
    }
    final appState = Provider.of<AppStateModel>(context, listen: false);
    await _watchdogController.tick(coreManager!, appState);
  }

  void _cancelAllTimers() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _telemetryBlackboxTimer?.cancel();
    _telemetryBlackboxTimer = null;
    _telemetryHeartbeatTimer?.cancel();
    _telemetryHeartbeatTimer = null;
    _telemetryConnTimer?.cancel();
    _telemetryConnTimer = null;
    _telemetryStartupFlushTimer?.cancel();
    _telemetryStartupFlushTimer = null;
    _autoSwitchDebounce?.cancel();
    _autoSwitchDebounce = null;
    coreManager?.cancelNetworkTimers();
  }

  /// First-core-ready startup path. Normally just runs [initClient]
  /// (auto-launch + auto-connect). On a shared/community computer the user may
  /// opt in to clearing saved proxy passwords and being prompted for fresh
  /// credentials before connecting; this runs that flow exactly once per
  /// process, before any auto-connect, and never on tray restore, watchdog
  /// restart, or sleep/wake (later [isCoreReady] transitions take the normal
  /// path because [_handledLoginCredsPrompt] is already set).
  /// Reads and clears the post-update relaunch marker exactly once per process.
  /// Both [_init] (for the `-auto_start` decision) and [_runStartupConnectFlow]
  /// (for the prompt decision) call this; the first call consumes the prefs
  /// marker and caches the boolean so both observe the identical value.
  Future<bool> _consumePostUpdateRelaunchOnce() async {
    if (_consumedPostUpdateRelaunch) return _isPostUpdateRelaunch;
    _consumedPostUpdateRelaunch = true;
    try {
      _isPostUpdateRelaunch = await consumeRecentPostUpdateRelaunch();
    } catch (e) {
      appLog('LOGIN-CREDS', 'failed to consume post-update relaunch marker: $e');
      _isPostUpdateRelaunch = false;
    }
    return _isPostUpdateRelaunch;
  }

  Future<void> _runStartupConnectFlow() async {
    final mgr = coreManager;

    // Only the first core-ready in this process can trigger the creds prompt.
    if (!_handledLoginCredsPrompt) {
      _handledLoginCredsPrompt = true;
      try {
        final localMode = await readPromptCredsOnLoginMode();
        final policyStatus = mgr != null
            ? await mgr.getPolicyStatus()
            : PolicyStatus.unmanaged;
        final mode = effectivePromptCredsOnLoginMode(
          localPrefsMode: localMode,
          machinePolicy: policyStatus.managed ? policyStatus.policy : null,
          isAdmin: policyStatus.isAdmin,
        );
        final autoLaunch = await readAutoLaunch();
        final isPostUpdateRelaunch = await _consumePostUpdateRelaunchOnce();
        final lastSessionId = await readLastPromptedOsSessionId();
        // Upgrade migration: a user who enabled promptCredsOnLogin on an early
        // beta (v1.50.172/173) set it in lux_prefs.json before the core
        // `Setting.promptCredsOnLogin` field existed in config.json. Best-effort
        // mirror the prefs mode into core config once on startup so Go's
        // AutoStartOnBoot and the Windows LuxCoreService pick it up on the next
        // boot without the user having to re-toggle the setting. A
        // promptCredsOnLogin-only change is NOT a mode change, so saveSetting
        // never starts a stopped core (see CoreManager.saveSetting).
        if (mgr != null) {
          try {
            final setting = await mgr.getSetting();
            if (setting.promptCredsOnLogin != mode) {
              await mgr.setSetting(setting.copyWith(promptCredsOnLogin: mode));
              appLog('LOGIN-CREDS',
                  'synced promptCredsOnLogin prefs mode "$mode" into core config');
            }
          } catch (_) {}
        }
        if (mgr != null &&
            shouldPromptCredsOnLaunch(
              mode: mode,
              isLaunchFromStartUp: widget.isLaunchFromStartUp,
              autoLaunchEnabled: autoLaunch,
              isPostUpdateRelaunch: isPostUpdateRelaunch,
              currentOsSessionId: policyStatus.osSessionId,
              lastPromptedOsSessionId: lastSessionId,
            )) {
          final opened = await _promptForFreshCredentialsOnLaunch(
            mgr,
            osSessionId: policyStatus.osSessionId,
          );
          if (opened) {
            // A prompt was opened — skip auto-connect this launch and wait for
            // the user to sign in. We still run setAutoLaunch so the OS login
            // item stays consistent.
            await setAutoLaunch(mgr);
            return;
          }
          // No proxy qualified for prompting (e.g. only direct/shadowsocks or
          // no-auth proxies). Mark this OS session as handled and fall through
          // to the normal initClient / auto-connect path instead of leaving Lux idle.
          if (policyStatus.osSessionId.isNotEmpty) {
            await writeLastPromptedOsSessionId(policyStatus.osSessionId);
          }
        }
      } catch (e) {
        // Never let the shared-computer flow block normal startup: fall through
        // to the unchanged initClient path on any error.
        appLog('LOGIN-CREDS', 'startup creds prompt failed, continuing: $e');
      }
    }

    // Unchanged existing path.
    await initClient(mgr);
    // If autoConnect fires, mark user intent so watchdog knows to keep it running.
    if (!mounted) return;
    final v = await readAutoConnect();
    if (v && mounted) {
      Provider.of<AppStateModel>(context, listen: false).userWantsRunning = true;
    }
    // Sync app state with core's actual status on launch (e.g. Windows
    // LuxCoreService -auto_start already connected before Flutter attached).
    // Kept on this normal path so it never re-arms userWantsRunning/isStarted
    // concurrently with the shared-computer creds prompt.
    try {
      final started = await mgr?.getIsStarted() ?? false;
      if (mounted && started) {
        final state = Provider.of<AppStateModel>(context, listen: false);
        state.updateIsStarted(true);
        state.userWantsRunning = true;
        _refreshTray();
      }
    } catch (_) {}
  }

  /// Shared/community-computer flow: clear every proxy's saved password, stop
  /// the core if it already started (e.g. Windows `LuxCoreService -auto_start`
  /// connected before Flutter attached) so traffic never flows under the
  /// previous user's credentials, then bring Lux to the front and open the
  /// credentials prompt. Best-effort per proxy so one failure never blocks the
  /// rest.
  ///
  /// Returns true when a credential prompt was opened (so the caller must skip
  /// auto-connect), false when no proxy qualified for prompting (so the caller
  /// falls through to the normal initClient / auto-connect path).
  Future<bool> _promptForFreshCredentialsOnLaunch(
    CoreManager mgr, {
    String osSessionId = '',
  }) async {
    // Reconnect after sign-in only if auto-connect is on, matching the normal
    // launch behaviour. Resolved up front so the injectable helper's openPrompt
    // callback can pass it to the credential dialog.
    final startAfterSave = await readAutoConnect().catchError((_) => false);
    // Ensure watchdog does not auto-resume under old intent while we wait for
    // the user to sign in.
    mgr.appState.userWantsRunning = false;

    final result = await executeStartupCredentialPrompt(
      getManagerStatus: () => mgr.getManagerStatus(),
      manualStop: () => mgr.manualStop(),
      getProxyList: () async {
        final list = await mgr.getProxyList();
        return (
          proxies: list.proxies
              .map((p) => StartupProxyInfo(
                    id: p.id,
                    type: p.type,
                    username: p.username,
                    hasInlinePassword:
                        p.password != null && p.password!.isNotEmpty,
                  ))
              .toList(),
          selectedId: list.id,
        );
      },
      hasStoredPassword: (id) => mgr.hasStoredPassword(id),
      resetProxyPassword: (id) => mgr.resetProxyPasswordSafe(id),
      readPendingIds: readPromptCredsPendingIds,
      writePendingIds: writePromptCredsPendingIds,
      openPrompt: (promptIds) async {
        // Bring Lux to the foreground even when launched via launch_from_startup,
        // because the user must sign in before anything connects.
        try {
          await windowManager.show();
          await windowManager.focus();
        } catch (_) {}
        final saved = await _handleCredentialExpired(
          promptIds,
          startAfterSave: startAfterSave,
          clearUsernameForReauth: true,
        );
        if (saved && osSessionId.isNotEmpty) {
          await writeLastPromptedOsSessionId(osSessionId);
        }
      },
      log: (m) => appLog('LOGIN-CREDS', m),
    );
    return result.opened;
  }

  /// When proxy credentials expire / stop authenticating and ALL proxies are
  /// exhausted (the Go side already tried switching to each one), bring the
  /// window to front and open the proxy edit dialog focused on the password
  /// field so the user can retype it. A grace timer disconnects if ignored.
  Future<bool> _handleCredentialExpired(
    List<String> proxyIds, {
    bool startAfterSave = false,
    bool clearUsernameForReauth = false,
  }) async {
    if (proxyIds.isEmpty) return false;
    if (_credentialDialogOpen) return false;
    _credentialDialogOpen = true;
    var saved = false;
    try {
      await windowManager.show();
      await windowManager.focus();
      if (!mounted || coreManager == null) return false;

      final proxyId = proxyIds.first;

      // Grace period: auto-disconnect after 5 minutes if left unanswered, so we
      // don't keep hammering the proxy with a bad password.
      bool answered = false;
      final graceTimer = Timer(const Duration(minutes: 5), () {
        if (!answered && mounted) {
          coreManager?.manualStop();
          appLog('CRED-EXPIRY', 'grace period elapsed — stopped core');
        }
      });

      try {
        final detail = await coreManager!.getProxyDetail(proxyId);
        if (!mounted) return false;
        final isRestricted =
            Provider.of<AppStateModel>(context, listen: false)
                .isRestrictedStandardUser;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => ProxyEditDialog(
            coreManager: coreManager!,
            initialValue: detail,
            focusPasswordForReauth: true,
            clearUsernameForReauth: clearUsernameForReauth,
            credentialsOnly: isRestricted,
            // Validate the freshly-saved credentials via testProxyDelayDetailed
            // so only genuine 407 auth failures blame the password, while
            // network/PAC outages report an honest unreachable message and
            // untrusted SSL-bump CAs don't falsely accuse the password.
            reconnectAfterSave: () async {
              final mgr = coreManager;
              if (mgr == null) return;
              // Probe BEFORE starting the core. testProxyDelayDetailed
              // (GET /proxies/delay/{id}) dials the proxy directly in the Go
              // core and does not require manager.GetIsStarted(), so it
              // validates the just-saved credentials even while the core is
              // stopped. Probing first guarantees a wrong password followed by
              // Cancel never starts the tunnel or leaves userWantsRunning set.
              // The core's updateProxy already applied the new credentials;
              // give it a beat to settle, then probe.
              await Future.delayed(const Duration(milliseconds: 400));
              final res = await mgr.testProxyDelayDetailed(proxyId);
              if (res.delay < 0 && !res.certError) {
                if (isProxyAuthError(res.error)) {
                  throw const ReauthFailed();
                }
                throw ReauthUnreachable(res.error);
              }
              // Probe passed. Startup sign-in flow: the launch flow stopped the
              // core so no traffic flowed under the previous user. When
              // auto-connect is on, bring the core back up with the
              // just-saved credentials now that they are known good. On a
              // manual-connect setup startAfterSave is false and the core
              // stays stopped until the user connects.
              if (startAfterSave) {
                final started =
                    await mgr.getIsStarted().catchError((_) => false);
                if (!started) {
                  mgr.appState.userWantsRunning = true;
                  await mgr.start();
                }
              }
            },
            onSaved: () {
              answered = true;
              saved = true;
              // Credentials saved: drop this proxy from the persisted pending
              // set so a later launch does not needlessly re-prompt for it.
              unawaited(removePromptCredsPendingId(proxyId));
              // Credentials saved and (when startAfterSave) the core was started
              // in reconnectAfterSave above. Sync app state and the tray so the
              // UI reflects the running core. On a cancel/close without save,
              // onSaved never fires, so the core stays stopped.
              if (!startAfterSave) return;
              final mgr = coreManager;
              if (mgr == null) return;
              try {
                mgr.appState.userWantsRunning = true;
                if (mounted) {
                  mgr.appState.updateIsStarted(true);
                }
                _refreshTray();
              } catch (e) {
                appLog('LOGIN-CREDS',
                    'failed to sync state after credential save: $e');
              }
            },
          ),
        );
      } finally {
        answered = true;
        graceTimer.cancel();
      }
      return saved;
    } finally {
      _credentialDialogOpen = false;
    }
  }

  Future<void> _reportStartupTelemetry(AppStateModel appState) async {
    final mgr = coreManager;
    if (mgr == null) return;
    try {
      final setting = await mgr.getSetting();
      final idStatus = mgr.lastAppIdentityStatus;
      final appId = idStatus?.enabled ?? setting.sendAppIdentity;
      final findProc = idStatus?.findTcpProcess ??
          ((setting.shouldFindProcess ?? false) || setting.sendAppIdentity);
      final luxToken = idStatus?.luxTokenLoaded ?? false;
      telem.setTelemetryProxyPort(setting.localServerPort);
      if (_reportedAppStart) return;
      _reportedAppStart = true;

      if (telem.telemetryLevel == telem.TelemetryLevel.off) return;
      final elevated = await mgr.isCoreAdmin().catchError((_) => false);
      final proxies = await mgr.getProxyList().catchError(
            (_) => ProxyList([], ''),
          );
      final rules = await mgr.getCustomizedRules().catchError(
            (_) => <CustomizedRuleItem>[],
          );
      final beta = await readBetaUpdatesEnabled().catchError((_) => false);
      final modeStr = setting.mode == ProxyMode.tun
          ? 'tun'
          : setting.mode == ProxyMode.system
              ? 'system'
              : 'mixed';
      telem.telemetryOp(
        'app-start',
        'mode=$modeStr elevated=$elevated channel=${beta ? "beta" : "stable"} '
            'proxies=${proxies.proxies.length} rules=${rules.length} '
            'appId=$appId findProc=$findProc luxToken=$luxToken',
        extra: {
          'mode': modeStr,
          'elevated': elevated,
          'channel': beta ? 'beta' : 'stable',
          'proxies': proxies.proxies.length,
          'rules': rules.length,
          'appId': appId,
          'findProc': findProc,
          'luxToken': luxToken,
          if (Platform.isWindows) 'limited': appState.windowsLimitedMode,
        },
      );
      // Flush startup snapshot shortly after core settles so installs/versions
      // appear promptly instead of waiting 60 seconds.
      _telemetryStartupFlushTimer?.cancel();
      _telemetryStartupFlushTimer = Timer(const Duration(seconds: 10), () {
        unawaited(telem.flushTelemetry());
      });
    } catch (_) {}
  }

  Future<void> _scanBlackboxForTelemetry() async {
    if (homeDir.isEmpty || telem.telemetryLevel == telem.TelemetryLevel.off) {
      return;
    }
    await telem.forwardBlackboxIncidents(
      homeDir,
      readWatermark: readLastBlackboxTelemetryAt,
      writeWatermark: writeLastBlackboxTelemetryAt,
      initialLookback: const Duration(hours: 6),
    );
    await telem.forwardRecentDiagnosticLogs(homeDir);
  }

  Future<void> _emitTelemetryHeartbeat() async {
    final mgr = coreManager;
    if (mgr == null ||
        !mounted ||
        _explicitExitRequested ||
        mgr.isExiting ||
        !isCoreReady.value ||
        telem.telemetryLevel == telem.TelemetryLevel.off) {
      return;
    }
    try {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      final setting = await mgr.getSetting();
      final elevated = await mgr.isCoreAdmin().catchError((_) => false);
      final modeStr = setting.mode == ProxyMode.tun
          ? 'tun'
          : setting.mode == ProxyMode.system
              ? 'system'
              : 'mixed';
      final uptimeHours = DateTime.now().difference(_appStartedAt).inHours;
      telem.telemetryOp(
        'heartbeat',
        'uptime=${uptimeHours}h connected=${appState.isStarted} mode=$modeStr elevated=$elevated',
        extra: {
          'uptimeHours': uptimeHours,
          'connected': appState.isStarted,
          'mode': modeStr,
          'elevated': elevated,
        },
      );
    } catch (_) {}
  }

  Future<void> _sampleConnectionsForTelemetry() async {
    final mgr = coreManager;
    if (mgr == null ||
        !mounted ||
        _explicitExitRequested ||
        mgr.isExiting ||
        !isCoreReady.value ||
        telem.telemetryLevel != telem.TelemetryLevel.full) {
      return;
    }
    final appState = Provider.of<AppStateModel>(context, listen: false);
    if (!appState.isStarted) return;

    WebSocketChannel? channel;
    try {
      channel = await mgr.getConnectionsChannel();
      await channel.ready.timeout(const Duration(seconds: 4));
      final raw = await channel.stream.first.timeout(const Duration(seconds: 4));
      if (raw is! String) return;
      final decoded = json.decode(raw);
      final List<dynamic> connList;
      if (decoded is List) {
        connList = decoded;
      } else if (decoded is Map && decoded['connections'] is List) {
        connList = decoded['connections'] as List;
      } else {
        return;
      }
      for (final item in connList) {
        if (item is! Map) continue;
        final meta = item['metadata'] as Map? ?? const {};
        final domain = item['domain']?.toString() ?? '';
        final destPort = meta['destinationPort']?.toString() ?? '';
        final rawHost = meta['host']?.toString() ?? '';
        final rawIp = meta['destinationIP']?.toString() ?? '';
        final dest = domain.isNotEmpty
            ? (domain.contains(':') || destPort.isEmpty
                ? domain
                : '$domain:$destPort')
            : rawHost.isNotEmpty
                ? (destPort.isEmpty ? rawHost : '$rawHost:$destPort')
                : (rawIp.isEmpty
                    ? ''
                    : (destPort.isEmpty ? rawIp : '$rawIp:$destPort'));
        if (dest.isEmpty) continue;

        final ruleObj = item['rule'] as Map? ?? const {};
        final ruleType =
            (ruleObj['ruleType'] ?? ruleObj['type'] ?? '').toString();
        final rulePayload = (ruleObj['payload'] ?? '').toString();
        final ruleStr = rulePayload.isEmpty
            ? ruleType
            : (ruleType.isEmpty ? rulePayload : '$ruleType,$rulePayload');

        String outcome = (ruleObj['policy'] ?? item['proxy'] ?? '').toString();
        if (outcome.isEmpty && item['chains'] is List) {
          final chains = item['chains'] as List;
          if (chains.isNotEmpty) outcome = chains.first.toString();
        }
        if (outcome.isEmpty) outcome = 'PROXY';

        telem.telemetryConn(dest, ruleStr, outcome);
      }
    } catch (_) {
      // Sampling is strictly best-effort and must never affect app behavior.
    } finally {
      try {
        await channel?.sink.close();
      } catch (_) {}
    }
  }

  Future<AppExitResponse> _handleExitRequest() {
    return decideAppExitResponse(
      isWindows: Platform.isWindows,
      isMacOS: Platform.isMacOS,
      explicitExitRequested: _explicitExitRequested,
      isPreventClose: () => windowManager.isPreventClose(),
      hideToTray: () async {
        await windowManager.hide();
        await windowManager.setSkipTaskbar(true);
      },
      flushTelemetry: () => telem
          .flushTelemetry(stopTimer: true)
          .timeout(const Duration(seconds: 3), onTimeout: () {}),
      safeExitCore: () async {
        _cancelAllTimers();
        notifier.suppressDuringShutdown();
        await coreManager?.safeExit();
      },
    );
  }

  @override
  void dispose() {
    _cancelAllTimers();
    _connectivitySub?.cancel();
    _eventChannelSub?.cancel();
    coreManager?.certPrompt.removeListener(_onCertPrompt);
    coreManager?.dispose();
    _appStateForTray?.removeListener(_onAppStateChanged);
    updateStateNotifier.removeListener(_onUpdateStateChanged);
    if (notifier.onUpdateNotificationTap == _handleUpdateNotificationTap) {
      notifier.onUpdateNotificationTap = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    trayManager.removeListener(this);
    windowManager.removeListener(this);
    powerMonitor.removeListener(this);
    _listener.dispose();
    super.dispose();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    super.didChangeLocales(locales);
    unawaited(() async {
      final pref = await readLocale();
      if (!mounted || pref.trim().toLowerCase() != 'system') return;
      final sysTag = (locales != null && locales.isNotEmpty)
          ? locales.first.toLanguageTag()
          : null;
      final nextLocale = convertLocale('system', systemLocaleOverride: sysTag);
      Provider.of<AppStateModel>(context, listen: false).updateLocale(nextLocale);
      _refreshTray();
    }());
  }

  @override
  void onTrayIconMouseDown() {
    windowManager.setSkipTaskbar(false);
    windowManager.show();
    windowManager.focus();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    final key = menuItem.key ?? '';

    if (key == 'open_dashboard') {
      if (_quickEditMode) {
        setState(() => _quickEditMode = false);
        await windowManager.setSize(const Size(800, 650));
        await windowManager.center();
      }
      await windowManager.setSkipTaskbar(false);
      await windowManager.show();
      await windowManager.focus();
    } else if (key == 'check_updates') {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      if (appState.isRestrictedStandardUser) return;
      await windowManager.setSkipTaskbar(false);
      await windowManager.show();
      await windowManager.focus();
      try {
        final cachedInfo = updateStateNotifier.value.updateInfo;
        final cached =
            (cachedInfo != null && cachedInfo.hasUpdate) ? cachedInfo : null;
        final info = cached ?? await checkForUpdate();
        if (!mounted) return;
        if (info != null && info.hasUpdate) {
          await writePendingUpdateVersion(info.latestVersion);
          if (mounted) await showUpdateConfirmDialog(context, info);
        } else {
          await writePendingUpdateVersion(null);
          await writeLastNotifiedUpdateVersion(null);
          if (mounted) notifier.show(tl(context, 'You are up to date'));
        }
      } catch (e) {
        if (mounted && !isTransientCoreConnectionError(e)) {
          notifier.show(
            '${tl(context, 'Update check failed')}: ${extractErrorMessage(e)}',
          );
        }
      }
    } else if (key == 'connect') {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      coreManager?.cancelNetworkTimers();
      appState.pausedForNoNetwork = false;
      appState.pausedForCaptivePortal = false;
      appState.userWantsRunning = true;
      try {
        await coreManager?.start();
        if (mounted) {
          appState.updateIsStarted(true);
        }
      } on CoreElevationCancelledError catch (e) {
        appState.userWantsRunning = false;
        notifier.show(e.message);
      } catch (e) {
        appLog('CORE', 'tray connect failed: $e');
        notifier.show(extractErrorMessage(e));
      }
      _refreshTray();
    } else if (key == 'disconnect') {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      _autoSwitchDebounce?.cancel();
      appState.pausedForNoNetwork = false;
      appState.pausedForCaptivePortal = false;
      appState.userWantsRunning = false;
      await coreManager?.manualStop();
      _refreshTray();
    } else if (key.startsWith('proxy_select_')) {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      if (!appState.allowProxySwitching) return;
      // Switch to selected proxy
      final proxyId = key.replaceFirst('proxy_select_', '');
      try {
        await coreManager?.selectProxy(proxyId);
      } catch (e) {
        appLog('CORE', 'tray proxy select failed: $e');
        notifier.show(extractErrorMessage(e));
      }
      _refreshTray();
    } else if (key.startsWith('proxy_edit_')) {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      if (appState.isRestrictedStandardUser && coreManager != null) {
        final proxyId = key.replaceFirst('proxy_edit_', '');
        try {
          await windowManager.show();
          await windowManager.focus();
          final detail = await coreManager!.getProxyDetail(proxyId);
          if (!mounted || detail == null) return;
          await showDialog<void>(
            context: context,
            builder: (_) => ProxyEditDialog(
              coreManager: coreManager!,
              initialValue: detail,
              credentialsOnly: true,
              onSaved: _refreshTray,
            ),
          );
        } catch (e) {
          debugPrint('Restricted proxy edit error: $e');
        }
        return;
      }
      // Show native Swift floating panel near menubar
      if (Platform.isMacOS && coreManager != null) {
        try {
          final proxyList = await coreManager!.getProxyList();
          // Build a simple list with credentials for the native panel
          final proxiesWithCreds = <Map<String, dynamic>>[];
          for (final p in proxyList.proxies) {
            if (p.type == 'direct') continue;
            final detail = await coreManager!.getProxyDetail(p.id);
            proxiesWithCreds.add({
              'id': p.id,
              'name': p.name,
              'username': detail?.raw['username'] ?? '',
              'password': detail?.password ?? '',
              'passwordMode': detail?.raw['passwordMode'] ?? 'persistent',
              'ttlMinutes': detail?.raw['passwordTTLMinutes'] ?? 60,
            });
          }
          await _quickEditChannel.invokeMethod('showNearMenubar', {
            'proxies': proxiesWithCreds,
            'selectedId': proxyList.id,
          });
        } catch (e) {
          debugPrint('Native quick edit error: $e');
        }
      }
    } else if (key == 'exit_app') {
      final appState = Provider.of<AppStateModel>(context, listen: false);
      if (appState.isQuitLocked) return;
      _explicitExitRequested = true;
      _cancelAllTimers();
      notifier.suppressDuringShutdown();
      await _clearCredentialsIfPolicyRequires(
        appState,
        isLogoffOrUserSwitch: false,
      );
      await telem
          .flushTelemetry(stopTimer: true)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      await coreManager?.exitCore();
      exit(0);
    }
  }

  @override
  onPowerMonitorSleep() async {
    final epoch = ++_powerEpoch;
    _isSystemSleeping = true;
    if (Platform.isMacOS) {
      try {
        var isFullScreen = await windowManager.isFullScreen();
        if (isFullScreen) {
          await windowManager.setFullScreen(false);
        }
      } catch (_) {}
    }
    if (coreManager == null || !mounted) {
      return;
    }
    final appState = Provider.of<AppStateModel>(context, listen: false);
    try {
      var isStarted = await coreManager!.getIsStarted();
      if (!isStarted) {
        return;
      }
      final setting = await coreManager!.getSetting();
      if (setting.mode == ProxyMode.tun || setting.mode == ProxyMode.mixed) {
        coreManager!.cancelNetworkTimers();
        needRestart = true;
        final stopFuture = coreManager!.stop().catchError((Object e) {
          appLog(
            'POWER',
            'stop on sleep failed: ${CoreManager.formatCoreError(e)}',
          );
        });
        _sleepStopFuture = stopFuture;
        try {
          await stopFuture;
        } finally {
          if (identical(_sleepStopFuture, stopFuture)) {
            _sleepStopFuture = null;
          }
        }
        if (mounted && epoch == _powerEpoch) {
          appState.updateIsStarted(false);
        }
      }
    } catch (e) {
      appLog('POWER', 'sleep check failed: ${CoreManager.formatCoreError(e)}');
      if (appState.userWantsRunning && appState.isStarted) {
        needRestart = true;
      }
    }
  }

  @override
  onPowerMonitorWokeUp() async {
    if (coreManager == null) {
      _isSystemSleeping = false;
      return;
    }
    ++_powerEpoch;
    try {
      final pendingSleep = _sleepStopFuture;
      if (pendingSleep != null) {
        try {
          await pendingSleep;
        } catch (_) {}
      }
      if (!mounted) return;
      final appState = Provider.of<AppStateModel>(context, listen: false);
      final wasNeedRestart = needRestart;
      needRestart = false;
      await handlePowerWake(
        coreManager: coreManager!,
        appState: appState,
        needRestart: wasNeedRestart,
        onNoConnection: () {
          if (buildContext != null) {
            notifier.show(tr().noConnectionMsg);
          }
        },
      );
      // Wake is the highest-value trigger for auto-switch: laptop closed at
      // home, opened at the office (or vice versa).
      _scheduleAutoSwitchTrigger('wake');
    } finally {
      _isSystemSleeping = false;
    }
  }

  @override
  onPowerMonitorShutdown() {
    resetSystemProxy();
  }

  Future<void> _clearCredentialsIfPolicyRequires(
    AppStateModel appState, {
    required bool isLogoffOrUserSwitch,
  }) async {
    final mgr = coreManager;
    if (mgr == null) return;
    try {
      final localMode = await readPromptCredsOnLoginMode();
      final policy = appState.policyStatus.managed
          ? appState.policyStatus.policy
          : await readLocalMachinePolicy();
      final effectiveMode = effectivePromptCredsOnLoginMode(
        localPrefsMode: localMode,
        machinePolicy: policy,
        isAdmin: appState.policyStatus.isAdmin,
      );
      final shouldClear = shouldClearCredsForPolicy(
        machinePolicy: policy,
        effectiveMode: effectiveMode,
        isAdmin: appState.policyStatus.isAdmin,
        isLogoffOrUserSwitch: isLogoffOrUserSwitch,
      );
      if (shouldClear) {
        await mgr.clearHttpSocksCredentials(
          clearUsername: effectiveMode != 'off',
        );
      }
    } catch (e) {
      appLog('POLICY', 'credential clear check failed: $e');
    }
  }

  @override
  onPowerMonitorUserChanged() async {
    if (coreManager == null) {
      return;
    }
    var stopped = false;
    try {
      var isStarted = await coreManager!.getIsStarted();
      if (isStarted) {
        stopped = true;
        await coreManager!.manualStop();
      }
      if (mounted) {
        final appState = Provider.of<AppStateModel>(context, listen: false);
        await _clearCredentialsIfPolicyRequires(
          appState,
          isLogoffOrUserSwitch: true,
        );
      }
    } catch (e) {
      appLog('POWER', 'stop on user change failed: ${CoreManager.formatCoreError(e)}');
    } finally {
      if (stopped && mounted) {
        Provider.of<AppStateModel>(context, listen: false)
            .updateIsStarted(false);
        unawaited(_refreshTray());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (coreError != null && !isCoreReady.value) {
      if (coreError is CoreRunError) {
        final canFallbackToSystem = (Platform.isWindows &&
                (coreManager?.coreProcess?.needElevate == true ||
                    coreError is CoreElevationCancelledError)) ||
            (Platform.isMacOS && coreManager?.coreProcess != null);
        return CoreRunErrorHandler(
          errorDetail: coreError as CoreRunError,
          onRetry: _launchCore,
          onFallbackToSystemMode:
              canFallbackToSystem ? _fallbackToSystemMode : null,
        );
      }
      throw coreError;
    }
    if (coreManager == null || !isCoreReady.value) {
      final mgr = coreManager;
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppProgressIndicator(),
              if (Platform.isWindows && mgr != null)
                ValueListenableBuilder<bool>(
                  valueListenable: mgr.waitingForWindowsUac,
                  builder: (_, waitingForUac, __) {
                    if (!waitingForUac) return const SizedBox.shrink();
                    return const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: TText(
                        'Waiting for administrator permission...',
                        style: TextStyle(fontSize: 13),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      );
    }
    if (_quickEditMode) {
      return QuickEditWindow(
        coreManager: coreManager!,
        onDone: () async {
          setState(() => _quickEditMode = false);
          // Restore full window size and hide back to tray
          await windowManager.setSize(const Size(800, 650));
          await windowManager.center();
          await windowManager.hide();
          await windowManager.setSkipTaskbar(true);
          _refreshTray();
        },
      );
    }
    return Dashboard(
      homeDir,
      baseUrl,
      urlStr,
      coreManager!,
      contentMessengerKey: _dashboardMessengerKey,
    );
  }
}
