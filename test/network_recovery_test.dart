import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/util/network_recovery.dart';
import 'package:lux/util/proxy_env.dart';
import 'package:lux/util/t_text.dart';
import 'package:provider/provider.dart';

import 'test_env.dart';

class _FakeRecoveryCore extends CoreManager {
  _FakeRecoveryCore({
    this.failInitialLoad = false,
    bool initialStarted = false,
    this.flushResult = const RecoveryActionResult(
      ok: true,
      summary: 'DNS cache flushed',
    ),
    this.resetResult = const RecoveryActionResult(
      ok: true,
      summary: 'System proxy and DNS restored',
      stoppedProxy: false,
    ),
  }) : super('127.0.0.1:1', null, 'test-token', _noop) {
    appState.updateIsStarted(initialStarted);
  }

  static void _noop() {}

  bool failInitialLoad;
  RecoveryActionResult flushResult;
  RecoveryActionResult resetResult;
  ({bool ok, List<String> missingVars, String? bundlePath}) certResult = const (
    ok: true,
    missingVars: <String>[],
    bundlePath: '/tmp/proxy_ca_bundle.pem',
  );

  int flushDnsCalls = 0;
  int resetProxyCalls = 0;
  int closeConnectionsCalls = 0;
  final List<bool> repairCertStartedArgs = [];

  @override
  Future<Setting> getSetting() async {
    if (failInitialLoad) {
      throw DioException(
        requestOptions: RequestOptions(path: '/setting'),
        type: DioExceptionType.connectionError,
        error: const SocketException(
          'Connection refused',
          osError: OSError('Connection refused', 61),
          port: 59387,
        ),
      );
    }
    return const Setting();
  }

  @override
  Future<List<String>> getSettingInterfaces() async => ['en0'];

  @override
  Future<void> ensureCoreRunning() async {
    if (failInitialLoad) throw Exception('offline');
  }

  @override
  Future<RecoveryActionResult> flushDns() async {
    flushDnsCalls++;
    return flushResult;
  }

  @override
  Future<RecoveryActionResult> resetStuckProxyAndDns() async {
    resetProxyCalls++;
    if (resetResult.stoppedProxy) {
      appState.updateIsStarted(false);
    }
    return resetResult;
  }

  @override
  Future<void> closeAllConnections() async {
    closeConnectionsCalls++;
  }

  @override
  Future<({bool ok, List<String> missingVars, String? bundlePath})>
      repairAppCertificates({required bool isStarted}) async {
    repairCertStartedArgs.add(isStarted);
    return certResult;
  }
}

Future<AppStateModel> _pumpSettingsPage(
  WidgetTester tester,
  _FakeRecoveryCore core, {
  bool advancedMode = true,
  bool isStarted = false,
}) async {
  tester.view.physicalSize = const Size(1100, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final appState =
      AppStateModel(ThemeMode.light, const Locale('en'), advancedMode: advancedMode)
        ..updateIsStarted(isStarted);
  core.appState.updateIsStarted(isStarted);

  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: appState,
      child: MaterialApp(
        home: Scaffold(body: SettingsPage(coreManager: core)),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return appState;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    installTestEnv();
    await TranslationCache.load();
  });

  group('network_recovery unit helpers', () {
    test('parseMacNetworkServices skips header, blank, and disabled services', () {
      const sample = '''
An asterisk (*) denotes that a network service is disabled.
Wi-Fi
USB 10/100/1000 LAN
*Thunderbolt Bridge

*iPhone USB
''';
      expect(
        parseMacNetworkServices(sample),
        ['Wi-Fi', 'USB 10/100/1000 LAN'],
      );
    });

    test('containsHijackedDns matches exact line only', () {
      expect(containsHijackedDns('10.255.0.2\n'), isTrue);
      expect(containsHijackedDns('8.8.8.8\n  10.255.0.2  \n'), isTrue);
      expect(containsHijackedDns('10.255.0.20\n'), isFalse);
      expect(containsHijackedDns('1.1.1.1\n8.8.8.8\n'), isFalse);
      expect(
        containsHijackedDns("There aren't any DNS Servers set on Wi-Fi.\n"),
        isFalse,
      );
    });

    test('buildWindowsResetProxyScript clears ProxyEnable and loopback ProxyServer only',
        () {
      final script = buildWindowsResetProxyScript();
      expect(script, contains('ProxyEnable -Value 0'));
      expect(script, contains(r'(127\.0\.0\.1|localhost)'));
      expect(script, contains('Remove-ItemProperty'));
    });

    test('buildWindowsSetEnvScript nulls ALL_PROXY and all_proxy when cleared', () {
      final script = buildWindowsSetEnvScript({
        'ALL_PROXY': null,
        'all_proxy': null,
        'HTTP_PROXY': null,
      });
      expect(
        script,
        contains('[Environment]::SetEnvironmentVariable(\'ALL_PROXY\',\$null,"User");'),
      );
      expect(
        script,
        contains('[Environment]::SetEnvironmentVariable(\'all_proxy\',\$null,"User");'),
      );
    });

    test('proxy_env clear lists include ALL_PROXY and all_proxy', () async {
      final src = await File('lib/util/proxy_env.dart').readAsString();
      expect(src, contains("'ALL_PROXY'"));
      expect(src, contains("'all_proxy'"));
    });

    test('RecoveryActionResult.fromJson parses stoppedCore and steps', () {
      final parsed = RecoveryActionResult.fromJson({
        'ok': true,
        'summary': 'System proxy and DNS restored',
        'stoppedCore': true,
        'steps': [
          {
            'name': 'Stop active proxy',
            'ok': true,
            'detail': 'Disconnected active proxy session',
          },
        ],
      });
      expect(parsed.ok, isTrue);
      expect(parsed.stoppedProxy, isTrue);
      expect(parsed.summary, 'System proxy and DNS restored');
      expect(parsed.steps, hasLength(1));
      expect(parsed.steps.first.name, 'Stop active proxy');
    });

    test('flushDnsOfflineFallback runs ipconfig on Windows and dscacheutil on macOS',
        () async {
      final calls = <(String, List<String>)>[];
      Future<ProcessResult> okRunner(String exe, List<String> args) async {
        calls.add((exe, args));
        return ProcessResult(1, 0, 'Successfully flushed', '');
      }

      final winRes = await flushDnsOfflineFallback(
        runner: okRunner,
        isWindowsOverride: true,
        isMacOSOverride: false,
      );
      expect(winRes.ok, isTrue);
      expect(calls.single.$1, 'ipconfig');
      expect(calls.single.$2, ['/flushdns']);

      calls.clear();
      final macRes = await flushDnsOfflineFallback(
        runner: okRunner,
        isWindowsOverride: false,
        isMacOSOverride: true,
      );
      expect(macRes.ok, isTrue);
      expect(calls.single.$1, '/usr/bin/dscacheutil');
      expect(calls.single.$2, ['-flushcache']);

      final failRes = await flushDnsOfflineFallback(
        runner: (_, __) async => ProcessResult(1, 1, '', 'permission denied'),
        isWindowsOverride: true,
        isMacOSOverride: false,
      );
      expect(failRes.ok, isFalse);
      expect(failRes.summary, contains('permission denied'));
    });

    test('resetProxyOfflineFallback clears hijacked DNS only and runs hidden PS on Windows',
        () async {
      var envCleared = 0;
      final macCalls = <(String, List<String>)>[];

      final macRes = await resetProxyOfflineFallback(
        clearEnv: () async {
          envCleared++;
        },
        isWindowsOverride: false,
        isMacOSOverride: true,
        runner: (exe, args) async {
          macCalls.add((exe, args));
          if (args.contains('-listallnetworkservices')) {
            return ProcessResult(
              1,
              0,
              'An asterisk (*) denotes that a network service is disabled.\nWi-Fi\nEthernet\n*Thunderbolt\n',
              '',
            );
          }
          if (args.length == 2 && args[0] == '-getdnsservers') {
            return ProcessResult(
              1,
              0,
              args[1] == 'Wi-Fi' ? '10.255.0.2\n' : '1.1.1.1\n',
              '',
            );
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      expect(envCleared, 1);
      expect(macRes.ok, isTrue);
      expect(
        macCalls.any(
          (c) => c.$2.join(' ') == '-setdnsservers Wi-Fi empty',
        ),
        isTrue,
      );
      expect(
        macCalls.any(
          (c) => c.$2.join(' ') == '-setdnsservers Ethernet empty',
        ),
        isFalse,
      );
      expect(
        macCalls.any((c) => c.$2.join(' ').contains('*Thunderbolt')),
        isFalse,
      );

      final winCalls = <(String, List<String>)>[];
      final winRes = await resetProxyOfflineFallback(
        clearEnv: () async {},
        isWindowsOverride: true,
        isMacOSOverride: false,
        runner: (exe, args) async {
          winCalls.add((exe, args));
          return ProcessResult(1, 0, '', '');
        },
      );
      expect(winRes.ok, isTrue);
      expect(winCalls.single.$1, 'powershell.exe');
      expect(winCalls.single.$2, containsAll(['-WindowStyle', 'Hidden']));
    });
  });

  group('SettingsPage Recovery UI', () {
    for (final adv in [false, true]) {
      testWidgets(
          'Recovery pill and all 4 recovery rows visible when advancedMode=$adv',
          (tester) async {
        final core = _FakeRecoveryCore();
        await _pumpSettingsPage(tester, core, advancedMode: adv);

        expect(find.byKey(const Key('settings-filter-recovery')), findsOneWidget);
        await tester.tap(find.byKey(const Key('settings-filter-recovery')));
        await tester.pumpAndSettle();

        expect(find.text('Flush DNS Cache'), findsOneWidget);
        expect(find.text('Reset Stuck Proxy & DNS'), findsOneWidget);
        expect(find.text('Close Stuck Connections'), findsOneWidget);
        expect(find.text('Repair App Certificates'), findsOneWidget);
      });
    }

    testWidgets('live search discovers recovery rows by symptom keywords',
        (tester) async {
      await _pumpSettingsPage(tester, _FakeRecoveryCore(), advancedMode: false);

      Future<void> searchAndExpect(String query, String expectedTitle) async {
        await tester.enterText(find.byType(TextField).first, query);
        await tester.pumpAndSettle();
        expect(find.text(expectedTitle), findsWidgets, reason: 'query=$query');
      }

      await searchAndExpect('no internet', 'Reset Stuck Proxy & DNS');
      await searchAndExpect('vscode', 'Repair App Certificates');
      await searchAndExpect('frozen', 'Close Stuck Connections');
      await searchAndExpect('flush', 'Flush DNS Cache');
    });

    testWidgets('Flush, Close All, and Repair actions invoke core methods',
        (tester) async {
      final core = _FakeRecoveryCore();
      await _pumpSettingsPage(tester, core, isStarted: true);

      await tester.tap(find.byKey(const Key('settings-filter-recovery')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Flush'));
      await tester.pumpAndSettle();
      expect(core.flushDnsCalls, 1);
      expect(find.text('DNS cache flushed'), findsOneWidget);

      final failFlushCore = _FakeRecoveryCore(
        flushResult: const RecoveryActionResult(
          ok: false,
          summary: 'mDNSResponder failed',
        ),
      );
      expect(failFlushCore.flushResult.ok, isFalse);

      await tester.tap(find.text('Close All'));
      await tester.pumpAndSettle();
      expect(core.closeConnectionsCalls, 1);
      expect(find.text('Closed active connections'), findsOneWidget);

      await tester.tap(find.text('Repair'));
      await tester.pumpAndSettle();
      expect(core.repairCertStartedArgs, [true]);
      expect(
        find.text(
          'App certificates repaired — restart VS Code, Node, or Electron apps if already open',
        ),
        findsOneWidget,
      );

      core.certResult = const (
        ok: false,
        missingVars: ['NODE_EXTRA_CA_CERTS', 'SSL_CERT_FILE'],
        bundlePath: null,
      );
      await tester.tap(find.text('Repair'));
      await tester.pumpAndSettle();
      expect(
        find.text('Certificate repair incomplete: NODE_EXTRA_CA_CERTS, SSL_CERT_FILE'),
        findsOneWidget,
      );
    });

    testWidgets('Reset Stuck Proxy runs directly when disconnected', (tester) async {
      final core = _FakeRecoveryCore();
      await _pumpSettingsPage(tester, core, isStarted: false);

      await tester.tap(find.byKey(const Key('settings-filter-recovery')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(core.resetProxyCalls, 1);
      expect(find.text('System proxy and DNS restored'), findsOneWidget);
    });

    testWidgets('Reset Stuck Proxy asks confirmation when connected',
        (tester) async {
      final core = _FakeRecoveryCore(
        initialStarted: true,
        resetResult: const RecoveryActionResult(
          ok: true,
          summary: 'System proxy and DNS restored',
          stoppedProxy: true,
        ),
      );
      final appState =
          await _pumpSettingsPage(tester, core, isStarted: true);

      await tester.tap(find.byKey(const Key('settings-filter-recovery')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();

      expect(
        find.text('Disconnect Lux and restore direct internet?'),
        findsOneWidget,
      );

      // Cancel skips reset.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(core.resetProxyCalls, 0);
      expect(appState.isStarted, isTrue);

      // Confirm triggers reset and updates connection state to stopped.
      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Reset'),
        ),
      );
      await tester.pumpAndSettle();

      expect(core.resetProxyCalls, 1);
      expect(appState.isStarted, isFalse);
      expect(find.text('System proxy and DNS restored'), findsOneWidget);
    });

    testWidgets('Reconnecting view offers emergency Reset Proxy & DNS button',
        (tester) async {
      final core = _FakeRecoveryCore(failInitialLoad: true);
      await _pumpSettingsPage(tester, core, isStarted: true);

      expect(find.text('Reconnecting to Lux core...'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(
        find.byKey(const Key('recovery-offline-reset-proxy')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('recovery-offline-reset-proxy')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(AlertDialog), findsNothing);
      expect(core.resetProxyCalls, 1);
      expect(find.text('System proxy and DNS restored'), findsOneWidget);
    });
  });
}
