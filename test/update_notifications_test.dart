import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/dashboard.dart'
    show backgroundUpdateCheckInterval, runBackgroundUpdateCheck;
import 'package:lux/l10n/app_localizations.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/updater.dart'
    show
        UpdateInfo,
        clearUpdaterMessengerKey,
        setUpdaterMessengerKey,
        showUpdateDialog;
import 'package:lux/widget/app_sidebar.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/mac_notification_prompt.dart';
import 'package:provider/provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _FakeSidebarCore extends CoreManager {
  _FakeSidebarCore(AppStateModel appState)
      : super('127.0.0.1:1', null, 'token', _noop, appState: appState);
  static void _noop() {}

  @override
  Future<Setting> getSetting() async => Setting.fromJson({'mode': 'mixed'});

  @override
  Future<WebSocketChannel?> getTrafficChannel() async => null;
}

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

    test('macOS permission refresh, request granted, and denied fallback', () async {
      final n = Notifier()..debugIsMacOSOverride = true;
      var enabledState = false;
      var openSettingsCalls = 0;

      n.debugCheckMacOSNotifications = () async => enabledState;
      n.debugRequestMacOSNotifications = () async => enabledState;
      n.debugOpenMacOSNotificationSettings = () async {
        openSettingsCalls++;
        return true;
      };

      expect(await n.refreshMacOSNotificationStatus(), isFalse);
      expect(n.macOSNotificationsEnabledNotifier.value, isFalse);

      // Still denied on request -> remains false, settings opener works.
      expect(await n.requestMacOSNotificationPermission(), isFalse);
      expect(n.macOSNotificationsEnabledNotifier.value, isFalse);
      expect(await n.openMacOSNotificationSettings(), isTrue);
      expect(openSettingsCalls, 1);

      // Once user enables notifications, refresh flips notifier to true.
      enabledState = true;
      expect(await n.refreshMacOSNotificationStatus(), isTrue);
      expect(n.macOSNotificationsEnabledNotifier.value, isTrue);
    });
  });

  group('Update snackbar sidebar scoping', () {
    testWidgets('showUpdateDialog renders inside content pane and never overlaps sidebar',
        (tester) async {
      final contentMessengerKey = GlobalKey<ScaffoldMessengerState>();
      setUpdaterMessengerKey(contentMessengerKey);
      addTearDown(() => clearUpdaterMessengerKey(contentMessengerKey));

      late BuildContext outerContext;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Builder(
            builder: (context) {
              // Mirrors Dashboard: outer Scaffold spans sidebar + content pane,
              // while contentMessengerKey wraps ONLY the content pane.
              outerContext = context;
              return Scaffold(
                body: Row(
                  children: [
                    const SizedBox(
                      key: Key('test-sidebar'),
                      width: 180,
                      height: 600,
                    ),
                    Expanded(
                      child: ScaffoldMessenger(
                        key: contentMessengerKey,
                        child: const Scaffold(
                          key: Key('test-content-scaffold'),
                          body: SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );

      // Invoke from outerContext (above contentMessengerKey, like Dashboard/Home).
      await showUpdateDialog(outerContext, _makeInfo('1.50.153'));
      await tester.pumpAndSettle();

      final snackFinder = find.text('Lux 1.50.153 available');
      expect(snackFinder, findsOneWidget);

      final sidebarRect = tester.getRect(find.byKey(const Key('test-sidebar')));
      final snackRect = tester.getRect(find.byType(SnackBar));
      expect(
        snackRect.left,
        greaterThanOrEqualTo(sidebarRect.right),
        reason: 'Update snackbar must start at or right of the sidebar edge',
      );
    });
  });

  group('macOS notification prompt & sidebar button', () {
    testWidgets('first-install dialog respects Not Now and Allow Notifications',
        (tester) async {
      final n = Notifier()..debugIsMacOSOverride = true;
      var requestCalls = 0;
      var openSettingsCalls = 0;
      n.debugCheckMacOSNotifications = () async => false;
      n.debugRequestMacOSNotifications = () async {
        requestCalls++;
        return false; // simulate denied / ad-hoc requiring System Settings
      };
      n.debugOpenMacOSNotificationSettings = () async {
        openSettingsCalls++;
        return true;
      };

      final contentMessengerKey = GlobalKey<ScaffoldMessengerState>();
      late BuildContext hostContext;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: ScaffoldMessenger(
            key: contentMessengerKey,
            child: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostContext = ctx;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );

      // 1. "Not Now" dismisses without requesting OS permission.
      final f1 = showMacOSNotificationPromptDialog(
        hostContext,
        messengerKey: contentMessengerKey,
        notifierInstance: n,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('macos-notif-prompt-allow')), findsOneWidget);
      await tester.tap(find.byKey(const Key('macos-notif-prompt-later')));
      await tester.pumpAndSettle();
      await f1;
      expect(requestCalls, 0);
      expect(openSettingsCalls, 0);

      // 2. "Allow Notifications" requests permission, then opens System Settings
      //    and shows guidance snackbar when still disabled.
      final f2 = showMacOSNotificationPromptDialog(
        hostContext,
        messengerKey: contentMessengerKey,
        notifierInstance: n,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('macos-notif-prompt-allow')));
      await tester.pumpAndSettle();
      await f2;
      expect(requestCalls, 1);
      expect(openSettingsCalls, 1);
      expect(
        find.text('Turn on Allow Notifications for Lux in System Settings'),
        findsOneWidget,
      );
    });

    testWidgets('AppSidebar shows Allow Notifications button on macOS only when off',
        (tester) async {
      final prevIsMac = notifier.debugIsMacOSOverride;
      final prevCheck = notifier.debugCheckMacOSNotifications;
      final prevVal = notifier.macOSNotificationsEnabledNotifier.value;
      addTearDown(() {
        notifier.debugIsMacOSOverride = prevIsMac;
        notifier.debugCheckMacOSNotifications = prevCheck;
        notifier.macOSNotificationsEnabledNotifier.value = prevVal;
      });

      notifier.debugIsMacOSOverride = true;
      notifier.debugCheckMacOSNotifications = () async => false;
      notifier.macOSNotificationsEnabledNotifier.value = false;

      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final core = _FakeSidebarCore(appState);
      const tabs = [
        AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
        AppSidebarTab(glyph: LuxGlyph.settings, label: 'Settings'),
      ];

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: appState,
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: const [Locale('en')],
            home: Builder(
              builder: (context) {
                initTr(context);
                return Scaffold(
                  body: Row(
                    children: [
                      AppSidebar(
                        tabs: tabs,
                        selectedIndex: 0,
                        onSelected: (_) {},
                        coreManager: core,
                      ),
                      const Expanded(child: SizedBox()),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Visible when macOS notifications are off.
      expect(find.byKey(const Key('sidebar-enable-notifications')), findsOneWidget);

      // Disappears immediately once macOS notifications are enabled.
      notifier.macOSNotificationsEnabledNotifier.value = true;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sidebar-enable-notifications')), findsNothing);
    });
  });
}
