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

  /// Optional handler invoked when the user clicks a `new_release` OS
  /// notification. Wired by Home to bring the Lux window forward and open the
  /// in-app update confirmation dialog.
  Future<void> Function()? onUpdateNotificationTap;

  Future<void> ensureInitialized() async {
    final DarwinInitializationSettings initializationSettingsDarwin =
        DarwinInitializationSettings(
      // Without an alert permission request macOS never shows the "allow
      // notifications?" prompt and silently drops every notification, so
      // Lux showed none. Ask once at init (macOS remembers the answer).
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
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

  Future<bool> _ensureMacOSAuthorized() async {
    try {
      final mac = flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin>();
      if (mac == null) return true;
      var perms = await mac.checkPermissions();
      if (perms == null) return true;
      if (perms.isEnabled || perms.isProvisionalEnabled) return true;
      if (!_macPermissionsRequested) {
        _macPermissionsRequested = true;
        final granted = await mac.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        );
        if (granted == true) return true;
        perms = await mac.checkPermissions();
        if (perms != null && (perms.isEnabled || perms.isProvisionalEnabled)) {
          return true;
        }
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
