import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/t_text.dart';
import 'package:provider/provider.dart';

import 'test_env.dart';

class _StubCoreManager extends CoreManager {
  _StubCoreManager(AppStateModel appState)
      : super(
          '127.0.0.1:0',
          null,
          'tok',
          () {},
          appState: appState,
          connectivityStream: const Stream.empty(),
          checkConnectivity: () async => const [],
        ) {
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (opts, handler) {
        if (opts.path == '/luxwig/status') {
          return handler.resolve(Response(
            requestOptions: opts,
            statusCode: 200,
            data: {
              'enabled': false,
              'locked': false,
              'tenantRuleCount': 0,
              'dlpRuleCount': 0,
              'auditBuffered': 0,
              'auditSent': 0,
            },
          ));
        }
        if (opts.path == '/luxwig/config') {
          return handler.resolve(Response(
            requestOptions: opts,
            statusCode: 200,
            data: {'enabled': false, 'policySync': {}},
          ));
        }
        if (opts.path == '/luxwig/audit/recent') {
          return handler.resolve(Response(
            requestOptions: opts,
            statusCode: 200,
            data: {'events': [], 'auditBuffered': 0, 'auditSent': 0},
          ));
        }
        return handler.resolve(Response(
          requestOptions: opts,
          statusCode: 200,
          data: {},
        ));
      },
    ));
  }

  @override
  Future<Setting> getSetting() async => const Setting();

  @override
  Future<List<String>> getSettingInterfaces() async => const ['en0'];

  @override
  Future<MitmStatus> getMitmStatus() async => const MitmStatus();

  @override
  Future<OsCompatInfo?> getOsCompat() async => null;
}

void main() {
  setUpAll(() async {
    installTestEnv();
    await TranslationCache.load();
  });

  testWidgets(
      'LuxWig is completely invisible in Settings until tapping version tile 7 times',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final appState = AppStateModel(ThemeMode.dark, const Locale('en'));
    final core = _StubCoreManager(appState);
    addTearDown(core.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppStateModel>.value(
        value: appState,
        child: MaterialApp(
          theme: ThemeData.dark().copyWith(extensions: const [LuxTokens.dark]),
          home: Scaffold(body: SettingsPage(coreManager: core)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Completely invisible in normal UI!
    expect(find.textContaining('LuxWig'), findsNothing);

    final versionTile =
        find.byKey(const Key('settings_version_easter_egg_hit'));
    await tester.ensureVisible(versionTile);
    await tester.pumpAndSettle();

    // Tap 6 times — still hidden!
    for (var i = 0; i < 6; i++) {
      await tester.tapAt(tester.getTopLeft(versionTile) + const Offset(20, 12));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('LuxWig Undercover Lab'), findsNothing);

    // 7th tap unlocks the hidden lab dialog!
    await tester.tapAt(tester.getTopLeft(versionTile) + const Offset(20, 12));
    await tester.pumpAndSettle();
    expect(find.text('LuxWig Undercover Lab'), findsOneWidget);
    expect(find.text('DORMANT'), findsOneWidget);
  });
}
