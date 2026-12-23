// Settings page behaviour and layout.
//
// The sidebar and live search were the parts the previous build got wrong: a
// search only filtered the category you happened to be looking at, and rows
// whose stored value was no longer offered threw on build. These drive the real
// page against a fake core so both are covered without a device.

import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/core/policy_config.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/util/t_text.dart';
import 'package:provider/provider.dart';

import 'test_env.dart';

class FakeCore extends CoreManager {
  FakeCore({
    Setting? setting,
    this.interfaces = const ['en0', 'en1'],
    this.failSave = false,
    this.policyStatus = PolicyStatus.unmanaged,
  })  : setting = setting ?? const Setting(),
        super('127.0.0.1:1', null, 'test-token', _noop);

  static void _noop() {}

  Setting setting;
  List<String> interfaces;
  bool failSave;
  PolicyStatus policyStatus;

  final List<Setting> saved = [];

  @override
  Future<Setting> getSetting() async => setting;

  @override
  Future<List<String>> getSettingInterfaces() async => List.of(interfaces);

  @override
  Future<PolicyStatus> getPolicyStatus() async {
    appState.updatePolicyStatus(policyStatus);
    return policyStatus;
  }

  @override
  Future<void> saveSetting(Setting s) async {
    if (failSave) throw Exception('core refused the write');
    saved.add(s);
    setting = s;
  }
}

Future<void> pumpSettings(
  WidgetTester tester,
  FakeCore core, {
  Size size = const Size(1100, 800),
  PolicyStatus policyStatus = PolicyStatus.unmanaged,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final appState = AppStateModel(ThemeMode.light, const Locale('en'))
    ..updatePolicyStatus(policyStatus);

  await tester.pumpWidget(
    ChangeNotifierProvider<AppStateModel>.value(
      value: appState,
      child: MaterialApp(
        home: Scaffold(body: SettingsPage(coreManager: core)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    installTestEnv();
    await TranslationCache.load();
  });

  group('settings filter pills', () {
    testWidgets('every category pill is offered alongside All', (tester) async {
      await pumpSettings(tester, FakeCore());
      for (final label in [
        'All',
        'Updates',
        'General',
        'Network',
        'DNS',
        'Recovery',
        'TUN / Mixed',
        'Privacy',
        'Advanced',
      ]) {
        expect(find.text(label), findsWidgets, reason: '$label missing');
      }
    });

    testWidgets('selecting a category pill filters to only that section',
        (tester) async {
      await pumpSettings(tester, FakeCore());
      // All is selected on open, so General rows are immediately visible.
      expect(find.text('Auto Launch'), findsWidgets);

      await tester.tap(find.byKey(const Key('settings-filter-dns')));
      await tester.pumpAndSettle();
      expect(find.text('Fake IP'), findsWidgets);
      expect(find.text('Hijack DNS'), findsWidgets);
      expect(find.text('Auto Launch'), findsNothing);

      // Tapping All restores the full single-pane view.
      await tester.tap(find.byKey(const Key('settings-filter-all')));
      await tester.pumpAndSettle();
      expect(find.text('Auto Launch'), findsWidgets);
    });
  });

  group('settings search', () {
    // The point of search: find a row without knowing which category holds it.
    testWidgets('matches rows in categories other than the selected one',
        (tester) async {
      await pumpSettings(tester, FakeCore());
      await tester.enterText(find.byType(TextField).first, 'quic');
      await tester.pumpAndSettle();

      expect(find.text('Block QUIC'), findsWidgets);
    });

    testWidgets('a query matching nothing says so rather than showing a blank pane',
        (tester) async {
      await pumpSettings(tester, FakeCore());
      await tester.enterText(
          find.byType(TextField).first, 'zzz-not-a-setting-zzz');
      await tester.pumpAndSettle();

      expect(find.textContaining('No settings match'), findsOneWidget);
    });

    testWidgets('clearing the query restores the category view', (tester) async {
      await pumpSettings(tester, FakeCore());
      await tester.enterText(find.byType(TextField).first, 'quic');
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '');
      await tester.pumpAndSettle();

      expect(find.textContaining('No settings match'), findsNothing);
      expect(find.text('General'), findsWidgets);
    });
  });

  group('settings writes', () {
    testWidgets('flipping a switch writes through to the core', (tester) async {
      final core = FakeCore(setting: const Setting(autoLaunch: false));
      await pumpSettings(tester, core);

      await tester.enterText(find.byType(TextField).first, 'launch');
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();

      expect(core.saved, isNotEmpty);
      expect(core.saved.last.autoLaunch, isTrue);
    });

    testWidgets('a rejected write surfaces an error and keeps the stored value',
        (tester) async {
      final core =
          FakeCore(setting: const Setting(autoLaunch: false), failSave: true);
      await pumpSettings(tester, core);

      await tester.enterText(find.byType(TextField).first, 'launch');
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();

      expect(core.saved, isEmpty);
      expect(core.setting.autoLaunch, isFalse);
      expect(find.byType(SnackBar), findsOneWidget);
    });
  });

  // A fixed-width column holding Material's default 48x48 icon buttons is how
  // the rules page ended up rendering its delete button past the row's edge,
  // where it could not be clicked. Pumping at several widths catches that class
  // of bug rather than waiting for someone to notice a missing control.
  group('layout holds at different window widths', () {
    for (final size in const [
      Size(640, 480),
      Size(700, 600),
      Size(900, 700),
      Size(1400, 900),
    ]) {
      testWidgets('settings at ${size.width.toInt()}x${size.height.toInt()}',
          (tester) async {
        await pumpSettings(tester, FakeCore(), size: size);
        expect(tester.takeException(), isNull);

        for (final id in ['updates', 'general', 'network', 'tun', 'dns', 'recovery', 'privacy', 'advanced']) {
          await tester.tap(find.byKey(Key('settings-filter-$id')));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull,
              reason: '$id overflows at ${size.width}');
        }
      });
    }
  });

  group('filter pill bar horizontal wheel/trackpad scrolling', () {
    testWidgets('vertical mouse wheel scrolls filter pills horizontally',
        (tester) async {
      await pumpSettings(tester, FakeCore(), size: const Size(460, 700));
      final scrollFinder = find.byKey(const Key('settings-filter-scroll'));
      final controller =
          tester.widget<SingleChildScrollView>(scrollFinder).controller!;
      expect(controller.position.maxScrollExtent, greaterThan(0));
      expect(controller.offset, 0.0);

      final center = tester.getCenter(scrollFinder);
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(center));
      await tester.pump();

      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
      await tester.pumpAndSettle();
      final afterDown = controller.offset;
      expect(afterDown, greaterThan(0));

      await tester.sendEventToBinding(pointer.scroll(const Offset(0, -120)));
      await tester.pumpAndSettle();
      expect(controller.offset, lessThan(afterDown));
    });

    testWidgets('horizontal wheel scrolls normally without double-scrolling',
        (tester) async {
      await pumpSettings(tester, FakeCore(), size: const Size(460, 700));
      final scrollFinder = find.byKey(const Key('settings-filter-scroll'));
      final controller =
          tester.widget<SingleChildScrollView>(scrollFinder).controller!;
      final maxExtent = controller.position.maxScrollExtent;
      expect(maxExtent, greaterThan(0));

      final center = tester.getCenter(scrollFinder);
      final pointer = TestPointer(2, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(center));
      await tester.pump();

      final delta = maxExtent > 80 ? 80.0 : maxExtent * 0.5;
      await tester.sendEventToBinding(pointer.scroll(Offset(delta, 0)));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(delta, 1.0));
    });

    testWidgets('vertical trackpad pan scrolls filter pills horizontally',
        (tester) async {
      await pumpSettings(tester, FakeCore(), size: const Size(460, 700));
      final scrollFinder = find.byKey(const Key('settings-filter-scroll'));
      final controller =
          tester.widget<SingleChildScrollView>(scrollFinder).controller!;
      expect(controller.position.maxScrollExtent, greaterThan(0));
      expect(controller.offset, 0.0);

      final center = tester.getCenter(scrollFinder);
      final trackpad = TestPointer(3, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(trackpad.panZoomStart(center));
      await tester.sendEventToBinding(
          trackpad.panZoomUpdate(center, pan: const Offset(0, -80)));
      await tester.sendEventToBinding(trackpad.panZoomEnd());
      await tester.pumpAndSettle();

      expect(controller.offset, greaterThan(0));
    });
  });

  group('Shared / Community PC Policy card & credential-prompt deduplication',
      () {
    testWidgets(
        'unmanaged policy starts collapsed with only the single local picker',
        (tester) async {
      await pumpSettings(
        tester,
        FakeCore(),
        size: const Size(1100, 1200),
      );
      await tester.tap(find.byKey(const Key('settings-filter-general')));
      await tester.pumpAndSettle();

      // Card header is present and shows Not configured; body is hidden.
      expect(find.byKey(const Key('settings-shared-pc-policy-card')),
          findsOneWidget);
      expect(find.text('Not configured'), findsOneWidget);
      expect(find.text('Require fresh credentials'), findsNothing);
      expect(find.byKey(const Key('settings-apply-machine-policy-button')),
          findsNothing);

      // Strictly one credential-prompt picker (the local per-user one).
      expect(find.text('Prompt for credentials on login'), findsOneWidget);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);
    });

    testWidgets(
        'expanding policy card hides duplicate local picker; collapsing restores it',
        (tester) async {
      await pumpSettings(
        tester,
        FakeCore(),
        size: const Size(1100, 1200),
      );
      await tester.tap(find.byKey(const Key('settings-filter-general')));
      await tester.pumpAndSettle();

      final toggle = find.byKey(const Key('settings-shared-pc-policy-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      // Expanded: policy controls appear, standalone local picker disappears.
      expect(find.text('Require fresh credentials'), findsOneWidget);
      expect(find.text('Also prompt administrator accounts'), findsOneWidget);
      expect(find.byKey(const Key('settings-apply-machine-policy-button')),
          findsOneWidget);
      expect(find.text('Prompt for credentials on login'), findsNothing);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);

      // Switching Require fresh credentials to Off hides the admin toggle.
      await tester.tap(find.text('Off'));
      await tester.pumpAndSettle();
      expect(find.text('Also prompt administrator accounts'), findsNothing);
      await tester.tap(find.text('On login & restart'));
      await tester.pumpAndSettle();
      expect(find.text('Also prompt administrator accounts'), findsOneWidget);

      // Collapse again: policy body hides, local picker returns.
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(find.text('Require fresh credentials'), findsNothing);
      expect(find.text('Prompt for credentials on login'), findsOneWidget);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);
    });

    testWidgets(
        'managed policy starts expanded and hides standalone local picker even when collapsed',
        (tester) async {
      const managedStatus = PolicyStatus(
        managed: true,
        isAdmin: true,
        isRestricted: false,
        policy: MachinePolicy(
          version: 1,
          promptCredsOnLogin: 'always',
          restrictStandardUsers: true,
          clearCredsOnLogoff: true,
          allowProxySwitching: true,
          lockQuit: false,
          defaultMode: 'mixed',
        ),
      );
      await pumpSettings(
        tester,
        FakeCore(policyStatus: managedStatus),
        size: const Size(1100, 1400),
        policyStatus: managedStatus,
      );
      await tester.tap(find.byKey(const Key('settings-filter-general')));
      await tester.pumpAndSettle();

      expect(find.text('Active'), findsOneWidget);
      expect(find.text('Require fresh credentials'), findsOneWidget);
      expect(find.byKey(const Key('settings-remove-machine-policy-button')),
          findsOneWidget);
      expect(find.text('Prompt for credentials on login'), findsNothing);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);

      // Even if admin collapses the card, the local override stays hidden.
      final toggle = find.byKey(const Key('settings-shared-pc-policy-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(find.text('Require fresh credentials'), findsNothing);
      expect(find.text('Prompt for credentials on login'), findsNothing);
      expect(find.text('On login & restart'), findsNothing);
      expect(find.text('On every app open'), findsNothing);
    });

    testWidgets(
        'search for shared/policy/credentials never renders duplicate pickers',
        (tester) async {
      await pumpSettings(
        tester,
        FakeCore(),
        size: const Size(1100, 1200),
      );

      // Unmanaged & collapsed: searching "shared" shows strictly 1 picker.
      await tester.enterText(find.byType(TextField).first, 'shared');
      await tester.pumpAndSettle();
      expect(find.text('Prompt for credentials on login'), findsOneWidget);
      expect(find.byKey(const Key('settings-shared-pc-policy-card')),
          findsOneWidget);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);

      // Expanding card within search results hides local picker (still 1).
      await tester.tap(find.byKey(const Key('settings-shared-pc-policy-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('Prompt for credentials on login'), findsNothing);
      expect(find.text('Require fresh credentials'), findsOneWidget);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);

      // Searching "credentials" while expanded still finds the policy card.
      await tester.enterText(find.byType(TextField).first, 'credentials');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings-shared-pc-policy-card')),
          findsOneWidget);
      expect(find.text('Require fresh credentials'), findsOneWidget);
      expect(find.text('On login & restart'), findsOneWidget);
      expect(find.text('On every app open'), findsOneWidget);
    });
  });
}
