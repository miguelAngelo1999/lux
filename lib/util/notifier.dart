import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:lux/const/const.dart';
import 'package:lux/util/app_log.dart';
import 'package:url_launcher/url_launcher.dart';

/// Escapes a string for safe embedding inside an AppleScript double-quoted
/// literal (`"..."`).
String escapeAppleScriptString(String input) {
  return input
      .replaceAll('\\', '\\\\')
      .replaceAll('"', '\\"')
      .replaceAll('\r', ' ')
      .replaceAll('\n', ' ');
}

/// Default cooldown for suppressing duplicate desktop notification bursts.
const Duration defaultNotificationCooldown = Duration(seconds: 60);

/// Returns `true` when [text] describes a transient localhost/connection-refused
/// socket failure (including localized Windows PT-BR messages and errno 1225).
bool isTransientConnectionRefusedText(String text) {
  final lower = text.toLowerCase();
  if (lower.isEmpty) return false;
  return lower.contains('o computador remoto recusou') ||
      lower.contains('recusou a conexão') ||
      lower.contains('recusou a conexao') ||
      lower.contains('connection refused') ||
      lower.contains('econnrefused') ||
      lower.contains('errno = 1225') ||
      lower.contains('errno=1225') ||
      lower.contains('os error: 1225') ||
      lower.contains('os error: 111') ||
      lower.contains('os error: 61') ||
      lower.contains('socketexception') &&
          (lower.contains('127.0.0.1') ||
              lower.contains('localhost') ||
              lower.contains('::1') ||
              lower.contains('recusou') ||
              lower.contains('refused') ||
              lower.contains('1225'));
}

/// Sanitizes a desktop notification body before sending it to the OS.
///
/// - Returns `null` when the notification should be suppressed (e.g. transient
///   `DioException [connection error]` or localhost `SocketException` errors).
/// - Never lets raw `DioException [...]` / `SocketException` stack dumps reach
///   Windows Action Center or macOS Notification Center.
String? sanitizeNotificationBody(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  final lower = trimmed.toLowerCase();
  if (lower.contains('dioexception [connection error]') ||
      lower.contains('dioexception [connection timeout]') ||
      lower.contains('dioexception [receive timeout]') ||
      lower.contains('dioexception [send timeout]') ||
      isTransientConnectionRefusedText(trimmed)) {
    return null;
  }

  if (lower.contains('dioexception [')) {
    // Convert any other raw DioException dump into a concise, safe message.
    if (lower.contains('bad response') || lower.contains('status code')) {
      return 'Lux encountered a request error. Please try again.';
    }
    if (lower.contains('cancel')) {
      return null;
    }
    return 'Lux encountered a connection error. Please try again.';
  }

  if (lower.contains('socketexception:')) {
    return 'Connection error. Please check your network and try again.';
  }

  // Collapse excessive whitespace and cap toast body length cleanly.
  final singleLine = trimmed.replaceAll(RegExp(r'\s+'), ' ');
  if (singleLine.length > 260) {
    return '${singleLine.substring(0, 257)}...';
  }
  return singleLine;
}

/// Deduplicates identical notification keys within a configurable [cooldown].
class NotificationRateLimiter {
  NotificationRateLimiter({this.cooldown = defaultNotificationCooldown});

  final Duration cooldown;
  final Map<String, DateTime> _lastSent = {};

  bool shouldAllow(String key, {DateTime? now}) {
    final normalized = key.trim().toLowerCase();
    if (normalized.isEmpty) return false;
    final ts = now ?? DateTime.now();
    final prev = _lastSent[normalized];
    if (prev != null && ts.difference(prev) < cooldown) {
      return false;
    }
    _lastSent[normalized] = ts;
    // Keep map bounded in long-running sessions.
    if (_lastSent.length > 128) {
      _lastSent.removeWhere((_, sentAt) => ts.difference(sentAt) >= cooldown);
    }
    return true;
  }

  void reset() => _lastSent.clear();
}

class Notifier {
  final _appName = "Lux";
  final flutterLocalNotificationsPlugin = FlutterLocalNotificationsPlugin();
  final NotificationRateLimiter _rateLimiter = NotificationRateLimiter();
  var id = 0;
  bool _macPermissionsRequested = false;
  bool _suppressAll = false;

  /// Live macOS notification permission status (`true` = allowed/provisional,
  /// `false` = off / not determined, `null` = not checked yet or non-macOS).
  final ValueNotifier<bool?> macOSNotificationsEnabledNotifier =
      ValueNotifier<bool?>(null);

  /// Optional test hooks so unit/widget tests can simulate macOS notification
  /// states without hitting UNUserNotificationCenter or launching System Settings.
  @visibleForTesting
  bool? debugIsMacOSOverride;
  @visibleForTesting
  Future<bool?> Function()? debugCheckMacOSNotifications;
  @visibleForTesting
  Future<bool?> Function()? debugRequestMacOSNotifications;
  @visibleForTesting
  Future<bool> Function()? debugOpenMacOSNotificationSettings;
  @visibleForTesting
  void Function(String body, String? payload, String title)? debugOnShow;
  @visibleForTesting
  DateTime Function()? debugClock;

  bool get isMacOSPlatform => debugIsMacOSOverride ?? Platform.isMacOS;

  /// Silences all future notifications (called when exiting so shutdown races
  /// can never flash trailing error toasts).
  void suppressDuringShutdown() {
    _suppressAll = true;
  }

  @visibleForTesting
  void resetForTest() {
    _suppressAll = false;
    _rateLimiter.reset();
    debugOnShow = null;
    debugClock = null;
    debugIsMacOSOverride = null;
  }

  /// Optional handler invoked when the user clicks a `new_release` OS
  /// notification. Wired by Home to bring the Lux window forward and open the
  /// in-app update confirmation dialog.
  Future<void> Function()? onUpdateNotificationTap;

  Future<void> ensureInitialized() async {
    final DarwinInitializationSettings initializationSettingsDarwin =
        DarwinInitializationSettings(
      // Do not trigger the OS permission prompt before the window is visible;
      // Dashboard runs a polite first-install prompt and requests permission
      // interactively once the UI is ready (and AppSidebar lets the user
      // re-enable notifications anytime if off).
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
      defaultPresentAlert: true,
      defaultPresentBanner: true,
      defaultPresentList: true,
      defaultPresentSound: true,
    );

    WindowsInitializationSettings initializationSettingsWindows =
        WindowsInitializationSettings(
      iconPath: Paths.appIcon,
      appName: _appName,
      appUserModelId: 'com.igoogolx.lux',
      //keep guid the same as inno setup
      guid: '80DF132E-434A-4DAB-9BC8-48A79C8383B9',
    );

    final InitializationSettings initializationSettings =
        InitializationSettings(
      macOS: initializationSettingsDarwin,
      windows: initializationSettingsWindows,
    );
    try {
      await flutterLocalNotificationsPlugin.initialize(
          settings: initializationSettings,
          onDidReceiveNotificationResponse: onDidReceiveNotificationResponse);
    } catch (e) {
      debugPrint('[Notifier] init failed (non-fatal on legacy OS): $e');
    }
  }

  /// Queries macOS UNUserNotificationCenter authorization status and updates
  /// [macOSNotificationsEnabledNotifier]. Returns `true` on non-macOS.
  Future<bool> refreshMacOSNotificationStatus() async {
    if (!isMacOSPlatform) return true;
    try {
      if (debugCheckMacOSNotifications != null) {
        final enabled = await debugCheckMacOSNotifications!();
        if (enabled != null) {
          macOSNotificationsEnabledNotifier.value = enabled;
          return enabled;
        }
        return true;
      }
      final mac = flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin>();
      if (mac == null) return true;
      final perms = await mac.checkPermissions();
      if (perms == null) return true;
      final enabled = perms.isEnabled || perms.isProvisionalEnabled;
      macOSNotificationsEnabledNotifier.value = enabled;
      return enabled;
    } catch (e) {
      debugPrint('[Notifier] macOS permission check failed: $e');
      return macOSNotificationsEnabledNotifier.value ?? true;
    }
  }

  /// Explicitly requests macOS notification permissions (alert, badge, sound),
  /// refreshes [macOSNotificationsEnabledNotifier], and returns whether
  /// notifications are now enabled.
  Future<bool> requestMacOSNotificationPermission() async {
    if (!isMacOSPlatform) return true;
    _macPermissionsRequested = true;
    try {
      if (debugRequestMacOSNotifications != null) {
        final granted = await debugRequestMacOSNotifications!();
        final current = await refreshMacOSNotificationStatus();
        final enabled = granted == true || current;
        macOSNotificationsEnabledNotifier.value = enabled;
        return enabled;
      }
      final mac = flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin>();
      if (mac == null) return true;
      final granted = await mac.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      if (granted == true) {
        macOSNotificationsEnabledNotifier.value = true;
        return true;
      }
      return await refreshMacOSNotificationStatus();
    } catch (e) {
      debugPrint('[Notifier] macOS permission request failed: $e');
      return false;
    }
  }

  /// Opens macOS System Settings → Notifications (directing to Lux when
  /// supported on macOS 13+, with fallback to the Notifications pane).
  Future<bool> openMacOSNotificationSettings() async {
    if (!isMacOSPlatform) return false;
    if (debugOpenMacOSNotificationSettings != null) {
      return await debugOpenMacOSNotificationSettings!();
    }
    const candidates = [
      'x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.github.igoogolx.lux',
      'x-apple.systempreferences:com.apple.Notifications-Settings.extension',
      'x-apple.systempreferences:com.apple.preference.notifications',
    ];
    for (final uri in candidates) {
      try {
        final res = await Process.run('/usr/bin/open', [uri]);
        if (res.exitCode == 0) return true;
      } catch (e) {
        debugPrint('[Notifier] open $uri failed: $e');
      }
    }
    return false;
  }

  Future<bool> _ensureMacOSAuthorized() async {
    try {
      final currentlyEnabled = await refreshMacOSNotificationStatus();
      if (currentlyEnabled) return true;
      if (!_macPermissionsRequested) {
        return await requestMacOSNotificationPermission();
      }
      return false;
    } catch (e) {
      debugPrint('[Notifier] macOS permission check failed: $e');
      return true;
    }
  }

  Future<void> _showMacOSAppleScriptFallback(String title, String body) async {
    try {
      final safeBody = escapeAppleScriptString(body);
      final safeTitle = escapeAppleScriptString(title);
      await Process.run(
        '/usr/bin/osascript',
        ['-e', 'display notification "$safeBody" with title "$safeTitle"'],
      );
    } catch (e) {
      debugPrint('[Notifier] osascript fallback failed (non-fatal): $e');
    }
  }

  Future<void> show(String body, [String? payload, String? title]) async {
    if (_suppressAll) {
      debugPrint('[Notifier] suppressed during shutdown: $body');
      return;
    }

    final sanitizedBody = sanitizeNotificationBody(body);
    if (sanitizedBody == null) {
      debugPrint('[Notifier] suppressed raw/transient notification: $body');
      return;
    }

    final resolvedTitle = (title != null && title.isNotEmpty)
        ? title
        : (isMacOSPlatform ? _appName : "");

    final dedupeKey = '$resolvedTitle|$sanitizedBody';
    if (!_rateLimiter.shouldAllow(dedupeKey, now: debugClock?.call())) {
      debugPrint('[Notifier] suppressed duplicate notification: $sanitizedBody');
      return;
    }

    if (debugOnShow != null) {
      debugOnShow!(sanitizedBody, payload, resolvedTitle);
      return;
    }

    if (isMacOSPlatform) {
      final authorized = await _ensureMacOSAuthorized();
      if (!authorized) {
        appLog(
          'NOTIF',
          'macOS UNUserNotificationCenter unauthorized (ad-hoc/disabled) — using osascript fallback',
        );
        await _showMacOSAppleScriptFallback(
          resolvedTitle.isNotEmpty ? resolvedTitle : _appName,
          sanitizedBody,
        );
        return;
      }
    }

    NotificationDetails notificationDetails = NotificationDetails(
      macOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBanner: true,
        presentList: true,
        presentSound: true,
        categoryIdentifier: 'plainCategory',
      ),
      windows: WindowsNotificationDetails(),
    );

    try {
      await flutterLocalNotificationsPlugin.show(
          id: id++,
          title: resolvedTitle,
          body: sanitizedBody,
          notificationDetails: notificationDetails,
          payload: payload);
    } catch (e) {
      debugPrint('[Notifier] show failed (non-fatal): $e');
    }
  }

  void onDidReceiveNotificationResponse(
      NotificationResponse notificationResponse) async {
    final String? payload = notificationResponse.payload;
    if (notificationResponse.payload != null) {
      if (notificationResponse.payload == notifierPayloadNewRelease) {
        final handler = onUpdateNotificationTap;
        if (handler != null) {
          await handler();
        } else {
          launchUrl(Uri.parse(latestReleaseUrl));
        }
      }
      debugPrint('notification payload: $payload');
    }
  }
}

const notifierPayloadNewRelease = "new_release";

final notifier = Notifier();
