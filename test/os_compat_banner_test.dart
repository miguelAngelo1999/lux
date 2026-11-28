import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/widget/os_compat_banner.dart';
import 'package:provider/provider.dart';

import 'test_env.dart';

class _FakeCompatCoreManager extends CoreManager {
  _FakeCompatCoreManager({
    required AppStateModel appState,
    required Stream<List<ConnectivityResult>> connectivityStream,
  }) : super(
          '127.0.0.1:1',
          null,
          'tok',
          () {},
          appState: appState,
          connectivityStream: connectivityStream,
          checkConnectivity: () async => [ConnectivityResult.wifi],
          isWindowsOverride: false,
        );

  @override
  Future<Setting> getSetting() async => const Setting(mode: ProxyMode.mixed);

  @override
  Future<List<String>> getSettingInterfaces() async => const [];

  @override
  Future<MitmStatus> getMitmStatus() async => const MitmStatus();

  @override
  Future<OsCompatInfo?> getOsCompat() async => appState.osCompat;
}

class _FakeCompatHttpCore {
  late final HttpServer _server;
  int compatStatusCode = 200;
  Map<String, dynamic> compatPayload = {};
  Map<String, dynamic>? compatPayloadAfterStart;

  String get baseUrl => '127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> close() async {
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' && path == '/ping') {
      req.response.statusCode = 200;
      req.response.write('.');
      await req.response.close();
      return;
    }
    if (req.method == 'GET' && path == '/runtime-detail/compat') {
      req.response.statusCode = compatStatusCode;
      if (compatStatusCode == 200) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(compatPayload));
      }
      await req.response.close();
      return;
    }
    if (req.method == 'POST' && path == '/manager/start') {
      if (compatPayloadAfterStart != null) {
        compatPayload = compatPayloadAfterStart!;
      }
      req.response.statusCode = 204;
      await req.response.close();
      return;
    }
    if (req.method == 'GET' && path == '/proxies') {
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'proxies': <dynamic>[], 'selectedId': ''}));
      await req.response.close();
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    installTestEnv();
    await TranslationCache.load();
  });

  const macOs12MontereyJson = <String, dynamic>{
    'goos': 'darwin',
    'goarch': 'amd64',
    'osName': 'macOS 12 Monterey',
    'osVersion': '12.7.6',
    'major': 12,
    'minor': 7,
    'build': 6,
    'isLegacy': true,
    'isWindows7': false,
    'supportsUWP': false,
    'supportsModernPS': false,
    'disableWindowBlur': true,
    'useLaunchAgent': true,
    'recommendedMode': 'mixed',
    'adaptationReasons': [
      'macOS 12 Monterey detected: using LaunchAgent plist for Launch at Login (SMAppService requires macOS 13+)',
      'Older macOS / Intel Mac detected: window translucency disabled for smooth GPU performance',
    ],
  };

  const windows7FallbackJson = <String, dynamic>{
    'goos': 'windows',
    'goarch': 'amd64',
    'osName': 'Windows 7',
    'osVersion': '6.1.7601',
    'major': 6,
    'minor': 1,
    'build': 7601,
    'isLegacy': true,
    'isWindows7': true,
    'supportsUWP': false,
    'supportsModernPS': false,
    'disableWindowBlur': false,
    'useLaunchAgent': false,
    'recommendedMode': 'system',
    'autoAdaptedMode': 'system',
    'adaptationReasons': [
      'Windows 7 detected: System Proxy mode recommended (Wintun TUN requires SHA-2 updates KB3033929/KB4474419)',
      'UWP/AppX loopback exemptions skipped (not present on Windows 7)',
      'Using certutil.exe and native Win32 crypto APIs for PowerShell 2.0 compatibility',
      'Wintun driver unavailable — automatically switched to System Proxy mode',
    ],
  };

  const modernMacOs26TahoeJson = <String, dynamic>{
    'goos': 'darwin',
    'goarch': 'arm64',
    'osName': 'macOS 26 Tahoe',
    'osVersion': '26.2',
    'major': 26,
    'minor': 2,
    'build': 0,
    'isLegacy': false,
    'isWindows7': false,
    'supportsUWP': false,
    'supportsModernPS': false,
    'disableWindowBlur': false,
    'useLaunchAgent': false,
    'recommendedMode': 'mixed',
  };

  group('OsCompatInfo.fromJson', () {
    test('parses macOS 12 Monterey Intel payload accurately', () {
      final info = OsCompatInfo.fromJson(macOs12MontereyJson);
      expect(info.goos, 'darwin');
      expect(info.goarch, 'amd64');
      expect(info.osName, 'macOS 12 Monterey');
      expect(info.osVersion, '12.7.6');
      expect(info.major, 12);
      expect(info.minor, 7);
      expect(info.build, 6);
      expect(info.isLegacy, isTrue);
      expect(info.isWindows7, isFalse);
      expect(info.supportsUWP, isFalse);
      expect(info.supportsModernPS, isFalse);
      expect(info.disableWindowBlur, isTrue);
      expect(info.useLaunchAgent, isTrue);
      expect(info.recommendedMode, 'mixed');
      expect(info.autoAdaptedMode, isEmpty);
      expect(info.adaptationReasons, hasLength(2));
      expect(info.shouldShowCompatNotice, isTrue);
      expect(info, equals(OsCompatInfo.fromJson(macOs12MontereyJson)));
    });

    test('parses Windows 7 Wintun fallback payload accurately', () {
      final info = OsCompatInfo.fromJson(windows7FallbackJson);
      expect(info.goos, 'windows');
      expect(info.goarch, 'amd64');
      expect(info.osName, 'Windows 7');
      expect(info.osVersion, '6.1.7601');
      expect(info.major, 6);
      expect(info.minor, 1);
      expect(info.build, 7601);
      expect(info.isLegacy, isTrue);
      expect(info.isWindows7, isTrue);
      expect(info.supportsUWP, isFalse);
      expect(info.supportsModernPS, isFalse);
      expect(info.recommendedMode, 'system');
      expect(info.autoAdaptedMode, 'system');
      expect(info.adaptationReasons, hasLength(4));
      expect(info.shouldShowCompatNotice, isTrue);
    });

    test('parses modern macOS 26 Tahoe as non-legacy', () {
      final info = OsCompatInfo.fromJson(modernMacOs26TahoeJson);
      expect(info.goos, 'darwin');
      expect(info.goarch, 'arm64');
      expect(info.osName, 'macOS 26 Tahoe');
      expect(info.osVersion, '26.2');
      expect(info.major, 26);
      expect(info.minor, 2);
      expect(info.build, 0);
      expect(info.isLegacy, isFalse);
      expect(info.disableWindowBlur, isFalse);
      expect(info.useLaunchAgent, isFalse);
      expect(info.autoAdaptedMode, isEmpty);
      expect(info.adaptationReasons, isEmpty);
      expect(info.shouldShowCompatNotice, isFalse);
    });
  });

  group('CoreManager.getOsCompat HTTP integration', () {
    HttpOverrides? prevOverrides;
    late _FakeCompatHttpCore server;
    late StreamController<List<ConnectivityResult>> connectivity;

    setUpAll(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDownAll(() {
      HttpOverrides.global = prevOverrides;
    });

    setUp(() async {
      server = _FakeCompatHttpCore();
      await server.start();
      connectivity = StreamController<List<ConnectivityResult>>.broadcast();
    });

    tearDown(() async {
      await server.close();
      await connectivity.close();
    });

    test('loads compat on core ready and live-updates after start() fallback',
        () async {
      final initialWin7 = Map<String, dynamic>.from(windows7FallbackJson)
        ..remove('autoAdaptedMode');
      server.compatPayload = initialWin7;
      server.compatPayloadAfterStart = windows7FallbackJson;

      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final core = CoreManager(
        server.baseUrl,
        null,
        'secret',
        () {},
        appState: appState,
        connectivityStream: connectivity.stream,
        checkConnectivity: () async => [ConnectivityResult.wifi],
        isWindowsOverride: false,
      );
      addTearDown(core.dispose);

      // Core ready fetches initial compat state
      await core.run();
      expect(appState.osCompat, isNotNull);
      expect(appState.osCompat!.osName, 'Windows 7');
      expect(appState.osCompat!.autoAdaptedMode, isEmpty);

      // After start(), live Wintun fallback updates appState.osCompat
      await core.start();
      expect(appState.osCompat!.autoAdaptedMode, 'system');
    });

    test('returns null safely on 404 from older cores', () async {
      server.compatStatusCode = 404;

      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final core = CoreManager(
        server.baseUrl,
        null,
        'secret',
        () {},
        appState: appState,
        connectivityStream: connectivity.stream,
        checkConnectivity: () async => [ConnectivityResult.wifi],
        isWindowsOverride: false,
      );
      addTearDown(core.dispose);

      final result = await core.getOsCompat();
      expect(result, isNull);
      expect(appState.osCompat, isNull);
    });
  });

  group('OsCompatBanner widget', () {
    testWidgets(
        'renders on macOS 12 Monterey Intel without LuxTokens extension and dismisses cleanly',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'))
        ..updateOsCompat(OsCompatInfo.fromJson(macOs12MontereyJson));

      await tester.pumpWidget(
        ChangeNotifierProvider<AppStateModel>.value(
          value: appState,
          child: const MaterialApp(
            home: Scaffold(body: OsCompatBanner()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('os_compat_banner')), findsOneWidget);
      expect(find.text('Compatibility Mode — macOS 12 Monterey'), findsOneWidget);
      expect(
        find.textContaining('Using LaunchAgent for Auto Launch'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Window translucency disabled for performance'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('os_compat_banner_dismiss_btn')));
      await tester.pumpAndSettle();

      expect(appState.osCompatBannerDismissed, isTrue);
      expect(find.byKey(const Key('os_compat_banner')), findsNothing);
    });

    testWidgets(
        'renders on Windows 7 Wintun fallback in dark mode with LuxTokens and localizes all 6 languages',
        (tester) async {
      final appState = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateOsCompat(OsCompatInfo.fromJson(windows7FallbackJson));

      await tester.pumpWidget(
        ChangeNotifierProvider<AppStateModel>.value(
          value: appState,
          child: MaterialApp(
            theme: ThemeData.dark().copyWith(extensions: const [LuxTokens.dark]),
            home: const Scaffold(body: OsCompatBanner()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final expectedTitleByLang = <String, String>{
        'en': 'Compatibility Mode — Windows 7',
        'pt': 'Modo de compatibilidade — Windows 7',
        'es': 'Modo de compatibilidad — Windows 7',
        'it': 'Modalità compatibilità — Windows 7',
        'fil': 'Mode ng Pagkakatugma — Windows 7',
        'zh': '兼容模式 — Windows 7',
      };

      for (final entry in expectedTitleByLang.entries) {
        appState.updateLocale(Locale(entry.key));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('os_compat_banner')), findsOneWidget);
        expect(
          find.text(entry.value),
          findsOneWidget,
          reason: 'Missing localized banner title for ${entry.key}',
        );
      }
    });

    testWidgets('stays hidden on modern macOS 26 Tahoe and when null',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));

      await tester.pumpWidget(
        ChangeNotifierProvider<AppStateModel>.value(
          value: appState,
          child: const MaterialApp(
            home: Scaffold(body: OsCompatBanner()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('os_compat_banner')), findsNothing);

      appState.updateOsCompat(OsCompatInfo.fromJson(modernMacOs26TahoeJson));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('os_compat_banner')), findsNothing);
    });
  });

  group('SettingsPage Compatibility Mode row', () {
    testWidgets('shows read-only row on legacy OS and hides it on modern OS',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final connectivity = StreamController<List<ConnectivityResult>>.broadcast();
      final appState = AppStateModel(ThemeMode.light, const Locale('en'))
        ..updateOsCompat(OsCompatInfo.fromJson(windows7FallbackJson));
      final core = _FakeCompatCoreManager(
        appState: appState,
        connectivityStream: connectivity.stream,
      );
      addTearDown(() async {
        core.dispose();
        await connectivity.close();
      });

      await tester.pumpWidget(
        ChangeNotifierProvider<AppStateModel>.value(
          value: appState,
          child: MaterialApp(
            home: Scaffold(
              body: SettingsPage(coreManager: core, initialCategory: 'general'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('settings_os_compat_tile')), findsOneWidget);
      expect(find.text('Compatibility Mode'), findsOneWidget);
      expect(find.text('Windows 7'), findsOneWidget);
      expect(
        find.textContaining('Wintun driver unavailable'),
        findsOneWidget,
      );

      // Switching to non-legacy modern OS hides the row immediately
      appState.updateOsCompat(OsCompatInfo.fromJson(modernMacOs26TahoeJson));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings_os_compat_tile')), findsNothing);
    });
  });

  group('All 6 translations coverage', () {
    test('assets/translations.json contains all compatibility keys in pt/es/it/fil/zh plus en source',
        () {
      const requiredKeys = [
        'Auto-adapted',
        'Compatibility Mode',
        'Legacy OS compatibility adaptations are active.',
        'Switched to {mode} mode automatically',
        'System Proxy',
        'System Proxy mode recommended',
        'Using LaunchAgent for Auto Launch',
        'Window translucency disabled for performance',
        'Dismiss',
      ];

      final raw = jsonDecode(
        File('assets/translations.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final translations = raw['translations'] as Map<String, dynamic>;

      // English source keys work via passthrough
      for (final key in requiredKeys) {
        expect(TranslationCache.translate(key, 'en'), key);
      }

      // All 5 bundled non-English languages (making 6 total with en) must define every key
      for (final lang in const ['pt', 'es', 'it', 'fil', 'zh']) {
        expect(translations.containsKey(lang), isTrue,
            reason: 'Missing language $lang');
        final map = translations[lang] as Map<String, dynamic>;
        for (final key in requiredKeys) {
          final val = map[key]?.toString().trim() ?? '';
          expect(val, isNotEmpty,
              reason: 'Missing "$key" translation for "$lang"');
          expect(TranslationCache.translate(key, lang), val);
        }
      }
    });
  });
}
