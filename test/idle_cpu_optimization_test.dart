import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/dashboard.dart';
import 'package:lux/l10n/app_localizations.dart';
import 'package:lux/model/app.dart';
import 'package:lux/pages/connections_page.dart';
import 'package:lux/theme.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/window_surface.dart';
import 'package:lux/widget/app_header_bar.dart';
import 'package:lux/widget/app_sidebar.dart';
import 'package:lux/widget/lux_icons.dart';
import 'package:lux/widget/progress_indicator.dart';
import 'package:lux/widget/status_pulse_dot.dart';
import 'package:lux/widget/traffic_sparkline.dart';
import 'package:provider/provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'test_env.dart';

class _FakeWebSocketSink implements WebSocketSink {
  _FakeWebSocketSink(this._controller);

  final StreamController<dynamic> _controller;
  bool closed = false;
  int closeCalls = 0;

  @override
  void add(dynamic data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<dynamic> addStream(Stream<dynamic> stream) async {}

  @override
  Future<dynamic> close([int? closeCode, String? closeReason]) async {
    closed = true;
    closeCalls++;
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }

  @override
  Future<dynamic> get done => _controller.done;
}

class _FakeWebSocketChannel implements WebSocketChannel {
  _FakeWebSocketChannel()
      : controller = StreamController<dynamic>.broadcast() {
    sink = _FakeWebSocketSink(controller);
  }

  final StreamController<dynamic> controller;

  @override
  late final _FakeWebSocketSink sink;

  @override
  Stream<dynamic> get stream => controller.stream;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  int? get closeCode => sink.closed ? 1000 : null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  void emitJson(Object payload) {
    if (!controller.isClosed) {
      controller.add(jsonEncode(payload));
    }
  }
}

class _FakeIdleCore extends CoreManager {
  _FakeIdleCore({
    AppStateModel? externalAppState,
    this.curProxyInfo = 'Office Main',
    this.useRuntimeStatusWs = false,
  })  : _externalAppState = externalAppState,
        super('127.0.0.1:1', null, 'test-token', _noop);

  static void _noop() {}

  final AppStateModel? _externalAppState;
  String curProxyInfo;
  bool started = true;
  bool useRuntimeStatusWs;

  int getIsStartedCalls = 0;
  int getCurProxyInfoCalls = 0;
  int getTrafficChannelCalls = 0;
  int clearTrafficChannelCalls = 0;
  int getRuntimeStatusChannelCalls = 0;

  _FakeWebSocketChannel? trafficChannel;
  _FakeWebSocketChannel? runtimeStatusChannel;
  final List<_FakeWebSocketChannel> createdTrafficChannels = [];

  @override
  AppStateModel get appState => _externalAppState ?? super.appState;

  @override
  Future<Setting> getSetting() async => const Setting();

  @override
  Future<bool> getIsStarted() async {
    getIsStartedCalls++;
    return started;
  }

  @override
  Future<String> getCurProxyInfo() async {
    getCurProxyInfoCalls++;
    return curProxyInfo;
  }

  @override
  Future<RuleList> getRuleList() async =>
      RuleList(const ['proxy_all', 'bypass_all'], 'proxy_all');

  @override
  Future<ProxyList> getProxyList() async => ProxyList(
        [ProxyItem('p1', 'Office Main', '10.0.0.1', 8080, null, 'http')],
        'p1',
      );

  @override
  Future<WebSocketChannel?> getTrafficChannel() async {
    getTrafficChannelCalls++;
    if (trafficChannel == null) {
      final ch = _FakeWebSocketChannel();
      trafficChannel = ch;
      createdTrafficChannels.add(ch);
    }
    return trafficChannel;
  }

  @override
  void clearTrafficChannel() {
    clearTrafficChannelCalls++;
    final old = trafficChannel;
    trafficChannel = null;
    if (old != null) {
      unawaited(old.sink.close());
    }
  }

  @override
  Future<WebSocketChannel?> getRuntimeStatusChannel() async {
    getRuntimeStatusChannelCalls++;
    if (!useRuntimeStatusWs) return null;
    runtimeStatusChannel ??= _FakeWebSocketChannel();
    return runtimeStatusChannel;
  }

  @override
  void clearRuntimeStatusChannel() {
    final old = runtimeStatusChannel;
    runtimeStatusChannel = null;
    if (old != null) {
      unawaited(old.sink.close());
    }
  }

  @override
  Future<void> ensureCoreRunning() async {}
}

Map<String, dynamic> _trafficFrame({
  int proxyDownSpeed = 0,
  int proxyUpSpeed = 0,
  int directDownSpeed = 0,
  int directUpSpeed = 0,
  int proxyDownTotal = 0,
  int proxyUpTotal = 0,
  int directDownTotal = 0,
  int directUpTotal = 0,
}) =>
    {
      'speed': {
        'proxy': {'download': proxyDownSpeed, 'upload': proxyUpSpeed},
        'direct': {'download': directDownSpeed, 'upload': directUpSpeed},
      },
      'total': {
        'proxy': {'download': proxyDownTotal, 'upload': proxyUpTotal},
        'direct': {'download': directDownTotal, 'upload': directUpTotal},
      },
    };

Widget _wrap(AppStateModel appState, Widget child) {
  return ChangeNotifierProvider.value(
    value: appState,
    child: MaterialApp(
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: appState.theme,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('en')],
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
  late Directory testRoot;

  setUp(() {
    testRoot = installTestEnv();
    WindowSurfaceBridge.setWindowVisible(true);
  });

  tearDown(() {
    WindowSurfaceBridge.setWindowVisible(true);
    try {
      testRoot.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('Idle animation elimination', () {
    testWidgets(
        'LuxStatusPulseDot settles immediately without continuous frames even when animate=true',
        (tester) async {
      LuxStatusPulseDot.allowContinuousPulseInTests = true;
      addTearDown(() => LuxStatusPulseDot.allowContinuousPulseInTests = false);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LuxStatusPulseDot(
              active: true,
              animate: true,
              showGlow: true,
              activeColor: Colors.green,
              inactiveColor: Colors.grey,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);

      // Static halo + glowing dot are both present when active & showGlow.
      final containers = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byType(LuxStatusPulseDot),
              matching: find.byType(Container),
            ),
          )
          .toList();
      expect(containers.length, 2);
      final dotDeco = containers.last.decoration as BoxDecoration;
      expect(dotDeco.boxShadow, isNotEmpty);

      // Without glow, halo & boxShadow are omitted.
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LuxStatusPulseDot(
              active: true,
              animate: true,
              showGlow: false,
              activeColor: Colors.green,
              inactiveColor: Colors.grey,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);
      final noGlowContainers = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byType(LuxStatusPulseDot),
              matching: find.byType(Container),
            ),
          )
          .toList();
      expect(noGlowContainers.length, 1);
    });

    test('AppProgressIndicator is a StatelessWidget without an AnimationController',
        () {
      const widget = AppProgressIndicator();
      expect(widget, isA<StatelessWidget>());
    });
  });

  group('Sidebar traffic isolation & visibility suspension', () {
    testWidgets(
        'traffic updates isolate rebuilds, settle flat to 0, and skip identical idle frames',
        (tester) async {
      tester.view.physicalSize = const Size(800, 680);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateIsStarted(true);
      final core = _FakeIdleCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrap(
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
                ),
                const Expanded(child: SizedBox()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final ch = core.trafficChannel!;
      final modeSwitcherBefore =
          tester.widget(find.byKey(const Key('sidebar-mode-switcher')));

      // Emit active traffic -> sparkline and speed readout update, outer
      // sidebar mode switcher widget instance stays identical.
      ch.emitJson(_trafficFrame(
        proxyDownSpeed: 2048,
        proxyUpSpeed: 512,
        proxyDownTotal: 2048,
        proxyUpTotal: 512,
      ));
      await tester.pump();
      await tester.pump();
      expect(find.text('2.0 KB/s'), findsOneWidget);
      expect(find.text('0.5 KB/s'), findsOneWidget);
      expect(
        identical(
          modeSwitcherBefore,
          tester.widget(find.byKey(const Key('sidebar-mode-switcher'))),
        ),
        isTrue,
      );

      final sparklineActive = tester.widget<LuxTrafficSparkline>(
        find.byKey(const Key('sidebar-traffic-sparkline')),
      );
      expect(sparklineActive.downSamples, [2048.0]);
      expect(sparklineActive.upSamples, [512.0]);

      // Transition back to 0 B/s -> pushes trailing zero sample once.
      ch.emitJson(_trafficFrame(
        proxyDownTotal: 2048,
        proxyUpTotal: 512,
      ));
      await tester.pump();
      await tester.pump();
      expect(find.text('0.0 KB/s'), findsNWidgets(2));
      final sparklineZero = tester.widget<LuxTrafficSparkline>(
        find.byKey(const Key('sidebar-traffic-sparkline')),
      );
      expect(sparklineZero.downSamples, [2048.0, 0.0]);
      expect(sparklineZero.upSamples, [512.0, 0.0]);

      // Repeated identical idle 0 B/s frames must NOT rebuild the readout or
      // push extra samples.
      final zeroTextBefore = tester.widget<Text>(find.text('0.0 KB/s').first);
      ch.emitJson(_trafficFrame(
        proxyDownTotal: 2048,
        proxyUpTotal: 512,
      ));
      ch.emitJson(_trafficFrame(
        proxyDownTotal: 2048,
        proxyUpTotal: 512,
      ));
      await tester.pump();
      await tester.pump();
      final zeroTextAfter = tester.widget<Text>(find.text('0.0 KB/s').first);
      final sparklineAfterIdle = tester.widget<LuxTrafficSparkline>(
        find.byKey(const Key('sidebar-traffic-sparkline')),
      );
      expect(identical(zeroTextBefore, zeroTextAfter), isTrue);
      expect(identical(sparklineZero.downSamples, sparklineAfterIdle.downSamples),
          isTrue);
    });

    testWidgets(
        'starts suspended when window starts hidden and suspends/resumes traffic WS on visibility change',
        (tester) async {
      tester.view.physicalSize = const Size(800, 680);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      WindowSurfaceBridge.setWindowVisible(false);
      final appState = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateIsStarted(true);
      final core = _FakeIdleCore(externalAppState: appState);

      await tester.pumpWidget(
        _wrap(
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
                ),
                const Expanded(child: SizedBox()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Never opened traffic WS while hidden at startup.
      expect(core.getTrafficChannelCalls, 0);

      // Becoming visible connects immediately.
      WindowSurfaceBridge.setWindowVisible(true);
      await tester.pumpAndSettle();
      expect(core.getTrafficChannelCalls, 1);
      final firstCh = core.createdTrafficChannels.single;
      expect(firstCh.sink.closed, isFalse);

      // Becoming hidden closes the active traffic WS & clears it in CoreManager.
      WindowSurfaceBridge.setWindowVisible(false);
      await tester.pump();
      expect(firstCh.sink.closed, isTrue);
      expect(core.clearTrafficChannelCalls, greaterThanOrEqualTo(1));

      // Becoming visible again reconnects with a fresh traffic channel.
      WindowSurfaceBridge.setWindowVisible(true);
      await tester.pumpAndSettle();
      expect(core.getTrafficChannelCalls, 2);
      expect(core.createdTrafficChannels.length, 2);
      expect(core.createdTrafficChannels.last.sink.closed, isFalse);
    });
  });

  group('Header & Dashboard polling/rebuild guards', () {
    testWidgets(
        'AppHeaderBar skips HTTP polling when WS connected or hidden and falls back to 15s polling when disconnected',
        (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // Case 1: Runtime status WS connected -> zero periodic HTTP polls over 35s.
      final appStateWs = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateIsStarted(true);
      final coreWs = _FakeIdleCore(
        externalAppState: appStateWs,
        useRuntimeStatusWs: true,
      );
      int proxyChanges = 0;

      await tester.pumpWidget(
        _wrap(
          appStateWs,
          Scaffold(
            body: AppHeaderBar(
              coreManager: coreWs,
              urlStr: '',
              curProxyInfo: 'Office Main',
              onCurProxyInfoChange: (_) => proxyChanges++,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final initialStartedCalls = coreWs.getIsStartedCalls;
      final initialProxyCalls = coreWs.getCurProxyInfoCalls;
      expect(proxyChanges, 0); // Same proxy name -> callback skipped!

      await tester.pump(const Duration(seconds: 35));
      expect(coreWs.getIsStartedCalls, initialStartedCalls);
      expect(coreWs.getCurProxyInfoCalls, initialProxyCalls);

      // Case 2: Runtime status WS disconnected -> 15s fallback polling when visible,
      // paused completely while hidden.
      final appStateFallback = AppStateModel(ThemeMode.dark, const Locale('en'))
        ..updateIsStarted(true);
      final coreFallback = _FakeIdleCore(
        externalAppState: appStateFallback,
        useRuntimeStatusWs: false,
      );
      await tester.pumpWidget(
        _wrap(
          appStateFallback,
          Scaffold(
            body: AppHeaderBar(
              key: const ValueKey('fallback-header'),
              coreManager: coreFallback,
              urlStr: '',
              curProxyInfo: 'Office Main',
              onCurProxyInfoChange: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final fbStart = coreFallback.getIsStartedCalls;

      // No poll after 2s (old interval was 2s!).
      await tester.pump(const Duration(seconds: 2));
      expect(coreFallback.getIsStartedCalls, fbStart);

      // One poll after 15s.
      await tester.pump(const Duration(seconds: 14));
      expect(coreFallback.getIsStartedCalls, fbStart + 1);

      // Hide window -> polling pauses completely over 45s.
      final beforeHide = coreFallback.getIsStartedCalls;
      WindowSurfaceBridge.setWindowVisible(false);
      await tester.pump(const Duration(seconds: 45));
      expect(coreFallback.getIsStartedCalls, beforeHide);

      // Show window -> catches up immediately with a refresh.
      WindowSurfaceBridge.setWindowVisible(true);
      await tester.pump();
      expect(coreFallback.getIsStartedCalls, beforeHide + 1);
    });

    testWidgets(
        'Dashboard skips redundant rebuild when onCurProxyInfoChange receives identical value',
        (tester) async {
      tester.view.physicalSize = const Size(1100, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final appState = AppStateModel(ThemeMode.dark, const Locale('en'));
      final core = _FakeIdleCore(
        externalAppState: appState,
        curProxyInfo: 'Office Main',
      );

      await tester.pumpWidget(
        _wrap(appState, Dashboard('/tmp', 'http://127.0.0.1:1', '', core)),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final headerBefore = tester.widget<AppHeaderBar>(find.byType(AppHeaderBar));
      expect(headerBefore.curProxyInfo, 'Office Main');

      // Calling with the identical string must not trigger a Dashboard rebuild.
      headerBefore.onCurProxyInfoChange('Office Main');
      await tester.pump();
      final headerAfterSame =
          tester.widget<AppHeaderBar>(find.byType(AppHeaderBar));
      expect(identical(headerBefore, headerAfterSame), isTrue);

      // Calling with a different string updates Dashboard.
      headerBefore.onCurProxyInfoChange('Tokyo Backup');
      await tester.pump();
      final headerAfterDiff =
          tester.widget<AppHeaderBar>(find.byType(AppHeaderBar));
      expect(headerAfterDiff.curProxyInfo, 'Tokyo Backup');

      // Drain Dashboard's 15s startup update check timer cleanly.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });
  });

  group('ConnectionEntry hoisted RegExp & equality', () {
    test('parses process names, detects IPv4 hosts, and compares by value', () {
      final json = {
        'id': 'c1',
        'domain': '192.168.1.10:443',
        'metadata': {
          'network': 'tcp',
          'processPath': r'C:\Program Files\App\lux.exe',
        },
        'rule': {'ruleType': 'DIRECT', 'payload': ''},
        'upload': 120,
        'download': 340,
      };
      final a = ConnectionEntry.fromJson(json);
      final b = ConnectionEntry.fromJson(json);
      expect(a.process, 'lux.exe');
      expect(a.isIpHost, isTrue);
      expect(a, equals(b));
      expect(a.hashCode, b.hashCode);

      final c = ConnectionEntry.fromJson({
        ...json,
        'download': 341,
      });
      expect(a == c, isFalse);

      final unix = ConnectionEntry.fromJson({
        ...json,
        'domain': 'example.com:443',
        'metadata': {
          'network': 'tcp',
          'processPath': '/usr/bin/curl',
        },
      });
      expect(unix.process, 'curl');
      expect(unix.isIpHost, isFalse);
    });
  });
}
