import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/dashboard.dart'
    show backgroundUpdateCheckInterval, runBackgroundUpdateCheck;
import 'package:lux/util/notifier.dart';
import 'package:lux/util/updater.dart' show UpdateInfo;

UpdateInfo _makeInfo(String latest, {bool hasUpdate = true}) {
  return UpdateInfo(
    latestVersion: latest,
    currentVersion: '1.50.148',
    notes: 'notes',
    macOSUrl: 'https://example.com/lux.dmg',
    windowsUrl: 'https://example.com/lux.exe',
    hasUpdate: hasUpdate,
  );
}

void main() {
  group('runBackgroundUpdateCheck', () {
    test('notifies once per version, re-notifies on newer version, clears when up to date',
        () async {
      String? pending;
      String? lastNotified;
      int markCheckedCalls = 0;
      final notifiedVersions = <String>[];

      Future<bool> runWith(UpdateInfo? info) => runBackgroundUpdateCheck(
            fetchUpdate: () async => info,
            markChecked: () async => markCheckedCalls++,
            setPendingVersion: (v) async => pending = v,
            getLastNotifiedVersion: () async => lastNotified,
            setLastNotifiedVersion: (v) async => lastNotified = v,
            onNotifyNewVersion: (u) async =>
                notifiedVersions.add(u.latestVersion),
          );

      // 1. First discovery of 1.50.149 -> notifies and records pending + notified.
      expect(await runWith(_makeInfo('1.50.149')), isTrue);
      expect(pending, '1.50.149');
      expect(lastNotified, '1.50.149');
      expect(notifiedVersions, ['1.50.149']);
      expect(markCheckedCalls, 1);

      // 2. Next periodic check still sees 1.50.149 -> no duplicate notification.
      expect(await runWith(_makeInfo('1.50.149')), isFalse);
      expect(pending, '1.50.149');
      expect(lastNotified, '1.50.149');
      expect(notifiedVersions, ['1.50.149']);
      expect(markCheckedCalls, 2);

      // 3. Newer release 1.50.150 lands -> notifies once for 1.50.150.
      expect(await runWith(_makeInfo('1.50.150')), isTrue);
      expect(pending, '1.50.150');
      expect(lastNotified, '1.50.150');
      expect(notifiedVersions, ['1.50.149', '1.50.150']);

      // 4. User updates and feed reports up-to-date -> clears persisted markers.
      expect(await runWith(_makeInfo('1.50.150', hasUpdate: false)), isFalse);
      expect(pending, isNull);
      expect(lastNotified, isNull);
    });

    test('background update interval is 2 hours', () {
      expect(backgroundUpdateCheckInterval, const Duration(hours: 2));
    });
  });

  group('Notifier helpers', () {
    test('escapeAppleScriptString escapes quotes, backslashes, and newlines', () {
      expect(
        escapeAppleScriptString('Lux "1.50.150"\nLine\\2\rDone'),
        r'Lux \"1.50.150\" Line\\2 Done',
      );
    });

    test('tapping new_release notification invokes onUpdateNotificationTap',
        () async {
      final n = Notifier();
      int taps = 0;
      n.onUpdateNotificationTap = () async {
        taps++;
      };

      n.onDidReceiveNotificationResponse(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          payload: notifierPayloadNewRelease,
        ),
      );

      await Future<void>.delayed(Duration.zero);
      expect(taps, 1);
    });
  });
}
