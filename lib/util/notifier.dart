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

class Notifier {
  final _appName = "Lux";
  final flutterLocalNotificationsPlugin = FlutterLocalNotificationsPlugin();
  var id = 0;
  bool _macPermissionsRequested = false;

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

  bool get isMacOSPlatform => debugIsMacOSOverride ?? Platform.isMacOS;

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
    final resolvedTitle = (title != null && title.isNotEmpty)
        ? title
        : (Platform.isMacOS ? _appName : "");

    if (Platform.isMacOS) {
      final authorized = await _ensureMacOSAuthorized();
      if (!authorized) {
        appLog(
          'NOTIF',
          'macOS UNUserNotificationCenter unauthorized (ad-hoc/disabled) — using osascript fallback',
        );
        await _showMacOSAppleScriptFallback(
          resolvedTitle.isNotEmpty ? resolvedTitle : _appName,
          body,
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
          body: body,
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
