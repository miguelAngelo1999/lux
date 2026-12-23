import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/util/app_log.dart';
import 'package:lux/util/elevate.dart';
import 'package:lux/util/network_recovery.dart';
import 'package:lux/util/process_manager.dart';
import 'package:lux/util/proxy_env.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../tr.dart';
import '../util/cert_trust.dart';
import '../util/notifier.dart';
import '../util/telemetry.dart' as telem;
import '../util/utils.dart';
import 'core_config.dart';
import 'policy_config.dart';

Future<int> findAvailablePort(int startPort, int endPort) async {
  for (int port = startPort; port <= endPort; port++) {
    try {
      final serverSocket = await ServerSocket.bind("127.0.0.1", port);
      await serverSocket.close();
      return port;
    } catch (e) {
      // Port is not available
    }
  }
  throw Exception('No available port found in range $startPort-$endPort');
}

/// Must be top-level function
Map<String, dynamic> _parseAndDecode(String response) {
  return jsonDecode(response) as Map<String, dynamic>;
}

Future<Map<String, dynamic>> parseJson(String text) {
  return compute(_parseAndDecode, text);
}

/// Returns true ONLY when [error] clearly indicates proxy authentication failed
/// (e.g. HTTP 407 Proxy Authentication Required or SOCKS5 credential rejection).
/// Generic HTTP 403/405 policy blocks, x509 "unknown authority" errors, and OS
/// "permission denied" errors MUST NOT be misclassified as wrong password.
bool isProxyAuthError(String error) {
  final lower = error.toLowerCase();
  if (lower.isEmpty) return false;
  return error.contains('407') ||
      lower.contains('authentication required') ||
      lower.contains('proxy authentication') ||
      lower.contains('need auth') ||
      lower.contains('auth failed') ||
      lower.contains('rejected username/password') ||
      lower.contains('invalid credentials');
}

/// Trims whitespace and prepends `http://` if the user typed a bare PAC URL
/// such as `wpad/wpad.dat` or `10.60.0.1/proxy.pac`.
String normalizePacUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (!trimmed.contains('://')) return 'http://$trimmed';
  return trimmed;
}

class CoreManager {
  final String token;
  final ProcessManager? coreProcess;
  final String baseUrl;

  final Function onReady;
  final AppStateModel appState;
  final Future<List<ConnectivityResult>> Function() _checkConnectivity;
  final Duration _disconnectDebounce;
  final Duration _resumeDebounce;
  final Duration _resumeRetryDelay;
  final Duration _offlineRecheckInterval;
  final Duration _pingTimeout;
  final Duration _pingRetryDelay;
  final bool _isWindows;
  bool get isWindows => _isWindows;
  final bool _isMacOS;
  bool get isMacOS => _isMacOS;
  final Future<ProxyMode> Function() _readProxyMode;
  final Future<bool> Function() _readServiceDeclined;
  final Future<void> Function(bool) _writeServiceDeclined;
  final Future<bool> Function() _readMacElevationDeclined;
  final Future<void> Function(bool) _writeMacElevationDeclined;
  final Future<bool> Function() _isMacSudoersConfigured;
  final VoidCallback? onConnectionStateChanged;
  final void Function(String msg)? _showNotification;

  final dio = Dio();
  /// Dedicated lightweight Dio client for `/ping` and `/manager` health probes
  /// so heavy or slow requests (start, check-cert, detect, proxy selection)
  /// can never saturate the connection pool and falsely trigger the watchdog.
  final _healthDio = Dio();
  var needRestart = false;
  bool _isRestartingCore = false;
  bool get isRestartingCore => _isRestartingCore;
  bool _isStartingCore = false;
  bool get isStartingCore => _isStartingCore;
  bool _isStoppingCore = false;
  bool get isStoppingCore => _isStoppingCore;
  bool _isExiting = false;
  bool get isExiting => _isExiting;

  /// True only while an interactive Windows UAC prompt is actively expected
  /// during startup (never set on the zero-UAC `LuxCoreService` fast path).
  final ValueNotifier<bool> waitingForWindowsUac = ValueNotifier<bool>(false);

  /// Incremented whenever the core daemon restarts or proxy mode changes so
  /// widgets like AppBottomBar can refresh mode badges and reconnect sockets.
  final ValueNotifier<int> coreGeneration = ValueNotifier<int>(0);

  /// Incremented whenever runtime CA trust (`proxy_ca_bundle.pem` + session env
  /// vars) is verified ready so proxy cards can clear stale runtime CA badges.
  final ValueNotifier<int> caTrustGeneration = ValueNotifier<int>(0);

  /// Latest app-identity / process-lookup / X-Lux-Token status returned by
  /// `GET /setting` (updated on every `getSetting()` call).
  ({bool enabled, bool findTcpProcess, bool luxTokenLoaded})?
      lastAppIdentityStatus;

  late String baseHttpUrl;
  late String baseWsUrl;
  WebSocketChannel? _trafficChannel;
  WebSocketChannel? _runtimeStatusChannel;
  WebSocketChannel? _eventChannel;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _disconnectTimer;
  Timer? _resumeTimer;
  Timer? _pausedPollTimer;
  bool _isResuming = false;

  bool get pausedForNoNetwork => appState.pausedForNoNetwork;
  set pausedForNoNetwork(bool value) => appState.pausedForNoNetwork = value;

  bool get pausedForCaptivePortal => appState.pausedForCaptivePortal;
  set pausedForCaptivePortal(bool value) =>
      appState.pausedForCaptivePortal = value;

  bool get userWantsRunning => appState.userWantsRunning;
  set userWantsRunning(bool value) => appState.userWantsRunning = value;

  /// Returns true when [result] represents active online connectivity
  /// (`wifi`, `ethernet`, `mobile`, `vpn`, `other`, etc.).
  static bool isOnlineConnectivity(List<ConnectivityResult> result) {
    return result.isNotEmpty && !result.contains(ConnectivityResult.none);
  }

  /// Returns true when [e] is the Go core's 403 NotElevated response.
  static bool isNotElevatedError(Object e) {
    if (e is! DioException) return false;
    if (e.response?.statusCode != 403) return false;
    final data = e.response?.data;
    if (data is Map) {
      return data['code'] == coreHttpErrorNotElevatedCode;
    }
    return true;
  }

  CoreManager(
    this.baseUrl,
    this.coreProcess,
    this.token,
    this.onReady, {
    AppStateModel? appState,
    Stream<List<ConnectivityResult>>? connectivityStream,
    Future<List<ConnectivityResult>> Function()? checkConnectivity,
    Duration disconnectDebounce = const Duration(seconds: 2),
    Duration resumeDebounce = const Duration(seconds: 2),
    Duration resumeRetryDelay = const Duration(seconds: 3),
    Duration offlineRecheckInterval = const Duration(seconds: 3),
    Duration pingTimeout = const Duration(seconds: 30),
    Duration pingRetryDelay = const Duration(milliseconds: 150),
    bool? isWindowsOverride,
    bool? isMacOSOverride,
    Future<ProxyMode> Function()? readProxyModeFn,
    Future<bool> Function()? readServiceDeclinedFn,
    Future<void> Function(bool)? writeServiceDeclinedFn,
    Future<bool> Function()? readMacElevationDeclinedFn,
    Future<void> Function(bool)? writeMacElevationDeclinedFn,
    Future<bool> Function()? isMacSudoersConfiguredFn,
    this.onConnectionStateChanged,
    void Function(String msg)? showNotification,
  })  : appState = appState ?? AppStateModel(ThemeMode.light, const Locale('en')),
        _checkConnectivity =
            checkConnectivity ?? (() => Connectivity().checkConnectivity()),
        _disconnectDebounce = disconnectDebounce,
        _resumeDebounce = resumeDebounce,
        _resumeRetryDelay = resumeRetryDelay,
        _offlineRecheckInterval = offlineRecheckInterval,
        _pingTimeout = pingTimeout,
        _pingRetryDelay = pingRetryDelay,
        _isWindows = isWindowsOverride ?? Platform.isWindows,
        _isMacOS = isMacOSOverride ?? Platform.isMacOS,
        _readProxyMode = readProxyModeFn ?? readProxyMode,
        _readServiceDeclined = readServiceDeclinedFn ?? readWindowsServiceDeclined,
        _writeServiceDeclined =
            writeServiceDeclinedFn ?? writeWindowsServiceDeclined,
        _readMacElevationDeclined =
            readMacElevationDeclinedFn ?? readMacosElevationDeclined,
        _writeMacElevationDeclined =
            writeMacElevationDeclinedFn ?? writeMacosElevationDeclined,
        _isMacSudoersConfigured =
            isMacSudoersConfiguredFn ?? isSudoersConfigured,
        _showNotification = showNotification {
    baseHttpUrl = "http://$baseUrl";
    baseWsUrl = "ws://$baseUrl";
    dio.transformer = BackgroundTransformer()..jsonDecodeCallback = parseJson;
    dio.options.receiveTimeout = const Duration(seconds: 10);

    // Bypass system proxy for localhost API calls to lux_core, and raise
    // maxConnectionsPerHost above Dart's default 6 so concurrent UI/cert/PAC
    // requests never queue behind each other and cascade into 10s timeouts.
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.maxConnectionsPerHost = 32;
        client.findProxy = (uri) {
          if (uri.host == '127.0.0.1' || uri.host == 'localhost') {
            return 'DIRECT';
          }
          return HttpClient.findProxyFromEnvironment(uri);
        };
        return client;
      },
    );

    dio.interceptors.add(InterceptorsWrapper(onRequest:
        (RequestOptions options, RequestInterceptorHandler handler) async {
      final customHeaders = {
        HttpHeaders.authorizationHeader: 'Bearer $token',
      };
      options.headers.addAll(customHeaders);
      return handler.next(options);
    }));

    _healthDio.options.receiveTimeout = const Duration(seconds: 6);
    _healthDio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.maxConnectionsPerHost = 8;
        client.findProxy = (_) => 'DIRECT';
        return client;
      },
    );
    _healthDio.interceptors.add(InterceptorsWrapper(onRequest:
        (RequestOptions options, RequestInterceptorHandler handler) async {
      options.headers[HttpHeaders.authorizationHeader] = 'Bearer $token';
      return handler.next(options);
    }));

    final stream = connectivityStream ?? Connectivity().onConnectivityChanged;
    _connectivitySub = stream.listen((List<ConnectivityResult> result) {
      handleConnectivityChanged(result);
      if (kDebugMode) {
        print(result);
      }
    });
  }

  void _notify(String Function() messageBuilder, String fallback) {
    try {
      final msg = buildContext != null ? messageBuilder() : fallback;
      if (_showNotification != null) {
        _showNotification!(msg);
        return;
      }
      if (buildContext == null) return;
      notifier.show(msg);
    } catch (e) {
      debugPrint('notify error: $e');
    }
  }

  /// Cancels any pending disconnect or auto-resume debounce timers.
  void cancelNetworkTimers() {
    _disconnectTimer?.cancel();
    _disconnectTimer = null;
    _resumeTimer?.cancel();
    _resumeTimer = null;
    _pausedPollTimer?.cancel();
    _pausedPollTimer = null;
  }

  /// Releases connectivity subscription and timers.
  void dispose() {
    cancelNetworkTimers();
    _connectivitySub?.cancel();
    _connectivitySub = null;
  }

  /// Processes an OS connectivity change event.
  void handleConnectivityChanged(List<ConnectivityResult> result) {
    if (result.contains(ConnectivityResult.none)) {
      _resumeTimer?.cancel();
      _resumeTimer = null;

      if (_disconnectTimer?.isActive ?? false) {
        return;
      }
      _disconnectTimer = Timer(_disconnectDebounce, () async {
        _disconnectTimer = null;
        await _handleConfirmedDisconnect();
      });
      return;
    }

    if (isOnlineConnectivity(result)) {
      _disconnectTimer?.cancel();
      _disconnectTimer = null;

      if (pausedForNoNetwork && userWantsRunning) {
        scheduleAutoResume();
      }
    }
  }

  /// Asks lux_core whether a real Wi-Fi/Ethernet link is still up, regardless
  /// of VPNs or upstream proxies. Returns `null` when unknown (older core
  /// without `/net-switch/link`, or core unreachable) so callers fall back to
  /// trusting the OS signal.
  Future<bool?> hasPhysicalLink() async {
    try {
      final res = await _healthDio.get(
        '$baseHttpUrl/net-switch/link',
        options: Options(
          sendTimeout: const Duration(seconds: 2),
          receiveTimeout: const Duration(seconds: 2),
        ),
      );
      final data = res.data;
      if (data is Map && data['hasPhysicalLink'] is bool) {
        return data['hasPhysicalLink'] as bool;
      }
    } catch (_) {}
    return null;
  }

  /// True when the OS reports connectivity, or lux_core still sees a physical
  /// link (the OS reachability API briefly reports "none" while a VPN tears
  /// down even though the cable/Wi-Fi never dropped).
  Future<bool> _isOnlineOrHasLink() async {
    final current = await _checkConnectivity();
    if (isOnlineConnectivity(current)) return true;
    return await hasPhysicalLink() == true;
  }

  /// While paused for no network, re-check every [_offlineRecheckInterval]
  /// instead of waiting for an OS "back online" event that may never arrive
  /// (or the 20s watchdog safety net).
  void startPausedPoll() {
    if (_isExiting) return;
    if (_pausedPollTimer?.isActive ?? false) return;
    _pausedPollTimer?.cancel();
    _pausedPollTimer = Timer.periodic(_offlineRecheckInterval, (t) async {
      if (_isExiting || !pausedForNoNetwork || !userWantsRunning) {
        t.cancel();
        if (identical(_pausedPollTimer, t)) _pausedPollTimer = null;
        return;
      }
      if (_isResuming || (_resumeTimer?.isActive ?? false)) return;
      if (await _isOnlineOrHasLink()) {
        appLog('NET', 'paused-poll: network is back — auto-resuming');
        unawaited(triggerAutoResume());
      }
    });
  }

  Future<void> _handleConfirmedDisconnect() async {
    if (_isExiting) return;
    try {
      final connectivityResult = await _checkConnectivity();
      if (isOnlineConnectivity(connectivityResult)) {
        return;
      }
      final isStarted = await getIsStarted();
      if (!isStarted) {
        return;
      }
      final setting = await getSetting();
      if (setting.mode == ProxyMode.tun || setting.mode == ProxyMode.mixed) {
        if (!userWantsRunning) {
          await stop();
          appState.updateIsStarted(false);
          onConnectionStateChanged?.call();
          return;
        }
        // Do not trust the OS signal alone: a VPN tearing down (or a route
        // flap) makes it report "none" while Wi-Fi/Ethernet is still up. If
        // lux_core still sees a physical link, keep the tunnel running and
        // probe the upstream instead, so Stay-Connected can fail over to a
        // backup proxy rather than cutting every client off.
        if (await hasPhysicalLink() == true) {
          appLog('NET',
              'OS reports offline but a physical link is still up — not pausing; probing upstream');
          unawaited(triggerNetSwitch(reason: 'connectivity-change'));
          // Re-confirm shortly while the OS keeps reporting "none"; an OS
          // "online" event cancels this timer (see handleConnectivityChanged).
          _disconnectTimer?.cancel();
          _disconnectTimer = Timer(_offlineRecheckInterval, () async {
            _disconnectTimer = null;
            await _handleConfirmedDisconnect();
          });
          return;
        }
        pausedForNoNetwork = true;
        await stop();
        appState.updateIsStarted(false);
        onConnectionStateChanged?.call();
        _notify(() => tr().noConnectionMsg, 'No available network. Disconnected');
        appLog('NET', 'no connection, paused core (pausedForNoNetwork=true)');
        startPausedPoll();
      }
    } catch (e) {
      appLog('NET', 'disconnect handler error: $e');
    }
  }

  /// Debounces auto-resume for DHCP/route settling before starting the core.
  void scheduleAutoResume() {
    _resumeTimer?.cancel();
    _resumeTimer = Timer(_resumeDebounce, () async {
      _resumeTimer = null;
      await triggerAutoResume();
    });
  }

  /// Attempts to resume Lux after connectivity returns, retrying up to 2 times
  /// while DHCP/routes settle.
  Future<void> triggerAutoResume() async {
    if (_isExiting || _isResuming) return;
    if (!pausedForNoNetwork || !userWantsRunning) return;

    _isResuming = true;
    try {
      if (!await _isOnlineOrHasLink()) {
        appLog('NET', 'auto-resume skipped: still offline');
        startPausedPoll();
        return;
      }

      try {
        if (await getIsStarted()) {
          pausedForNoNetwork = false;
          appState.updateIsStarted(true);
          onConnectionStateChanged?.call();
          return;
        }
      } catch (_) {}

      const maxAttempts = 3; // initial attempt + up to 2 short retries
      for (int attempt = 1; attempt <= maxAttempts; attempt++) {
        if (!pausedForNoNetwork || !userWantsRunning) {
          appLog('NET', 'auto-resume aborted: cleared or manually stopped');
          return;
        }
        final onlineNow = await _isOnlineOrHasLink();
        if (!onlineNow) {
          appLog('NET', 'auto-resume aborted: connectivity lost');
          return;
        }

        try {
          await start();
          // Respect a manual OFF that occurred while start() was awaiting.
          if (!userWantsRunning) {
            pausedForNoNetwork = false;
            try {
              await stop();
            } catch (_) {}
            appState.updateIsStarted(false);
            onConnectionStateChanged?.call();
            return;
          }
          pausedForNoNetwork = false;
          appState.updateIsStarted(true);
          onConnectionStateChanged?.call();
          _notify(() => tr().reconnectedMsg, 'Reconnected');
          appLog('NET', 'auto-resumed core on attempt $attempt/$maxAttempts');
          // Re-probe after resume so captive portals or proxy changes on the
          // new network (e.g. airport Wi-Fi after wake) are handled promptly.
          unawaited(triggerNetSwitch(reason: 'resume'));
          return;
        } catch (e) {
          appLog('NET', 'auto-resume attempt $attempt/$maxAttempts failed: $e');
          if (attempt < maxAttempts) {
            await Future.delayed(_resumeRetryDelay);
          }
        }
      }
    } finally {
      _isResuming = false;
    }
  }

  /// User-initiated stop (UI toggle or tray menu). Clears
  /// [pausedForNoNetwork], [pausedForCaptivePortal], and [userWantsRunning]
  /// so manual OFF is always respected.
  Future<void> manualStop() async {
    cancelNetworkTimers();
    pausedForNoNetwork = false;
    pausedForCaptivePortal = false;
    userWantsRunning = false;
    await stop();
    appState.updateIsStarted(false);
    onConnectionStateChanged?.call();
    telem.telemetryOp('disconnect', 'manual stop');
  }

  /// Shared start/stop toggle used by both the header switch and the
  /// ProxiesPage status banner's Connect button.
  Future<bool> toggleConnection(bool shouldStart) async {
    appState.pausedForNoNetwork = false;
    appState.pausedForCaptivePortal = false;
    appState.userWantsRunning = shouldStart;
    cancelNetworkTimers();
    bool succeeded = false;
    try {
      if (shouldStart) {
        // Do not wrap start() in a fixed outer timeout: on Windows, switching
        // into Mixed/TUN mode may display an interactive UAC prompt that takes
        // longer than 60s (e.g. corporate admin credentials). Every
        // non-interactive network/process step inside start() has its own
        // bounded timeout.
        await start();
      } else {
        await manualStop().timeout(const Duration(seconds: 35));
      }
      succeeded = true;
    } catch (e) {
      if (e is CoreElevationCancelledError) {
        appState.userWantsRunning = false;
      }
      rethrow;
    } finally {
      bool real = succeeded ? shouldStart : false;
      try {
        real = await getIsStarted();
      } catch (_) {}
      appState.updateIsStarted(real);
      onConnectionStateChanged?.call();
    }
    return appState.isStarted;
  }

  Future<void> makeRequestUntilSuccess(String url) async {
    final stopwatch = Stopwatch()..start();
    var delayMs = 20;
    final maxDelayMs = _pingRetryDelay.inMilliseconds.clamp(20, 5000);

    while (stopwatch.elapsed < _pingTimeout) {
      try {
        final response = await dio.get(
          url,
          options: Options(
            sendTimeout: const Duration(seconds: 2),
            receiveTimeout: const Duration(seconds: 2),
          ),
        );

        if (response.statusCode == 200) {
          return;
        }
      } catch (_) {
        debugPrint("fail to connect to core, retry...");
      }
      if (stopwatch.elapsed >= _pingTimeout) {
        break;
      }
      await Future.delayed(Duration(milliseconds: delayMs));
      delayMs = (delayMs * 2).clamp(20, maxDelayMs);
    }

    throw Exception('timeout');
  }

  Future<void> ping() async {
    try {
      await makeRequestUntilSuccess('$baseHttpUrl/ping');
    } catch (e) {
      throw CoreRunError("fail to ping core: ${e.toString()}");
    }
  }

  /// Queries lux_core's `/is-admin` endpoint to check whether the running
  /// core daemon currently has elevated/administrator privileges.
  Future<bool> isCoreAdmin() async {
    try {
      final res = await dio.get(
        '$baseHttpUrl/is-admin',
        options: Options(
          sendTimeout: const Duration(seconds: 2),
          receiveTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.data is Map) {
        return res.data['isAdmin'] == true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Queries lux_core's `/runtime-detail/compat` endpoint for legacy OS
  /// compatibility metadata and any live runtime mode adaptations (such as
  /// Wintun auto-fallback to System Proxy mode on Windows 7).
  ///
  /// Returns `null` safely on older cores (404) or transient request errors.
  Future<OsCompatInfo?> getOsCompat() async {
    try {
      final res = await dio.get(
        '$baseHttpUrl/runtime-detail/compat',
        options: Options(
          sendTimeout: const Duration(seconds: 2),
          receiveTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.data is Map<String, dynamic>) {
        return OsCompatInfo.fromJson(res.data as Map<String, dynamic>);
      }
      if (res.data is Map) {
        return OsCompatInfo.fromJson(Map<String, dynamic>.from(res.data as Map));
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Fetches `/runtime-detail/compat` and stores the result on [appState].
  /// Never throws; older cores without the endpoint leave [appState.osCompat]
  /// untouched.
  Future<OsCompatInfo?> refreshOsCompat() async {
    final info = await getOsCompat();
    if (info != null) {
      appState.updateOsCompat(info);
    }
    return info;
  }

  /// Queries `GET /policy` on the Go core for machine-wide shared PC policy
  /// status. If the core is unreachable (or an older core returns 404), falls
  /// back to reading the local `policy.json` file plus [isCurrentUserOsAdmin].
  Future<PolicyStatus> getPolicyStatus() async {
    try {
      final res = await dio.get(
        '$baseHttpUrl/policy',
        options: Options(
          sendTimeout: const Duration(seconds: 2),
          receiveTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.data is Map) {
        final status =
            PolicyStatus.fromJson(Map<String, dynamic>.from(res.data as Map));
        appState.updatePolicyStatus(status);
        return status;
      }
    } catch (_) {}

    final localPolicy = await readLocalMachinePolicy();
    if (localPolicy == null) {
      appState.updatePolicyStatus(PolicyStatus.unmanaged);
      return PolicyStatus.unmanaged;
    }
    final admin = await isCurrentUserOsAdmin();
    final seedPresent = await File(machineSeedConfigPath()).exists();
    final fallback = PolicyStatus(
      managed: true,
      isAdmin: admin,
      isRestricted: localPolicy.restrictStandardUsers && !admin,
      seedPresent: seedPresent,
      policy: localPolicy,
    );
    appState.updatePolicyStatus(fallback);
    return fallback;
  }

  /// Calls `POST /proxies/clear-credentials` on the Go core to wipe stored
  /// `http`/`socks5` proxy passwords (and usernames when [clearUsername] is
  /// true). Best-effort; returns `true` on HTTP 200.
  Future<bool> clearHttpSocksCredentials({bool clearUsername = false}) async {
    try {
      final res = await dio.post(
        '$baseHttpUrl/proxies/clear-credentials',
        data: {'clearUsername': clearUsername},
        options: Options(
          sendTimeout: const Duration(seconds: 3),
          receiveTimeout: const Duration(seconds: 5),
        ),
      );
      return res.statusCode == 200;
    } catch (e) {
      appLog('POLICY', 'clearHttpSocksCredentials failed: $e');
      return false;
    }
  }

  /// Reads the full raw config map from the Go core (`GET /config`) for use
  /// when building a credential-stripped `seed_config.json`.
  Future<Map<String, dynamic>?> getRawConfig() async {
    final res = await dio.get('$baseHttpUrl/config');
    if (res.data is Map) {
      final map = Map<String, dynamic>.from(res.data as Map);
      if (map['config'] is Map) {
        return Map<String, dynamic>.from(map['config'] as Map);
      }
      return map;
    }
    return null;
  }

  Future<void> stop() async {
    _isStoppingCore = true;
    try {
      await dio.post(
        '$baseHttpUrl/manager/stop',
        options: Options(
          sendTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 25),
        ),
      );
    } finally {
      _isStoppingCore = false;
      // Clear the proxy env vars so Node/Electron tools stop trying to route
      // through a proxy that is no longer running.
      unawaited(clearProxyEnv());
    }
  }

  static String _proxyModeToWire(ProxyMode mode) {
    switch (mode) {
      case ProxyMode.tun:
        return 'tun';
      case ProxyMode.system:
        return 'system';
      case ProxyMode.mixed:
        return 'mixed';
    }
  }

  static ProxyMode _wireToProxyMode(String? mode) {
    switch (mode) {
      case 'tun':
        return ProxyMode.tun;
      case 'system':
        return ProxyMode.system;
      case 'mixed':
      default:
        return ProxyMode.mixed;
    }
  }

  /// Initial core launch used on app startup.
  ///
  /// On Windows, Lux elevates ONCE via `LuxCoreService` regardless of proxy
  /// mode (including `System` mode) so UWP/Store apps (e.g. iCloud, Microsoft
  /// Store) can be exempted from network isolation and switching to Mixed/TUN
  /// later needs zero UAC prompts:
  /// - If `LuxCoreService` is already installed and up to date: launches core
  ///   elevated via the service with ZERO UAC (and clears any prior declined
  ///   flag / limited-mode banner).
  /// - If the user previously cancelled UAC (`windowsServiceDeclined == true`):
  ///   starts non-elevated in `System` mode silently (no repeat UAC nag) with
  ///   `appState.windowsLimitedMode = true`.
  /// - Otherwise (first launch / portable / older upgrade): prompts ONCE for
  ///   UAC to install `LuxCoreService`. If the user cancels UAC, does NOT fail
  ///   to an error screen — persists `windowsServiceDeclined = true`, sets
  ///   `appState.windowsLimitedMode = true`, and starts non-elevated in `System`
  ///   mode automatically so browsing works immediately.
  Future<void> startInitialCore() async {
    if (_isMacOS && coreProcess != null) {
      await _startInitialCoreMacOS();
      return;
    }
    if (!_isWindows || coreProcess == null) {
      await run();
      return;
    }

    final serviceReady = await coreProcess!.isWindowsServiceReady();
    if (serviceReady) {
      coreProcess!.needElevate = true;
      await _writeServiceDeclined(false);
      appState.updateWindowsLimitedMode(false);
      await run();
      return;
    }

    final declined = await _readServiceDeclined();
    if (declined) {
      appLog('CORE',
          'LuxCoreService previously declined — starting non-elevated System mode (no UAC nag)');
      coreProcess!.needElevate = false;
      appState.updateWindowsLimitedMode(true);
      await run();
      await _ensureSystemModeWithoutElevation();
      return;
    }

    // First-time / upgrade path: elevate once regardless of saved proxy mode.
    coreProcess!.needElevate = true;
    waitingForWindowsUac.value = true;
    try {
      await run();
      await _writeServiceDeclined(false);
      appState.updateWindowsLimitedMode(false);
    } on CoreElevationCancelledError {
      appLog('CORE',
          'Windows service UAC cancelled on startup — falling back to non-elevated System mode (limited)');
      await _writeServiceDeclined(true);
      appState.updateWindowsLimitedMode(true);
      coreProcess!.needElevate = false;
      waitingForWindowsUac.value = false;
      await run();
      await _ensureSystemModeWithoutElevation();
    } finally {
      waitingForWindowsUac.value = false;
    }
  }

  /// Ensures `setting.mode` is `system` when running non-elevated on Windows
  /// (so browsing and Connect work immediately without hitting 403 NotElevated).
  Future<void> _ensureSystemModeWithoutElevation() async {
    try {
      final current = await dio.get('$baseHttpUrl/setting');
      final raw = Map<String, dynamic>.from(current.data['setting'] as Map);
      if (raw['mode'] != 'system') {
        appLog('CORE',
            'reverting saved mode=${raw['mode']} -> system for non-elevated limited mode');
        raw['mode'] = 'system';
        await dio.put('$baseHttpUrl/setting', data: raw);
        coreGeneration.value++;
      }
    } catch (e) {
      appLog('CORE', 'failed to enforce system mode in limited mode: $e');
    }
  }

  /// Runs `coreProcess.run()` in macOS unprivileged (Limited) mode, skipping
  /// elevation, then brings the core up cleanly (ping + onReady) so the UI
  /// never sits on an infinite spinner.
  Future<void> _runUnprivilegedMacOS() async {
    await coreProcess!.run(allowUnprivilegedMacOS: true);
    await ping();
    unawaited(_syncInitialCaEnv());
    unawaited(refreshOsCompat());
    coreGeneration.value++;
    onReady();
  }

  /// Public entry point for the error-screen fallback: launches lux_core
  /// unprivileged in macOS Limited Mode and brings it up cleanly, forcing
  /// System (Local Proxy) mode so Connect works immediately.
  Future<void> runUnprivilegedMacOS() async {
    appState.updateMacosLimitedMode(true);
    await _runUnprivilegedMacOS();
    await _ensureSystemModeMacOS();
  }

  /// Forces `setting.mode` to `system` (Local Proxy) so a non-elevated core can
  /// connect immediately without hitting 403 NotElevated on TUN/Mixed.
  Future<void> _ensureSystemModeMacOS() async {
    try {
      final current = await dio.get('$baseHttpUrl/setting');
      final raw = Map<String, dynamic>.from(current.data['setting'] as Map);
      if (raw['mode'] != 'system') {
        appLog('CORE',
            'macOS limited mode: reverting saved mode=${raw['mode']} -> system');
        raw['mode'] = 'system';
        await dio.put('$baseHttpUrl/setting', data: raw);
        coreGeneration.value++;
      }
    } catch (e) {
      appLog('CORE', 'failed to enforce system mode in macOS limited mode: $e');
    }
  }

  /// Initial core launch on macOS.
  ///
  /// - If the user previously declined admin elevation AND sudoers is not
  ///   configured: launches lux_core unprivileged in Limited (System/Local
  ///   Proxy) mode with no admin prompt, setting `macosLimitedMode = true`.
  /// - Otherwise attempts the normal (possibly elevated) launch. If elevation
  ///   is cancelled or cannot be satisfied (non-admin account), falls back
  ///   automatically: persists `macosElevationDeclined = true`, sets
  ///   `macosLimitedMode = true`, launches unprivileged in System mode, and
  ///   brings the core up so the user NEVER sees an infinite spinner.
  Future<void> _startInitialCoreMacOS() async {
    final declined = await _readMacElevationDeclined();
    final sudoersReady = await _isMacSudoersConfigured();
    if (declined && !sudoersReady) {
      appLog('CORE',
          'macOS elevation previously declined and sudoers absent — starting unprivileged Limited Mode (no admin nag)');
      await runUnprivilegedMacOS();
      return;
    }

    try {
      await run();
      await _writeMacElevationDeclined(false);
      appState.updateMacosLimitedMode(false);
    } on CoreElevationCancelledError {
      appLog('CORE',
          'macOS elevation cancelled on startup — falling back to unprivileged Limited Mode (System/Local Proxy)');
      await _writeMacElevationDeclined(true);
      await runUnprivilegedMacOS();
    }
  }

  /// macOS only: re-triggers the one-time admin elevation (`%staff` sudoers)
  /// from Limited Mode (Dashboard banner "Set up Full Mode (Admin)").
  ///
  /// Clears `macosElevationDeclined`, restarts the core elevated, and on
  /// success clears `macosLimitedMode` and restores the saved TUN/Mixed mode.
  /// Returns `true` when elevated and the limited flag was cleared; `false`
  /// when the user cancels again (keeping the core alive in Local Proxy mode).
  Future<bool> enableMacosFullMode() async {
    if (!_isMacOS || coreProcess == null) return true;

    final wasRunning = await getIsStarted().catchError((_) => false);
    await _writeMacElevationDeclined(false);

    try {
      _isRestartingCore = true;
      try {
        _resetChannels();
        await _stopAndExitRunningCore();
        await coreProcess!.run(allowUnprivilegedMacOS: false);
        await ping();
        unawaited(_syncInitialCaEnv());
        unawaited(getPolicyStatus());
        await refreshOsCompat();
        coreGeneration.value++;
        onReady();
      } finally {
        _isRestartingCore = false;
      }
    } on CoreElevationCancelledError {
      // User cancelled again — keep running unprivileged in Limited Mode.
      appLog('CORE',
          'macOS full-mode setup cancelled — staying in unprivileged Limited Mode');
      await _writeMacElevationDeclined(true);
      appState.updateMacosLimitedMode(true);
      _isRestartingCore = true;
      try {
        _resetChannels();
        await _runUnprivilegedMacOS();
      } catch (recoveryErr) {
        appLog('CORE', 'macOS unprivileged recovery spawn failed: $recoveryErr');
      } finally {
        _isRestartingCore = false;
      }
      await _ensureSystemModeMacOS();
      return false;
    }

    appState.updateMacosLimitedMode(false);
    if (wasRunning) {
      try {
        await start();
        appState.updateIsStarted(true);
        onConnectionStateChanged?.call();
      } catch (e) {
        appLog('CORE', 'enableMacosFullMode reconnect failed: $e');
      }
    }
    return true;
  }

  /// Windows only: re-triggers the one-time `LuxCoreService` UAC setup from
  /// limited mode (Dashboard warning banner or Settings "Enable now").
  ///
  /// Returns `true` when `LuxCoreService` is active and the limited-mode flag
  /// + banner have been cleared; returns `false` if the user cancels UAC again
  /// (keeping Lux alive and connected in non-elevated System mode).
  Future<bool> enableWindowsService() async {
    if (!_isWindows || coreProcess == null) return true;
    if (await isCoreAdmin()) {
      coreProcess!.needElevate = true;
      await _writeServiceDeclined(false);
      appState.updateWindowsLimitedMode(false);
      return true;
    }

    final wasRunning = await getIsStarted().catchError((_) => false);
    if (wasRunning) {
      try {
        await stop();
        await Future.delayed(const Duration(milliseconds: 400));
      } catch (_) {}
    }

    try {
      await _restartCoreElevatedWithRecovery(
        revertModeOnCancel: ProxyMode.system,
        restartTunnelOnRevert: wasRunning,
      );
    } on CoreElevationCancelledError {
      return false;
    }

    await _writeServiceDeclined(false);
    appState.updateWindowsLimitedMode(false);

    if (wasRunning) {
      try {
        await start();
        appState.updateIsStarted(true);
        onConnectionStateChanged?.call();
      } catch (e) {
        appLog('CORE', 'enableWindowsService reconnect failed: $e');
      }
    }
    return true;
  }

  /// On Windows, ensures the running `lux_core.exe` has the privilege level
  /// required by [targetMode].
  ///
  /// - For TUN/Mixed: elevates via `LuxCoreService` (zero-UAC if installed, or
  ///   one-time UAC setup). On success clears `windowsServiceDeclined` and
  ///   `windowsLimitedMode`. If UAC is cancelled, respawns a non-elevated core,
  ///   reverts `setting.mode` back to [revertModeOnCancel], persists
  ///   `windowsServiceDeclined = true`, and rethrows [CoreElevationCancelledError].
  /// - For System: keeps an already-elevated `LuxCoreService` core running
  ///   (zero-UAC, zero restart, preserves UWP loopback exemptions and `-user_sid`
  ///   per-user registry writes) instead of downgrading.
  Future<void> _ensureWindowsCoreElevation({
    required ProxyMode targetMode,
    ProxyMode? revertModeOnCancel,
    bool restartTunnelOnRevert = false,
  }) async {
    if (!_isWindows || coreProcess == null) return;

    final needElevate = targetMode != ProxyMode.system;
    if (needElevate) {
      final alreadyAdmin = await isCoreAdmin();
      if (alreadyAdmin) {
        coreProcess!.needElevate = true;
        await _writeServiceDeclined(false);
        appState.updateWindowsLimitedMode(false);
        return;
      }

      appLog('CORE',
          'mode=$targetMode requires administrator privileges on Windows — restarting lux_core elevated');
      await _restartCoreElevatedWithRecovery(
        revertModeOnCancel: revertModeOnCancel,
        restartTunnelOnRevert: restartTunnelOnRevert,
      );
      await _writeServiceDeclined(false);
      appState.updateWindowsLimitedMode(false);
      return;
    }

    // System mode: keep an already-elevated LuxCoreService core running rather
    // than downgrading (LuxCoreService writes HKCU via -user_sid and keeps UWP
    // CheckNetIsolation exemptions working in System mode too).
    if (await isCoreAdmin()) {
      coreProcess!.needElevate = true;
      await _writeServiceDeclined(false);
      appState.updateWindowsLimitedMode(false);
    }
  }

  Future<void> _restartCoreElevatedWithRecovery({
    ProxyMode? revertModeOnCancel,
    bool restartTunnelOnRevert = false,
  }) async {
    coreProcess!.needElevate = true;
    try {
      await restartCore();
    } on CoreElevationCancelledError {
      appLog('CORE',
          'Windows UAC cancelled — respawning non-elevated lux_core so app stays usable');
      await _writeServiceDeclined(true);
      appState.updateWindowsLimitedMode(true);
      coreProcess!.needElevate = false;
      _isRestartingCore = true;
      try {
        _resetChannels();
        await coreProcess!.run();
        await ping();
        await refreshOsCompat();
        coreGeneration.value++;
        onReady();
      } catch (recoveryErr) {
        appLog('CORE', 'non-elevated recovery spawn failed: $recoveryErr');
      } finally {
        _isRestartingCore = false;
      }

      if (revertModeOnCancel != null) {
        try {
          final current = await dio.get('$baseHttpUrl/setting');
          final raw = Map<String, dynamic>.from(current.data['setting'] as Map);
          raw['mode'] = _proxyModeToWire(revertModeOnCancel);
          await dio.put('$baseHttpUrl/setting', data: raw);
          coreGeneration.value++;
          if (restartTunnelOnRevert && revertModeOnCancel == ProxyMode.system) {
            await dio.post(
              '$baseHttpUrl/manager/start',
              options: Options(
                sendTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 25),
              ),
            );
            appState.updateIsStarted(true);
            onConnectionStateChanged?.call();
          }
        } catch (revertErr) {
          appLog('CORE', 'failed to revert mode after UAC cancel: $revertErr');
        }
      }
      rethrow;
    }
  }

  /// Formats Dio and core errors into a concise single-line log string so
  /// logs and telemetry never fill with multi-sentence Dio boilerplate.
  static String formatCoreError(Object e) {
    if (e is DioException) {
      final req = e.requestOptions;
      final status = e.response?.statusCode;
      final path = req.uri.path;
      if (status != null) {
        final data = e.response?.data;
        final msg = data is Map ? (data['message'] ?? data['error']) : null;
        return 'HTTP $status ${req.method} $path${msg != null ? ': $msg' : ''}';
      }
      switch (e.type) {
        case DioExceptionType.receiveTimeout:
          final sec = req.receiveTimeout?.inSeconds ?? 0;
          return 'receiveTimeout(${sec}s) ${req.method} $path';
        case DioExceptionType.sendTimeout:
          return 'sendTimeout ${req.method} $path';
        case DioExceptionType.connectionTimeout:
          return 'connectionTimeout ${req.method} $path';
        case DioExceptionType.connectionError:
          return 'connectionError ${req.method} $path';
        default:
          return 'DioException(${e.type.name}) ${req.method} $path';
      }
    }
    return e.toString();
  }

  /// Start the proxy. Retries up to 3 times on 500 (lux_core still initialising)
  /// with exponential backoff: 1s, 2s, 4s.
  ///
  /// On Windows, checks the current proxy mode and elevates `lux_core.exe`
  /// live when TUN/Mixed mode is selected while the core is not elevated.
  Future<void> start() async {
    _isStartingCore = true;
    try {
      if (_isWindows && coreProcess != null) {
        ProxyMode proxyMode;
        try {
          final setting = await getSetting();
          proxyMode = setting.mode;
        } catch (_) {
          proxyMode = await _readProxyMode();
        }
        await _ensureWindowsCoreElevation(targetMode: proxyMode);
      }

      // macOS Limited Mode: the core is running unprivileged, so TUN/Mixed
      // would fail with 403 NotElevated. Force System (Local Proxy) mode so
      // the user can connect immediately instead of hitting a hard failure.
      if (_isMacOS && coreProcess != null && appState.macosLimitedMode) {
        await _ensureSystemModeMacOS();
      }

      // Checksum of the CA bundle before the core rebuilds it on start.
      final caBefore = await caBundleChecksum();
      bool retriedElevation = false;

      for (int attempt = 1; attempt <= 3; attempt++) {
        try {
          await dio.post('$baseHttpUrl/manager/start',
              options: Options(
                sendTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 45),
              ));
          // Refresh OS compatibility metadata so live runtime adaptations
          // (e.g. Wintun -> System Proxy auto-fallback on Windows 7) surface
          // immediately in the UI.
          await refreshOsCompat();
          // Apply proxy + CA bundle env vars, check whether proxy_ca_bundle.pem
          // changed, and verify both system-wide + Node.js/Electron CA trust in
          // strict sequence without delaying start() return.
          unawaited(_postStartEnvAndCertChecks(caBefore));
          telem.telemetryOp('connect', 'tunnel started');
          // Flush any crash/error telemetry buffered while core was offline.
          unawaited(telem.flushTelemetry());
          return; // success
        } on DioException catch (e) {
          final status = e.response?.statusCode;
          if (_isWindows &&
              coreProcess != null &&
              !retriedElevation &&
              isNotElevatedError(e)) {
            retriedElevation = true;
            appLog('CORE',
                'start() received 403 NotElevated — elevating lux_core and retrying');
            await _restartCoreElevatedWithRecovery();
            await _writeServiceDeclined(false);
            appState.updateWindowsLimitedMode(false);
            continue;
          }
          if (status == 500 && attempt < 3) {
            // lux_core may still be initialising — wait and retry
            appLog('CORE', 'start() got 500, retrying in ${attempt}s (attempt $attempt/3)');
            await Future.delayed(Duration(seconds: attempt));
            continue;
          }
          telem.telemetryError(
            'core-start-failed',
            'start() failed (status=$status): ${formatCoreError(e)}',
          );
          rethrow;
        }
      }
    } finally {
      _isStartingCore = false;
    }
  }

  /// Triggers `lux_core` to rebuild `proxy_ca_bundle.pem` and configure CA env
  /// vars. Ignores 404 when paired with older cores.
  Future<void> syncCaEnvInCore() async {
    try {
      await dio.post(
        '$baseHttpUrl/proxies/sync-ca-env',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
    } catch (_) {}
  }

  /// Ensures `proxy_ca_bundle.pem` and interactive user-session env vars
  /// (`NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`,
  /// `CURL_CA_BUNDLE`, etc.) are configured and verified.
  Future<bool> ensureRuntimeCaTrust({bool includeProxyEnv = false}) async {
    await syncCaEnvInCore();
    if (includeProxyEnv) {
      await applyProxyEnv();
    } else {
      await applyCaEnv();
    }
    final st = await verifyCaEnvInUserSession();
    appLog(
      'CERT',
      'runtime CA check: bundleExists=${st.bundleExists} envReady=${st.envReady} missing=${st.missingVars.join(",")}',
    );
    final ok = st.bundleExists && st.envReady;
    if (ok) {
      caTrustGeneration.value++;
    }
    return ok;
  }

  Future<void> _postStartEnvAndCertChecks(String? caBefore) async {
    try {
      await applyProxyEnv();
    } catch (e) {
      appLog('CORE', 'applyProxyEnv failed on connect: $e');
    }
    await _notifyIfCaBundleChanged(caBefore);
    await checkCertTrustOnConnect();
  }

  Future<void> _notifyIfCaBundleChanged(String? before) async {
    try {
      final after = await caBundleChecksum();
      if (after == null || after == before) return;
      appLog('CORE', 'CA bundle changed ($before -> $after), notifying');
      await notifier.show(
          'Certificates changed. Restart Node/Electron apps '
          '(Antigravity, VS Code, Slack…) so they trust them.');
    } catch (e) {
      appLog('CORE', 'CA bundle change check failed: $e');
    }
  }

  /// Set when the selected proxy presents a certificate the system does not
  /// trust. The UI (home.dart) listens, shows the dialog, then clears it.
  final ValueNotifier<CertPromptRequest?> certPrompt = ValueNotifier(null);

  /// "proxyId:sha256" pairs already offered this session. Stops the dialog
  /// from reappearing on every watchdog restart or after a Skip.
  final Set<String> _certPromptOffered = {};

  /// After a successful start, checks whether the selected HTTP proxy bumps
  /// TLS with a CA the system does not trust, and if so raises [certPrompt].
  /// Never throws: any failure (407, offline, PAC-only proxy) stays silent.
  Future<void> checkCertTrustOnConnect() async {
    try {
      final list = await getProxyList();
      final item = list.proxies.where((p) => p.id == list.id).firstOrNull;
      if (item == null) return;
      var server = item.server ?? '';
      var port = item.port ?? 0;
      // CONNECT-based probe only works for HTTP proxies.
      if (item.type != 'http') return;
      // PAC-only proxy: no server of its own, so probe the upstream its PAC
      // picks for an external HTTPS site (resolved by lux_core).
      if (server.isEmpty && (item.pacUrl ?? '').isNotEmpty) {
        final up = await getPacUpstream(item.id);
        if (up == null) return;
        server = up.server;
        port = up.port;
      }
      if (server.isEmpty || port == 0) return;

      final detail = await getProxyDetail(item.id);
      final username = detail?.raw['username'] as String? ?? '';
      final password = detail?.password ?? item.password ?? '';

      final cert = await checkCert(
        server: server,
        port: port,
        username: username,
        password: password,
      );
      if (!cert.intercepted) {
        if (cert.bumpDetected) {
          final userEnv = await verifyCaEnvInUserSession();
          if (cert.needsRuntimeRepair || !userEnv.bundleExists || !userEnv.envReady) {
            appLog(
              'CERT',
              'proxy ${item.name} bumped CA trusted by OS but Node/Electron runtime trust needs repair '
              '(bundleTrusted=${cert.nodeBundleTrusted}, coreEnvReady=${cert.runtimeEnvReady}, '
              'userEnvReady=${userEnv.envReady}, missing=${userEnv.missingVars.join(",")})',
            );
            final caBefore = await caBundleChecksum();
            if (cert.pem.isNotEmpty) {
              try {
                await installCert(cert.pem);
              } catch (_) {}
            }
            final repaired = await ensureRuntimeCaTrust(includeProxyEnv: true);
            await _notifyIfCaBundleChanged(caBefore);
            if (!repaired) {
              appLog('CERT', 'runtime CA repair remained incomplete for ${item.name}');
              await notifier.show(
                'Proxy certificate is trusted by OS, but Node.js/Electron CA env vars '
                'could not be verified. Open Proxies and click Test to repair.',
              );
            }
          } else {
            caTrustGeneration.value++;
          }
        }
        return;
      }

      if (cert.pem.isEmpty) return;

      // Pre-check: if already installed in system root store, sync core roots + runtime CA env
      if (await isCertInSystemStore(pem: cert.pem)) {
        appLog('CERT', 'proxy ${item.name} CA already in system root store; syncing core roots & runtime CA env');
        final caBefore = await caBundleChecksum();
        try {
          await installCert(cert.pem);
        } catch (_) {}
        await ensureRuntimeCaTrust(includeProxyEnv: true);
        await _notifyIfCaBundleChanged(caBefore);
        return;
      }

      final key = '${item.id}:${cert.sha256}';
      if (!_certPromptOffered.add(key)) return;

      appLog('CERT', 'proxy ${item.name} presents untrusted CA ${cert.issuer}; prompting');
      certPrompt.value = CertPromptRequest(
        proxyId: item.id,
        proxyName: item.name,
        server: server,
        port: port,
        username: username,
        password: password,
        cert: cert,
      );
    } catch (e) {
      appLog('CERT', 'connect-time cert check skipped: ${formatCoreError(e)}');
    }
  }

  /// Installs and trusts an upstream proxy CA certificate (single or bundle).
  ///
  /// When `lux_core` is already elevated (e.g. Windows `LuxCoreService` SYSTEM
  /// or macOS root daemon), calls `POST /proxies/install-cert` first — zero UAC
  /// prompt, installs all certificates in the bundle as DER `.cer`, updates
  /// `proxy_ca_bundle.pem`, Firefox Enterprise Roots, and Go's in-memory roots.
  ///
  /// Falls back cleanly to elevated OS CLI installation (`trustProxyCertificate`)
  /// when `lux_core` is running non-elevated, then notifies `lux_core` so its
  /// in-memory root pool and `URLTest` trust the new CA immediately.
  Future<void> trustAndInstallProxyCert({
    required String proxyHost,
    required String pem,
  }) async {
    final caBefore = await caBundleChecksum();
    bool coreElevated = false;
    try {
      coreElevated = await isCoreAdmin();
    } catch (_) {}

    if (coreElevated) {
      try {
        await installCert(pem);
        var verified = !Platform.isMacOS || await isCertInSystemStore(pem: pem);
        if (Platform.isMacOS && !verified) {
          await clearMacOSUserCertOverrides(pem);
          verified = await isCertInSystemStore(pem: pem);
        }
        if (verified) {
          await ensureRuntimeCaTrust(includeProxyEnv: appState.isStarted);
          unawaited(_notifyIfCaBundleChanged(caBefore));
          return;
        }
        appLog('CERT', 'elevated core installCert finished on macOS but SecTrust verification remained false; falling back to OS prompt');
      } catch (e) {
        appLog('CERT', 'elevated core installCert failed (${formatCoreError(e)}); falling back to OS prompt');
      }
    }

    await trustProxyCertificate(proxyHost: proxyHost, pem: pem);

    // Sync lux_core's in-memory roots, proxy_ca_bundle.pem, and user-session CA env vars
    // so URLTest, Node/Electron apps, Python, and curl trust the newly installed CA immediately.
    try {
      await installCert(pem);
    } catch (e) {
      appLog('CERT', 'post-trust core root sync note: ${formatCoreError(e)}');
    }
    await ensureRuntimeCaTrust(includeProxyEnv: appState.isStarted);
    unawaited(_notifyIfCaBundleChanged(caBefore));
  }

  /// Installs the CA from [req] and re-checks trust.
  /// Returns true when the system now trusts the proxy certificate.
  Future<bool> trustCertFromPrompt(CertPromptRequest req) async {
    await trustAndInstallProxyCert(proxyHost: req.server, pem: req.cert.pem);

    await Future.delayed(const Duration(milliseconds: 500));

    // Re-test the proxy connection so the proxy list updates immediately
    try {
      await getProxyDelay(req.proxyId);
    } catch (_) {}

    try {
      final recheck = await checkCert(
        server: req.server,
        port: req.port,
        username: req.username,
        password: req.password,
      );
      final trusted = !recheck.intercepted;
      telem.telemetryOp('cert-trust', 'trusted=$trusted');
      return trusted;
    } catch (_) {
      telem.telemetryOp('cert-trust', 'trusted=assumed');
      return true;
    }
  }

  Future<({bool isStarted, bool isTransitioning})> getManagerStatus() async {
    final managerRes = await _healthDio.get('$baseHttpUrl/manager',
        options: Options(
          sendTimeout: const Duration(seconds: 5),
          receiveTimeout: const Duration(seconds: 6),
        ));
    final data = managerRes.data;
    if (data is Map) {
      return (
        isStarted: data['isStarted'] == true,
        isTransitioning: data['isTransitioning'] == true,
      );
    }
    return (isStarted: false, isTransitioning: false);
  }

  Future<bool> getIsStarted() async {
    final status = await getManagerStatus();
    return status.isStarted;
  }

  Future<String> getCurProxyInfo() async {
    final managerRes = await dio.get('$baseHttpUrl/proxies/cur-proxy');
    var name = managerRes.data['name'];
    if (name is String && name.isNotEmpty) {
      return name;
    }
    var addr = managerRes.data['addr'];
    if (addr is String && addr.isNotEmpty) {
      return addr;
    }
    return "";
  }

  Future<ProxyList> getProxyList() async {
    final proxiesRes = await dio.get('$baseHttpUrl/proxies');
    return ProxyList.fromJson(proxiesRes.data);
  }

  Future<RuleList> getRuleList() async {
    final rulesRes = await dio.get('$baseHttpUrl/rules');
    return RuleList.fromJson(rulesRes.data);
  }

  Future<List<CustomizedRuleItem>> getCustomizedRules() async {
    final res = await dio.get('$baseHttpUrl/rules/customized');
    final items = res.data['items'] as List? ?? [];
    return items
        .map((e) => CustomizedRuleItem.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// Rule groups, in evaluation order.
  Future<List<RuleGroup>> getRuleGroups() async {
    final res = await dio.get('$baseHttpUrl/rules/customized');
    final groups = res.data['groups'] as List? ?? [];
    return groups
        .map((e) => RuleGroup.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> addCustomizedRules(List<String> rules) async {
    await dio.put('$baseHttpUrl/rules/customized', data: {'rules': rules});
  }

  Future<void> editCustomizedRule(String oldRule, String newRule) async {
    await dio.post('$baseHttpUrl/rules/customized',
        data: {'oldRule': oldRule, 'newRule': newRule});
  }


  /// Update a rule by its id using the structured PATCH endpoint.
  Future<void> updateRuleById(String id, {
    required String ruleType,
    required String payload,
    required String policy,
    String network = '',
    String? proxyId,
  }) async {
    Map<String, dynamic> policyPayload;
    switch (policy.toUpperCase()) {
      case 'DIRECT':
        policyPayload = {'kind': 'direct'};
      case 'REJECT':
        policyPayload = {'kind': 'reject'};
      case 'PROXY':
        policyPayload = {'kind': 'selected'};
      default:
        policyPayload = {'kind': 'proxy', 'proxyId': proxyId ?? policy};
    }
    await dio.patch('$baseHttpUrl/rules/items/$id', data: {
      'conditions': [{'type': ruleType, 'value': payload}],
      'policy': policyPayload,
      if (network.isNotEmpty) 'network': network,
    });
  }
  // ── Id-based rule mutations ────────────────────────────────────────────────
  //
  // Prefer these over the string variants above. Addressing a rule by its raw
  // string cannot distinguish an enabled rule from a disabled one and breaks as
  // soon as the rule is edited.

  Future<void> deleteRuleById(String id) async {
    await dio.delete('$baseHttpUrl/rules/items/$id');
  }

  Future<void> toggleRuleById(String id) async {
    await dio.post('$baseHttpUrl/rules/items/$id/toggle');
  }

  /// Reorder within a single group. Ids omitted from [ids] keep their previous
  /// relative position rather than being dropped.
  Future<void> reorderRuleIds(String groupId, List<String> ids) async {
    await dio.post('$baseHttpUrl/rules/items/reorder',
        data: {'groupId': groupId, 'ids': ids});
  }

  Future<void> moveRuleToGroup(String id, String groupId) async {
    await dio.post('$baseHttpUrl/rules/items/$id/group',
        data: {'groupId': groupId});
  }

  Future<void> toggleRuleGroup(String groupId) async {
    await dio.patch('$baseHttpUrl/rules/groups/$groupId',
        data: {'toggle': true});
  }

  Future<void> renameRuleGroup(String groupId, String name) async {
    await dio.patch('$baseHttpUrl/rules/groups/$groupId', data: {'name': name});
  }

  Future<RuleGroup> createRuleGroup(String name) async {
    final res =
        await dio.post('$baseHttpUrl/rules/groups', data: {'name': name});
    return RuleGroup.fromJson(res.data as Map<String, dynamic>);
  }

  Future<void> deleteRuleGroup(String groupId) async {
    await dio.delete('$baseHttpUrl/rules/groups/$groupId');
  }

  /// Rules that can never match, and rules that cannot be applied.
  Future<RuleDiagnostics> getRuleDiagnostics() async {
    final res = await dio.get('$baseHttpUrl/rules/diagnostics');
    return RuleDiagnostics.fromJson(res.data as Map<String, dynamic>);
  }

  Future<void> reorderCustomizedRules(List<String> rules) async {
    await dio.post('$baseHttpUrl/rules/customized/reorder',
        data: {'rules': rules});
  }

  Future<void> toggleCustomizedRule(String rule) async {
    await dio.post('$baseHttpUrl/rules/customized/toggle',
        data: {'rule': rule});
  }

  /// Test proxy latency. Returns delay in ms or -1 on failure.
  Future<int> getProxyDelay(String id) => testProxyDelay(id);

  Future<int> testProxyDelay(String id) async {
    try {
      final res = await dio.get('$baseHttpUrl/proxies/delay/$id',
          options: Options(receiveTimeout: const Duration(seconds: 13)));
      return res.data['delay'] as int? ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// Test proxy latency with cert error and detailed error message detection.
  /// Returns (delay, certError, pacOnly, error). delay=-1 on failure.
  Future<({int delay, bool certError, bool pacOnly, String error})> testProxyDelayDetailed(String id) async {
    try {
      final res = await dio.get('$baseHttpUrl/proxies/delay/$id',
          options: Options(receiveTimeout: const Duration(seconds: 13)));
      final delay = res.data['delay'] as int? ?? -1;
      final certError = res.data['certError'] as bool? ?? false;
      final authError = res.data['authError'] as bool? ?? false;
      final pacOnly = res.data['pacOnly'] as bool? ?? false;
      var error = res.data['error'] as String? ?? '';
      if (authError && !isProxyAuthError(error)) {
        error = error.isEmpty ? 'authentication required (HTTP 407)' : '$error (HTTP 407)';
      }
      if (delay < 0) {
        telem.telemetryOp(
          'proxy-test-fail',
          'certError=$certError pacOnly=$pacOnly reason=${_classifyProxyError(error)}',
        );
      }
      return (delay: delay, certError: certError, pacOnly: pacOnly, error: error);
    } on DioException catch (e) {
      if (e.response?.data is Map) {
        final data = e.response!.data as Map;
        final delay = data['delay'] as int? ?? -1;
        final certError = data['certError'] as bool? ?? false;
        final authError = data['authError'] as bool? ?? false;
        final pacOnly = data['pacOnly'] as bool? ?? false;
        var error = (data['error'] ?? data['message'] ?? e.message ?? '') as String;
        if (authError && !isProxyAuthError(error)) {
          error = error.isEmpty ? 'authentication required (HTTP 407)' : '$error (HTTP 407)';
        }
        if (delay < 0) {
          telem.telemetryOp(
            'proxy-test-fail',
            'certError=$certError pacOnly=$pacOnly reason=${_classifyProxyError(error)}',
          );
        }
        return (delay: delay, certError: certError, pacOnly: pacOnly, error: error);
      }
      return (delay: -1, certError: false, pacOnly: false, error: e.message ?? e.toString());
    } catch (e) {
      return (delay: -1, certError: false, pacOnly: false, error: e.toString());
    }
  }

  /// Categorizes proxy probe errors without leaking private proxy IPs or hosts.
  String _classifyProxyError(String raw) {
    final lower = raw.toLowerCase();
    if (isProxyAuthError(raw)) {
      return 'auth_407';
    }
    if (lower.contains('cert') ||
        lower.contains('x509') ||
        lower.contains('tls') ||
        lower.contains('unknown authority')) {
      return 'tls_cert';
    }
    if (lower.contains('timeout') || lower.contains('deadline')) {
      return 'timeout';
    }
    if (lower.contains('refused')) return 'conn_refused';
    if (lower.contains('reset')) return 'conn_reset';
    if (lower.contains('eof')) return 'eof';
    return lower.isEmpty ? 'unknown' : 'unreachable';
  }

  Future<void> selectProxy(String id) async {
    await dio.post(
      '$baseHttpUrl/selected/proxy',
      data: {'id': id},
      options: Options(receiveTimeout: const Duration(seconds: 15)),
    );
  }

  // ── Auto-switch ────────────────────────────────────────────────────────────

  /// Notify lux_core that the user manually selected a proxy.
  /// Records the user's intent and sets a 10-min auto-switch suppression hold.
  Future<void> notifyManualSelect(String proxyId, String proxyName) async {
    try {
      await dio.post('$baseHttpUrl/net-switch/manual-select',
          data: {'proxyId': proxyId, 'proxyName': proxyName});
    } catch (_) {}
  }

  /// Trigger an immediate auto-switch / captive-portal probe cycle.
  Future<void> triggerNetSwitch({String reason = 'manual'}) async {
    try {
      await dio.post('$baseHttpUrl/net-switch/trigger',
          data: {'reason': reason});
    } catch (_) {}
  }

  /// Get the current auto-switch state.
  Future<Map<String, dynamic>> getNetSwitchStatus() async {
    try {
      final res = await dio.get('$baseHttpUrl/net-switch/status',
          options: Options(receiveTimeout: const Duration(seconds: 3)));
      return Map<String, dynamic>.from(res.data as Map);
    } catch (_) {
      return {};
    }
  }

  /// Enable or disable the Auto Home/Office feature in lux_core.
  Future<void> setNetSwitchEnabled(bool enabled) async {
    try {
      await dio.post('$baseHttpUrl/net-switch/config', data: {'enabled': enabled});
    } catch (_) {}
  }

  /// Enable or disable Stay-Connected backup failover in lux_core.
  Future<void> setStayConnectedEnabled(bool enabled) async {
    try {
      await dio.post('$baseHttpUrl/net-switch/config',
          data: {'stayConnected': enabled});
    } catch (_) {}
  }

  /// Update the Stay-Connected backup proxy pool (`'all'` or `'selected'`).
  Future<void> setBackupConfig({
    required String mode,
    required List<String> proxyIds,
  }) async {
    try {
      await dio.post('$baseHttpUrl/net-switch/config', data: {
        'backupMode': mode == 'selected' ? 'selected' : 'all',
        'backupProxyIds': proxyIds,
      });
    } catch (_) {}
  }

  /// Push persisted Auto-Switch / Stay-Connected config into lux_core on startup.
  Future<void> syncNetSwitchConfig(
    String? lastUserProxyId, {
    bool? stayConnected,
    String? backupMode,
    List<String>? backupProxyIds,
  }) async {
    try {
      final body = <String, dynamic>{
        if (lastUserProxyId != null && lastUserProxyId.isNotEmpty)
          'lastUserProxyId': lastUserProxyId,
        if (stayConnected != null) 'stayConnected': stayConnected,
        if (backupMode != null) 'backupMode': backupMode,
        if (backupProxyIds != null) 'backupProxyIds': backupProxyIds,
      };
      if (body.isEmpty) return;
      await dio.post('$baseHttpUrl/net-switch/config', data: body);
    } catch (_) {}
  }

  // ── Config import / export / edit ───────────────────────────────────────────

  /// Fetch the raw config.json content (for export or edit).
  Future<String> exportConfig() async {
    final res = await dio.get('$baseHttpUrl/config',
        options: Options(responseType: ResponseType.plain));
    return res.data as String;
  }

  /// Replace config.json with [content]. Throws with the server error message
  /// if the content is invalid JSON or not a valid config.
  Future<void> importConfig(String content) async {
    await dio.put('$baseHttpUrl/config',
        data: content,
        options: Options(
          contentType: 'application/json',
          // Send the string as-is; don't let dio re-encode it.
          requestEncoder: (s, _) => utf8.encode(s),
        ));
  }

  Future<void> selectRule(String id) async {
    await dio.post('$baseHttpUrl/selected/rule', data: {'id': id});
  }

  Future<void> exitCore() async {
    _isExiting = true;
    cancelNetworkTimers();
    _resetChannels();
    if (_isWindows) {
      try {
        await dio.post(
          '$baseHttpUrl/manager/exit',
          options: Options(
            sendTimeout: const Duration(seconds: 3),
            receiveTimeout: const Duration(seconds: 5),
          ),
        );
      } catch (e) {
        debugPrint(e.toString());
      }
      try {
        await coreProcess?.stopManagedServiceCore();
      } catch (_) {}
    }
    try {
      coreProcess?.exit();
    } catch (e) {
      debugPrint(e.toString());
    }
  }

  Future<void> safeExit() async {
    _isExiting = true;
    cancelNetworkTimers();
    _resetChannels();
    try {
      await dio.post(
        '$baseHttpUrl/manager/exit',
        options: Options(
          sendTimeout: const Duration(seconds: 3),
          receiveTimeout: const Duration(seconds: 5),
        ),
      );
      if (_isWindows) {
        await coreProcess?.stopManagedServiceCore();
      }
      coreProcess?.exit();
    } catch (e) {
      debugPrint(e.toString());
    }
  }

  void _resetChannels() {
    try {
      _trafficChannel?.sink.close();
    } catch (_) {}
    _trafficChannel = null;
    try {
      _runtimeStatusChannel?.sink.close();
    } catch (_) {}
    _runtimeStatusChannel = null;
    try {
      _eventChannel?.sink.close();
    } catch (_) {}
    _eventChannel = null;
  }

  void clearTrafficChannel() {
    final old = _trafficChannel;
    _trafficChannel = null;
    if (old != null) {
      try {
        unawaited(old.sink.close());
      } catch (_) {}
    }
  }

  void clearEventChannel() {
    final old = _eventChannel;
    _eventChannel = null;
    if (old != null) {
      unawaited(old.sink.close());
    }
  }

  /// Gracefully shuts down the currently running core so that even an elevated
  /// `lux_core.exe` on Windows releases its HTTP port and single-instance mutex
  /// before a replacement process is spawned.
  Future<void> _stopAndExitRunningCore() async {
    if (await isAlive()) {
      try {
        await dio.post(
          '$baseHttpUrl/manager/exit',
          options: Options(
            sendTimeout: const Duration(seconds: 3),
            receiveTimeout: const Duration(seconds: 5),
          ),
        );
      } catch (_) {
        // Expected: /manager/exit calls os.Exit(0) without writing a response.
      }

      // Wait briefly for the old core to finish closing and release the port
      // and Global\LuxCoreSingleInstanceMutex before spawning the replacement.
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        if (!await isAlive()) break;
        await Future.delayed(const Duration(milliseconds: 150));
      }
    }
    if (_isWindows) {
      try {
        await coreProcess?.stopManagedServiceCore();
      } catch (_) {}
    }
    try {
      coreProcess?.exit();
    } catch (_) {}
  }

  Future<void> _syncInitialCaEnv() async {
    try {
      await applyCaEnv();
      final st = await verifyCaEnvInUserSession();
      if (st.bundleExists && st.envReady) {
        caTrustGeneration.value++;
      }
    } catch (_) {}
  }

  /// Fully restarts the lux_core OS daemon, waits for it to respond to /ping,
  /// and fires onReady() to reconnect WebSockets and app state.
  Future<void> restartCore() async {
    _isRestartingCore = true;
    try {
      _resetChannels();
      await _stopAndExitRunningCore();
      await coreProcess
          ?.run(allowUnprivilegedMacOS: appState.macosLimitedMode);
      await ping();
      unawaited(_syncInitialCaEnv());
      await refreshOsCompat();
      coreGeneration.value++;
      onReady();
    } finally {
      _isRestartingCore = false;
    }
  }

  Future<void> restart() async {
    await restartCore();
  }

  Future<bool> isAlive() async {
    try {
      final res = await _healthDio.get('$baseHttpUrl/ping',
          options: Options(
            sendTimeout: const Duration(seconds: 2),
            receiveTimeout: const Duration(seconds: 2),
          ));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> ensureCoreRunning() async {
    final alive = await isAlive();
    if (!alive) {
      appLog('CORE', 'lux_core unreachable — restarting process');
      await restartCore();
    }
  }

  Future<void> run() async {
    await coreProcess?.run(allowUnprivilegedMacOS: appState.macosLimitedMode);
    await ping();
    unawaited(_syncInitialCaEnv());
    unawaited(refreshOsCompat());
    coreGeneration.value++;
    onReady();
  }

  Future<WebSocketChannel?> getTrafficChannel() async {
    _trafficChannel ??=
        WebSocketChannel.connect(Uri.parse('$baseWsUrl/traffic?token=$token'));

    return _trafficChannel;
  }

  Future<WebSocketChannel?> getRuntimeStatusChannel() async {
    _runtimeStatusChannel ??= WebSocketChannel.connect(
        Uri.parse('$baseWsUrl/heartbeat/runtime-status?token=$token'));

    return _runtimeStatusChannel;
  }

  void clearRuntimeStatusChannel() {
    final old = _runtimeStatusChannel;
    _runtimeStatusChannel = null;
    if (old != null) {
      unawaited(old.sink.close());
    }
  }

  Future<WebSocketChannel?> getEventChannel() async {
    _eventChannel ??=
        WebSocketChannel.connect(Uri.parse('$baseWsUrl/event?token=$token'));

    return _eventChannel;
  }

  /// Extracts `{enabled, findTcpProcess, luxTokenLoaded}` from a `GET /setting`
  /// JSON body, falling back cleanly when talking to older `lux_core` builds
  /// that do not include `appIdentityStatus`.
  static ({bool enabled, bool findTcpProcess, bool luxTokenLoaded})
      parseAppIdentityStatus(
    Map<String, dynamic> data, {
    Setting? parsedSetting,
  }) {
    final st = data['appIdentityStatus'];
    if (st is Map) {
      return (
        enabled: st['enabled'] == true,
        findTcpProcess: st['findTcpProcess'] == true,
        luxTokenLoaded: st['luxTokenLoaded'] == true,
      );
    }
    final setting = parsedSetting ??
        (data['setting'] is Map<String, dynamic>
            ? Setting.fromJson(data['setting'] as Map<String, dynamic>)
            : null);
    if (setting != null) {
      return (
        enabled: setting.sendAppIdentity,
        findTcpProcess: (setting.shouldFindProcess ?? false) ||
            setting.sendAppIdentity,
        luxTokenLoaded: false,
      );
    }
    return (enabled: true, findTcpProcess: true, luxTokenLoaded: false);
  }

  Future<Setting> getSetting() async {
    final res = await dio.get('$baseHttpUrl/setting');
    final data = res.data;
    if (!(data is Map<String, dynamic> &&
        data.containsKey('setting') &&
        data['setting'] is Map<String, dynamic>)) {
      throw Exception('invalid setting data');
    }
    final setting = Setting.fromJson(data['setting'] as Map<String, dynamic>);
    lastAppIdentityStatus = parseAppIdentityStatus(data, parsedSetting: setting);
    return setting;
  }

  Future<({bool enabled, bool findTcpProcess, bool luxTokenLoaded})>
      getAppIdentityStatus() async {
    try {
      await getSetting();
      if (lastAppIdentityStatus != null) return lastAppIdentityStatus!;
    } catch (_) {}
    return (enabled: true, findTcpProcess: true, luxTokenLoaded: false);
  }

  Future<void> deleteProxies(List<String> ids) async {
    await dio.delete('$baseHttpUrl/proxies', data: {'ids': ids});
  }

  Future<SubscriptionList> getSubscriptionList() async {
    final res = await dio.get('$baseHttpUrl/subscription/all');
    return SubscriptionList.fromJson(res.data);
  }

  /// Fetches the full proxy detail including password for a given proxy ID.
  Future<ProxyDetail?> getProxyDetail(String id) async {
    try {
      final res = await dio.get('$baseHttpUrl/proxies/$id');
      if (res.data is Map<String, dynamic>) {
        return ProxyDetail.fromJson(res.data);
      }
      return null;
    } catch (e) {
      debugPrint('Failed to get proxy detail: $e');
      return null;
    }
  }

  /// Locks a proxy's password so it can never be revealed again.
  Future<void> lockProxyPassword(String id) async {
    await dio.post('$baseHttpUrl/proxies/$id/lock-password');
  }

  /// Resets a proxy's password (wipes it and removes lock).
  Future<void> resetProxyPassword(String id) async {
    await dio.post('$baseHttpUrl/proxies/$id/reset-password');
  }

  /// Best-effort reset of a proxy's stored password, returning whether it
  /// succeeded. Used by the shared/community-computer login prompt so one
  /// proxy's failure never blocks clearing the others.
  Future<bool> resetProxyPasswordSafe(String id) async {
    try {
      await dio.post('$baseHttpUrl/proxies/$id/reset-password');
      return true;
    } catch (e) {
      debugPrint('Failed to reset proxy password for $id: $e');
      return false;
    }
  }

  /// Whether a proxy currently has a stored auth password, via
  /// GET /proxies/:id/password-status. Best-effort: returns false on error so
  /// a transient failure never triggers a spurious credentials prompt.
  Future<bool> hasStoredPassword(String id) async {
    try {
      final res = await dio.get('$baseHttpUrl/proxies/$id/password-status');
      final data = res.data;
      if (data is Map) {
        return data['hasPassword'] == true;
      }
      return false;
    } catch (e) {
      debugPrint('Failed to get password status for $id: $e');
      return false;
    }
  }

  /// Creates a new proxy and returns its ID.
  Future<String> addProxy(Map<String, dynamic> proxy) async {
    final sanitized = Map<String, dynamic>.from(proxy);
    if (sanitized['server'] is String) sanitized['server'] = (sanitized['server'] as String).trim();
    if (sanitized['username'] is String) sanitized['username'] = (sanitized['username'] as String).trim();
    if (sanitized['name'] is String) sanitized['name'] = (sanitized['name'] as String).trim();
    final res = await dio.put('$baseHttpUrl/proxies', data: sanitized);
    return res.data['id'] as String;
  }

  /// Probes the network for a PAC URL and returns discovered proxy entries.
  /// Retries once on failure - first call after startup can timeout while
  /// PowerShell cold-starts on Windows.
  Future<DetectProxyResult> detectProxies() async {
    try {
      final res = await dio.post('$baseHttpUrl/proxies/detect');
      return DetectProxyResult.fromJson(res.data as Map<String, dynamic>);
    } catch (_) {
      await Future.delayed(const Duration(seconds: 2));
      final res = await dio.post('$baseHttpUrl/proxies/detect');
      return DetectProxyResult.fromJson(res.data as Map<String, dynamic>);
    }
  }


  /// Fetches and parses the PAC script for a proxy.
  /// Returns an empty rules list if the proxy has no pacUrl.
  Future<PACRulesResult> getPACRules(String proxyId) async {
    final res = await dio.get('$baseHttpUrl/proxies/$proxyId/pac-rules',
        options: Options(receiveTimeout: const Duration(seconds: 30)));
    return PACRulesResult.fromJson(res.data as Map<String, dynamic>);
  }

  /// Evaluates a test URL or domain against the proxy's PAC script.
  Future<PACTestResult> testPACUrl(String proxyId, String url) async {
    final res = await dio.post('$baseHttpUrl/proxies/$proxyId/pac-test',
        data: {'url': url},
        options: Options(receiveTimeout: const Duration(seconds: 15)));
    return PACTestResult.fromJson(res.data as Map<String, dynamic>);
  }

  /// Checks for SSL interception through a proxy by doing a TLS handshake.
  Future<CertCheckResult> checkCert({
    required String server,
    required int port,
    String username = '',
    String password = '',
  }) async {
    final res = await dio.post(
      '$baseHttpUrl/proxies/check-cert',
      data: {
        'server': server,
        'port': port,
        'username': username,
        'password': password,
      },
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return CertCheckResult.fromJson(res.data as Map<String, dynamic>);
  }

  /// Asks lux_core which HTTP upstream a PAC-only proxy's PAC selects for an
  /// external HTTPS site. Null when the PAC says DIRECT or is not loaded.
  Future<({String server, int port})?> getPacUpstream(String proxyId) async {
    try {
      final res = await dio.get('$baseHttpUrl/proxies/$proxyId/pac-upstream');
      final data = res.data;
      if (data is Map && data['found'] == true) {
        final server = data['server'] as String? ?? '';
        final port = data['port'] as int? ?? 0;
        if (server.isNotEmpty && port > 0) return (server: server, port: port);
      }
    } catch (e) {
      appLog('CERT', 'pac-upstream lookup failed: $e');
    }
    return null;
  }

  /// Installs a PEM certificate (single or bundle) to the system trust store via lux_core.
  Future<void> installCert(String pem) async {
    try {
      final res = await dio.post(
        '$baseHttpUrl/proxies/install-cert',
        data: {'pem': pem},
        options: Options(receiveTimeout: const Duration(seconds: 25)),
      );
      if (res.data is Map && res.data['success'] != true) {
        throw Exception(res.data['error'] ?? 'cert install failed');
      }
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map && data['error'] != null) {
        throw Exception(data['error'].toString().trim());
      }
      if (data is Map && data['message'] != null) {
        throw Exception(data['message'].toString().trim());
      }
      rethrow;
    }
  }

  /// Updates an existing proxy.
  Future<void> updateProxy(String id, Map<String, dynamic> proxy) async {
    final sanitized = Map<String, dynamic>.from(proxy);
    if (sanitized['server'] is String) sanitized['server'] = (sanitized['server'] as String).trim();
    if (sanitized['username'] is String) sanitized['username'] = (sanitized['username'] as String).trim();
    if (sanitized['name'] is String) sanitized['name'] = (sanitized['name'] as String).trim();
    await dio.post('$baseHttpUrl/proxies/$id', data: sanitized);
  }

  /// Alias for [saveSetting] for consistency with Go API naming.
  Future<void> setSetting(Setting setting) => saveSetting(setting);

  /// Save settings — reads current raw config and merges only the changed fields.
  /// Never overwrites DNS server lists or other fields not managed by the settings page.
  Future<void> saveSetting(Setting setting) async {
    final current = await dio.get('$baseHttpUrl/setting');
    final raw = Map<String, dynamic>.from(current.data['setting'] as Map);

    // Detect a proxy-mode change. The Go core reads setting.mode only when the
    // manager (re)starts (executor.New), and only Close() tears down the old
    // mode's OS state (TUN device / system-proxy entries). So a mode change
    // must be applied with a stop→start while running — otherwise it silently
    // does nothing until a full app restart.
    final prevMode = raw['mode'] as String?;
    final prevAutoLaunch = raw['autoLaunch'] as bool?;
    final newMode = setting.mode == ProxyMode.tun
        ? 'tun'
        : setting.mode == ProxyMode.system
            ? 'system'
            : 'mixed';
    final modeChanged = prevMode != null && prevMode != newMode;
    final autoLaunchChanged = prevAutoLaunch != setting.autoLaunch;

    // Only update fields the settings page manages
    raw['mode'] = newMode;
    raw['autoLaunch'] = setting.autoLaunch;
    raw['autoConnect'] = setting.autoConnect;
    raw['defaultInterface'] = setting.defaultInterface;

    // Local server — preserve existing structure
    final ls = Map<String, dynamic>.from(raw['localServer'] as Map? ?? {});
    ls['port'] = setting.localServerPort;
    ls['allowLan'] = setting.allowLan;
    raw['localServer'] = ls;

    raw['bypassCidrs'] = setting.bypassCidrs;
    raw['sendAppIdentity'] = setting.sendAppIdentity;
    raw['appIdentitySecret'] = setting.appIdentitySecret;

    // Shared-computer prompt-for-credentials mode. Persisted into config.json so
    // Go's AutoStartOnBoot and the Windows LuxCoreService honour it at boot/login
    // (SettingCfg.PromptCredsOnLogin, `promptCredsOnLogin` JSON key).
    raw['promptCredsOnLogin'] =
        normalizePromptCredsOnLoginMode(setting.promptCredsOnLogin);

    if (setting.blockQuic != null) raw['blockQuic'] = setting.blockQuic;
    if (setting.shouldFindProcess != null) raw['shouldFindProcess'] = setting.shouldFindProcess;
    if (setting.sensitiveInfoMode != null) raw['sensitiveInfoMode'] = setting.sensitiveInfoMode;

    // DNS — only update fakeIp and disableCache, NEVER touch server lists
    final dns = Map<String, dynamic>.from(raw['dns'] as Map? ?? {});
    if (setting.fakeIp != null) dns['fakeIp'] = setting.fakeIp;
    if (setting.disableDnsCache != null) dns['disableCache'] = setting.disableDnsCache;
    raw['dns'] = dns;

    // HijackDns — preserve networkService and alwaysReset
    final hd = Map<String, dynamic>.from(raw['hijackDns'] as Map? ?? {});
    hd['enabled'] = setting.hijackDns;
    raw['hijackDns'] = hd;

    // AutoMode
    final am = Map<String, dynamic>.from(raw['autoMode'] as Map? ?? {});
    am['enabled'] = setting.autoModeEnabled;
    am['type'] = setting.autoModeType;
    am['url'] = setting.autoModeUrl;
    raw['autoMode'] = am;

    await dio.put('$baseHttpUrl/setting', data: raw);
    telem.setTelemetryProxyPort(setting.localServerPort);
    if (autoLaunchChanged) {
      await setAutoLaunch(this);
    }

    // Apply a mode change live: if the core is running, restart the tunnel so
    // the old mode tears down (TUN device / system-proxy restored) and the new
    // mode is built by executor.New(). On Windows, switching System -> TUN/Mixed
    // also restarts lux_core.exe elevated (triggering UAC) before starting the
    // new mode, and reverts cleanly to the previous mode if UAC is cancelled.
    if (modeChanged) {
      telem.telemetryOp('mode-change', '$prevMode -> $newMode');
      final running = await getIsStarted();
      if (running) {
        appLog('CORE', 'mode changed $prevMode→$newMode — restarting tunnel');
        await stop();
        // Brief gap so the old mode's teardown (utun remove / networksetup /
        // Windows system-proxy restore) completes under the previous privilege
        // context before elevating or starting the new mode.
        await Future.delayed(const Duration(milliseconds: 500));
        if (_isWindows && coreProcess != null) {
          await _ensureWindowsCoreElevation(
            targetMode: setting.mode,
            revertModeOnCancel: _wireToProxyMode(prevMode),
            restartTunnelOnRevert: true,
          );
        } else if (_isMacOS &&
            appState.macosLimitedMode &&
            setting.mode != ProxyMode.system &&
            coreProcess != null) {
          final elevated = await enableMacosFullMode();
          if (!elevated) {
            // Re-ensure system mode persisted if user cancelled elevation.
            return;
          }
        }
        await start();
      } else if (_isWindows &&
          coreProcess != null &&
          setting.mode != ProxyMode.system) {
        // Even while disconnected, switching to Mixed/TUN in Settings
        // immediately re-triggers one-time LuxCoreService UAC setup and clears
        // the limited-mode banner on success (or reverts to System on cancel).
        await _ensureWindowsCoreElevation(
          targetMode: setting.mode,
          revertModeOnCancel: _wireToProxyMode(prevMode),
          restartTunnelOnRevert: false,
        );
      } else if (_isMacOS &&
          appState.macosLimitedMode &&
          setting.mode != ProxyMode.system &&
          coreProcess != null) {
        await enableMacosFullMode();
      }
      coreGeneration.value++;
    }
  }

  /// Get available network interfaces.
  Future<List<String>> getSettingInterfaces() async {
    try {
      final res = await dio.get('$baseHttpUrl/setting/interfaces');
      final ifaces = res.data['interfaces'] as List? ?? [];
      return ifaces.map((e) {
        final name = (e as Map)['Name'] as String? ?? '';
        final friendly = e['FriendlyName'] as String? ?? '';
        return friendly.isNotEmpty ? '$friendly ($name)' : name;
      }).where((s) => s.isNotEmpty).toList().cast<String>();
    } catch (_) {
      return [];
    }
  }

  /// Get log WebSocket channel (reconnectable).
  Future<WebSocketChannel> getLogChannel() async {
    return WebSocketChannel.connect(
        Uri.parse('$baseWsUrl/log?token=$token'));
  }

  /// Get connections WebSocket channel (reconnectable).
  Future<WebSocketChannel> getConnectionsChannel() async {
    return WebSocketChannel.connect(
        Uri.parse('$baseWsUrl/connection?token=$token'));
  }

  /// Close all active connections.
  Future<void> closeAllConnections() async {
    await dio.delete('$baseHttpUrl/connection');
  }

  /// Flushes Lux's internal DNS cache and the OS DNS resolver cache via the
  /// elevated core, falling back to direct OS commands if the core is offline.
  Future<RecoveryActionResult> flushDns() async {
    RecoveryActionResult result;
    try {
      final res = await dio.post(
        '$baseHttpUrl/recovery/flush-dns',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      if (res.data is Map) {
        result = RecoveryActionResult.fromJson(
            Map<String, dynamic>.from(res.data as Map));
      } else {
        result = await flushDnsOfflineFallback();
      }
    } catch (_) {
      result = await flushDnsOfflineFallback();
    }
    appLog('RECOVERY', 'flushDns ok=${result.ok} summary=${result.summary}');
    return result;
  }

  /// Disconnects any active proxy session, clears stuck OS proxy/DNS/env
  /// configuration via the elevated core, and always refreshes interactive
  /// user-session state (WinINET / launchctl). Falls back cleanly if offline.
  Future<RecoveryActionResult> resetStuckProxyAndDns() async {
    RecoveryActionResult result;
    try {
      final res = await dio.post(
        '$baseHttpUrl/recovery/reset-proxy',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      if (res.data is Map) {
        result = RecoveryActionResult.fromJson(
            Map<String, dynamic>.from(res.data as Map));
        await clearProxyEnv();
      } else {
        result = await resetProxyOfflineFallback();
      }
    } catch (_) {
      result = await resetProxyOfflineFallback();
    }

    if (result.stoppedProxy || appState.isStarted) {
      appState.updateIsStarted(false);
    }
    appLog(
      'RECOVERY',
      'resetStuckProxyAndDns ok=${result.ok} stopped=${result.stoppedProxy} summary=${result.summary}',
    );
    return result;
  }

  /// Re-exports trusted OS/proxy CA certificates, syncs runtime CA environment
  /// variables + Firefox policy, and verifies user-session readiness.
  Future<({bool ok, List<String> missingVars, String? bundlePath})>
      repairAppCertificates({required bool isStarted}) async {
    await ensureRuntimeCaTrust(includeProxyEnv: isStarted);
    final st = await verifyCaEnvInUserSession();
    final ok = st.bundleExists && st.envReady;
    appLog(
      'RECOVERY',
      'repairAppCertificates ok=$ok missing=${st.missingVars.join(",")}',
    );
    return (
      ok: ok,
      missingVars: st.missingVars,
      bundlePath: st.bundlePath,
    );
  }

  // ── HTTPS Inspection (MITM) API ───────────────────────────────────────────

  Future<MitmStatus> getMitmStatus() async {
    final res = await dio.get('$baseHttpUrl/mitm/status');
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }

  Future<MitmStatus> updateMitmConfig({
    bool? enabled,
    String? scope,
    bool? autoSplice,
    bool? protectRejectRules,
    bool? redactUrlQuery,
    List<String>? bypassDomains,
  }) async {
    final payload = <String, dynamic>{
      if (enabled != null) 'enabled': enabled,
      if (scope != null) 'scope': scope,
      if (autoSplice != null) 'autoSplice': autoSplice,
      if (protectRejectRules != null) 'protectRejectRules': protectRejectRules,
      if (redactUrlQuery != null) 'redactUrlQuery': redactUrlQuery,
      if (bypassDomains != null) ...{
        'bypassDomains': bypassDomains,
        'hasBypassDomains': true,
      },
    };
    final res = await dio.post('$baseHttpUrl/mitm/config', data: payload);
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }

  Future<MitmStatus> installMitmCA() async {
    final res = await dio.post(
      '$baseHttpUrl/mitm/ca/install',
      options: Options(receiveTimeout: const Duration(seconds: 30)),
    );
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }

  Future<MitmStatus> uninstallMitmCA() async {
    final res = await dio.post(
      '$baseHttpUrl/mitm/ca/uninstall',
      options: Options(receiveTimeout: const Duration(seconds: 30)),
    );
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }

  Future<MitmStatus> regenerateMitmCA({bool reinstall = false}) async {
    final res = await dio.post(
      '$baseHttpUrl/mitm/ca/regenerate',
      data: {'reinstall': reinstall},
      options: Options(receiveTimeout: const Duration(seconds: 30)),
    );
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }

  Future<MitmTelemetry> getMitmTelemetry() async {
    final res = await dio.get('$baseHttpUrl/mitm/telemetry');
    return MitmTelemetry.fromJson(res.data as Map<String, dynamic>);
  }

  Future<int> clearMitmTelemetry({String? host}) async {
    final q = (host != null && host.isNotEmpty)
        ? '?host=${Uri.encodeQueryComponent(host)}'
        : '';
    final res = await dio.delete('$baseHttpUrl/mitm/telemetry$q');
    if (res.data is Map && res.data['cleared'] is num) {
      return (res.data['cleared'] as num).toInt();
    }
    return 0;
  }

  Future<MitmStatus> updateMitmBypass(String host,
      {String action = 'add'}) async {
    final res = await dio.post(
      '$baseHttpUrl/mitm/bypass',
      data: {'host': host, 'action': action},
    );
    return MitmStatus.fromJson(res.data as Map<String, dynamic>);
  }
}
