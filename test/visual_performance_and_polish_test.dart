import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/dashboard.dart';
import 'package:lux/l10n/app_localizations.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/settings_page.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/network_recovery.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/window_surface.dart';
import 'package:lux/widget/app_sidebar.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/lux_scroll_edge_fade.dart';
import 'package:lux/widget/status_pulse_dot.dart';
import 'package:lux/widget/traffic_sparkline.dart';
import 'package:provider/provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'test_env.dart';

class _FakePolishCore extends CoreManager {
  _FakePolishCore({
    AppStateModel? externalAppState,
    this.proxies = const [],
    this.selectedProxyId = '',
  })  : _externalAppState = externalAppState,
        super('127.0.0.1:1', null, 'test-token', _noop);

  static void _noop() {}

  final AppStateModel? _externalAppState;
  List<ProxyItem> proxies;
  String selectedProxyId;

  int flushDnsCalls = 0;
  final List<String> selectedProxyCalls = [];
  Setting setting = const Setting();

  @override
  AppStateModel get appState => _externalAppState ?? super.appState;

  @override
  Future<Setting> getSetting() async => setting;

  @override
  Future<void> saveSetting(Setting s) async {
    setting = s;
  }

  @override
  Future<List<String>> getSettingInterfaces() async => const ['en0'];

  @override
  Future<bool> getIsStarted() async => appState.isStarted;

  @override
  Future<String> getCurProxyInfo() async => 'Corp Proxy';

  @override
  Future<RuleList> getRuleList() async =>
      RuleList(const ['proxy_all', 'bypass_all'], 'proxy_all');

  @override
  Future<ProxyList> getProxyList() async =>
      ProxyList(List<ProxyItem>.from(proxies), selectedProxyId);

  @override
  Future<void> selectProxy(String id) async {
    selectedProxyCalls.add(id);
    selectedProxyId = id;
  }

  @override
  Future<void> notifyManualSelect(String proxyId, String proxyName) async {}

  @override
  Future<RecoveryActionResult> flushDns() async {
    flushDnsCalls++;
    return const RecoveryActionResult(ok: true, summary: 'DNS cache flushed');
  }

  @override
  Future<WebSocketChannel?> getTrafficChannel() async => null;

  @override
  Future<void> ensureCoreRunning() async {}
}

Widget _wrapWithProviders(AppStateModel appState, Widget child) {
  return ChangeNotifierProvider.value(
    value: appState,
    child: MaterialApp(
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: appState.theme,
      locale: appState.locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('en'), Locale('pt')],
      home: Builder(
        builder: (context) {
          initTr(context);
          return child;
        },
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    installTestEnv();
    await TranslationCache.load();
  });

  group('Hardware-adaptive visual effects engine', () {
    test('resolveVisualEffectsTier adapts across RAM, CPU, legacy OS, and Reduce Motion',
        () {
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 16384, cpuCores: 8),
        ),
        VisualEffectsTier.full,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 8192, cpuCores: 4),
        ),
        VisualEffectsTier.full,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 6144, cpuCores: 4),
        ),
        VisualEffectsTier.balanced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 8192, cpuCores: 3),
        ),
        VisualEffectsTier.balanced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(
            totalRamMb: 16384,
            cpuCores: 8,
            disableWindowBlur: true,
          ),
        ),
        VisualEffectsTier.balanced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 4096, cpuCores: 4),
        ),
        VisualEffectsTier.balanced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 2048, cpuCores: 4),
        ),
        VisualEffectsTier.reduced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(totalRamMb: 16384, cpuCores: 2),
        ),
        VisualEffectsTier.reduced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(
            totalRamMb: 16384,
            cpuCores: 8,
            isLegacyOs: true,
          ),
        ),
        VisualEffectsTier.reduced,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.auto,
          hardware: const HardwareVisualProfile(
            totalRamMb: 16384,
            cpuCores: 8,
            reduceMotion: true,
          ),
        ),
        VisualEffectsTier.reduced,
      );

      // Explicit overrides trump hardware detection.
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.full,
          hardware: const HardwareVisualProfile(
            totalRamMb: 2048,
            cpuCores: 2,
            reduceMotion: true,
          ),
        ),
        VisualEffectsTier.full,
      );
      expect(
        resolveVisualEffectsTier(
          mode: VisualEffectsMode.reduced,
          hardware: const HardwareVisualProfile(totalRamMb: 32768, cpuCores: 16),
        ),
        VisualEffectsTier.reduced,
      );
    });

    test('AppStateModel degrades visualTier on legacy OS and Reduce Motion in auto mode',
        () {
      final model = AppStateModel(ThemeMode.light, const Locale('en'))
        ..updateHardwareProfile(
          const HardwareVisualProfile(totalRamMb: 16384, cpuCores: 8),
        );
      expect(model.visualTier, VisualEffectsTier.full);

      model.updateOsCompat(const OsCompatInfo(isLegacy: true));
      expect(model.visualTier, VisualEffectsTier.reduced);

      model.updateOsCompat(const OsCompatInfo(isLegacy: false));
      expect(model.visualTier, VisualEffectsTier.full);

      model.updateReduceMotion(true);
      expect(model.visualTier, VisualEffectsTier.reduced);
    });
  });

  group('Visual polish widgets & performance gating', () {
    testWidgets('AppSidebar shows sparkline in full/balanced and omits in reduced tier',
        (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateVisualEffectsMode(VisualEffectsMode.full)
        ..updateIsStarted(true);
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Scaffold(
            body: Row(
              children: [
                AppSidebar(
                  tabs: const [
                    AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
                    AppSidebarTab(glyph: LuxGlyph.settings, label: 'Settings'),
                  ],
                  selectedIndex: 0,
                  onSelected: (_) {},
                  coreManager: core,
                  onOpenCommandPalette: () {},
                ),
                const Expanded(child: SizedBox()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sidebar-traffic-sparkline')), findsOneWidget);
      expect(find.byKey(const Key('sidebar-command-palette-trigger')), findsOneWidget);

      appState.updateVisualEffectsMode(VisualEffectsMode.reduced);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sidebar-traffic-sparkline')), findsNothing);
    });

    testWidgets(
        'AppSidebar renders cleanly at 720x480 without overflow and hides sparkline under 520px height',
        (tester) async {
      tester.view.physicalSize = const Size(720, 480);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateSurfaceTier(WindowSurfaceTier.liquidGlass)
        ..updateVisualEffectsMode(VisualEffectsMode.full)
        ..updateIsStarted(true);
      final core = _FakePolishCore(externalAppState: appState);

      Widget buildShell() => _wrapWithProviders(
            appState,
            Scaffold(
              body: Row(
                children: [
                  AppSidebar(
                    tabs: const [
                      AppSidebarTab(glyph: LuxGlyph.proxies, label: 'Proxies'),
                      AppSidebarTab(glyph: LuxGlyph.rules, label: 'Rules'),
                      AppSidebarTab(
                        glyph: LuxGlyph.connections,
                        label: 'Connections',
                      ),
                      AppSidebarTab(glyph: LuxGlyph.logs, label: 'Log'),
                      AppSidebarTab(
                        glyph: LuxGlyph.settings,
                        label: 'Settings',
                      ),
                    ],
                    selectedIndex: 0,
                    onSelected: (_) {},
                    coreManager: core,
                    onOpenCommandPalette: () {},
                  ),
                  const Expanded(child: SizedBox()),
                ],
              ),
            ),
          );

      await tester.pumpWidget(buildShell());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('sidebar-traffic-sparkline')), findsNothing);

      tester.view.physicalSize = const Size(720, 620);
      await tester.pumpWidget(buildShell());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('sidebar-traffic-sparkline')), findsOneWidget);
    });

    testWidgets('LuxTrafficSparkline paints smooth paths without throwing',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: LuxTrafficSparkline(
              downSamples: const [0, 1200, 8400, 4200, 16384],
              upSamples: const [0, 400, 1200, 900, 3000],
              showGradient: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('LuxStatusPulseDot stays static and settles without continuous ticks',
        (tester) async {
      LuxStatusPulseDot.allowContinuousPulseInTests = true;
      addTearDown(() => LuxStatusPulseDot.allowContinuousPulseInTests = false);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LuxStatusPulseDot(
              active: true,
              animate: true,
              activeColor: Colors.green,
              inactiveColor: Colors.grey,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LuxStatusPulseDot(
              active: false,
              animate: true,
              activeColor: Colors.green,
              inactiveColor: Colors.grey,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('LuxScrollEdgeFade bypasses ShaderMask in reduced visual tier',
        (tester) async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'))
        ..updateVisualEffectsMode(VisualEffectsMode.full);

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Scaffold(
            body: SizedBox(
              height: 120,
              child: LuxScrollEdgeFade(
                child: ListView.builder(
                  itemCount: 20,
                  itemBuilder: (_, i) => SizedBox(height: 40, child: Text('Row $i')),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ShaderMask), findsOneWidget);

      appState.updateVisualEffectsMode(VisualEffectsMode.reduced);
      await tester.pump();
      expect(find.byType(ShaderMask), findsNothing);
    });
  });

  group('Settings Visual Effects, shortcuts, and auto-centering pills', () {
    testWidgets('Visual Effects segmented tile switches mode cleanly',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.light, const Locale('en'))
        ..updateHardwareProfile(
          const HardwareVisualProfile(totalRamMb: 16384, cpuCores: 8),
        );
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(appState, Scaffold(body: SettingsPage(coreManager: core))),
      );
      await tester.pumpAndSettle();

      expect(find.text('Visual Effects'), findsOneWidget);
      await tester.tap(find.text('Reduced').last);
      await tester.pumpAndSettle();
      expect(appState.visualEffectsMode, VisualEffectsMode.reduced);
      expect(appState.visualTier, VisualEffectsTier.reduced);

      await tester.tap(find.text('Full').last);
      await tester.pumpAndSettle();
      expect(appState.visualEffectsMode, VisualEffectsMode.full);
      expect(appState.visualTier, VisualEffectsTier.full);
    });

    testWidgets('Ctrl/Cmd+F focuses search and Escape clears query',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(appState, Scaffold(body: SettingsPage(coreManager: core))),
      );
      await tester.pumpAndSettle();

      // Put keyboard focus inside SettingsPage subtree.
      await tester.tap(find.byKey(const Key('settings-filter-general')));
      await tester.pumpAndSettle();

      final mod = Platform.isMacOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(mod);
      await tester.pump();

      final searchField =
          tester.widget<TextField>(find.byKey(const Key('settings-search-field')));
      expect(searchField.focusNode?.hasFocus, isTrue);

      await tester.enterText(
          find.byKey(const Key('settings-search-field')), 'dns');
      await tester.pumpAndSettle();
      expect(searchField.controller?.text, 'dns');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(searchField.controller?.text, isEmpty);
    });

    testWidgets('Selecting initial off-screen filter pill auto-scrolls it into view',
        (tester) async {
      tester.view.physicalSize = const Size(460, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Scaffold(
            body: SettingsPage(
              coreManager: core,
              initialCategory: 'advanced',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollView = tester.widget<SingleChildScrollView>(
          find.byKey(const Key('settings-filter-scroll')));
      expect(scrollView.controller!.offset, greaterThan(0));
    });
  });

  group('Command Palette (Cmd/Ctrl+K)', () {
    testWidgets('opens via keyboard shortcut, runs Flush DNS, switches proxy, and navigates',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'));
      final core = _FakePolishCore(
        externalAppState: appState,
        selectedProxyId: 'p1',
        proxies: [
          ProxyItem('p1', 'Office Main', '10.0.0.1', 8080, null, 'http'),
          ProxyItem('p2', 'Tokyo Backup', '10.0.0.2', 8080, null, 'http'),
        ],
      );

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Dashboard('/tmp', 'http://127.0.0.1:1', '', core),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Open via Cmd/Ctrl+K shortcut
      final mod = Platform.isMacOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(mod);
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('command-palette-search')), findsOneWidget);

      // Search "flush" and press Enter via text input submit
      await tester.enterText(
          find.byKey(const Key('command-palette-search')), 'flush');
      await tester.pump(const Duration(milliseconds: 50));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 250));
      expect(core.flushDnsCalls, 1);

      // Open via sidebar trigger pill and switch proxy
      await tester.tap(find.byKey(const Key('sidebar-command-palette-trigger')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('command-palette-search')), findsOneWidget);

      await tester.enterText(
          find.byKey(const Key('command-palette-search')), 'tokyo');
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const Key('command-palette-item-proxy-p2')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(core.selectedProxyCalls, ['p2']);

      // Open palette and jump to Settings -> Recovery
      await tester.tap(find.byKey(const Key('sidebar-command-palette-trigger')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(
          find.byKey(const Key('command-palette-search')), 'open settings');
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const Key('command-palette-item-nav-recovery')));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(find.text('Flush DNS Cache'), findsOneWidget);

      // Cleanly dispose Dashboard's 15s startup update-check timer.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });

    testWidgets(
        'ArrowDown moves selection with focused search field and Cmd/Ctrl+K toggles closed',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'));
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Dashboard('/tmp', 'http://127.0.0.1:1', '', core),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final mod = Platform.isMacOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;

      // Open via shortcut
      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(mod);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('command-palette-search')), findsOneWidget);

      // ArrowDown moves selection from Connection toggle (index 0) to Flush DNS Cache (index 1)
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 250));
      expect(core.flushDnsCalls, 1);

      // Re-open, then pressing Cmd/Ctrl+K again dismisses it
      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(mod);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('command-palette-search')), findsOneWidget);

      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(mod);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('command-palette-search')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });

    testWidgets(
        'localizes proxy rows and hardware description in Portuguese',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      expect(
        const HardwareVisualProfile(totalRamMb: 16384, cpuCores: 8)
            .describeHardware(singularCore: 'núcleo', pluralCores: 'núcleos'),
        '16 GB RAM · 8 núcleos',
      );

      final appState = AppStateModel(ThemeMode.dark, const Locale('pt'));
      final core = _FakePolishCore(
        externalAppState: appState,
        selectedProxyId: 'p1',
        proxies: [
          ProxyItem('p1', 'Office Main', '10.0.0.1', 8080, null, 'http'),
          ProxyItem('p2', 'Tokyo Backup', '10.0.0.2', 8080, null, 'http'),
        ],
      );

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Dashboard('/tmp', 'http://127.0.0.1:1', '', core),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byKey(const Key('sidebar-command-palette-trigger')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(
        find.byKey(const Key('command-palette-search')),
        'Tokyo Backup',
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('Trocar proxy: Tokyo Backup'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });

    testWidgets(
        'Dashboard preserves Cmd/Ctrl+K shortcut focus after switching away from Settings',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(
        ThemeMode.dark,
        const Locale('en'),
        advancedMode: true,
      );
      final core = _FakePolishCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrapWithProviders(
          appState,
          Dashboard('/tmp', 'http://127.0.0.1:1', '', core),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Switch to Settings, focus search via Cmd/Ctrl+F, press Escape, switch back to Proxies
      await tester.tap(find.byKey(const Key('sidebar-tab-settings')));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }

      final mod = Platform.isMacOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(mod);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      await tester.tap(find.byKey(const Key('sidebar-tab-proxies')));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }

      await tester.sendKeyDownEvent(mod);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(mod);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('command-palette-search')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });
  });

  test('translations.json validates cleanly', () async {
    final decoded =
        jsonDecode(await File('assets/translations.json').readAsString())
            as Map<String, dynamic>;
    final pt = (decoded['translations'] as Map<String, dynamic>)['pt']
        as Map<String, dynamic>;
    expect(pt['Visual Effects'], 'Efeitos visuais');
    expect(pt['Quick Actions'], 'Ações rápidas');
    expect(pt['Switch proxy'], 'Trocar proxy');
    expect(pt['Switched proxy to'], 'Proxy alterado para');
    expect(pt['Switched to'], 'Alternado para');
    expect(pt['Could not toggle connection'], 'Não foi possível alternar a conexão');
    expect(pt['Could not switch mode'], 'Não foi possível trocar o modo');
    expect(pt['Could not switch proxy'], 'Não foi possível trocar o proxy');
    expect(pt['core'], 'núcleo');
    expect(pt['cores'], 'núcleos');
  });
}
