import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/util/utils.dart';

import 'test_env.dart';

/// Minimal loopback stand-in for lux_core's HTTP API. Serves a raw `GET
/// /setting` config and captures the body of the `PUT /setting` that
/// [CoreManager.saveSetting] sends, so a test can assert what was persisted.
class _FakeSettingServer {
  _FakeSettingServer(this.rawSetting);

  final Map<String, dynamic> rawSetting;
  Map<String, dynamic>? lastPutBody;
  late final HttpServer _server;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' && path == '/setting') {
      _json(req, 200, {'setting': rawSetting});
      return;
    }
    if (req.method == 'PUT' && path == '/setting') {
      final body = await utf8.decoder.bind(req).join();
      lastPutBody = jsonDecode(body) as Map<String, dynamic>;
      req.response.statusCode = 204;
      await req.response.close();
      return;
    }
    _json(req, 404, {'error': 'not found'});
  }

  void _json(HttpRequest req, int status, Map<String, dynamic> data) {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(data));
    req.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File prefsFile;

  setUpAll(() async {
    installTestEnv(version: '1.50.170');
    prefsFile =
        File('${await getHomeDir()}${Platform.pathSeparator}lux_prefs.json');
  });

  setUp(() {
    if (prefsFile.existsSync()) prefsFile.deleteSync();
    resetPrefsCacheForTest();
  });

  group('normalizePromptCredsOnLoginMode', () {
    test('defaults null to off', () {
      expect(normalizePromptCredsOnLoginMode(null), 'off');
    });

    test('defaults unknown values to off', () {
      expect(normalizePromptCredsOnLoginMode(''), 'off');
      expect(normalizePromptCredsOnLoginMode('nope'), 'off');
      expect(normalizePromptCredsOnLoginMode('OFF'), 'off');
      expect(normalizePromptCredsOnLoginMode('Login'), 'off');
    });

    test('preserves login and always', () {
      expect(normalizePromptCredsOnLoginMode('login'), 'login');
      expect(normalizePromptCredsOnLoginMode('always'), 'always');
      expect(normalizePromptCredsOnLoginMode('off'), 'off');
    });
  });

  group('read/write round-trip in lux_prefs.json', () {
    test('defaults to off when unset', () async {
      expect(await readPromptCredsOnLoginMode(), 'off');
    });

    for (final mode in const ['off', 'login', 'always']) {
      test('round-trips "$mode"', () async {
        await writePromptCredsOnLoginMode(mode);
        expect(await readPromptCredsOnLoginMode(), mode);
        final onDisk =
            jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
        expect(onDisk['promptCredsOnLoginMode'], mode);
      });
    }

    test('an invalid written value is clamped to off on disk', () async {
      await writePromptCredsOnLoginMode('bogus');
      expect(await readPromptCredsOnLoginMode(), 'off');
      final onDisk =
          jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(onDisk['promptCredsOnLoginMode'], 'off');
    });
  });

  group('shouldPromptCredsOnLaunch', () {
    test('off never prompts', () {
      expect(
          shouldPromptCredsOnLaunch(mode: 'off', isLaunchFromStartUp: false),
          isFalse);
      expect(
          shouldPromptCredsOnLaunch(mode: 'off', isLaunchFromStartUp: true),
          isFalse);
    });

    test('login prompts only when launched from startup', () {
      expect(
          shouldPromptCredsOnLaunch(mode: 'login', isLaunchFromStartUp: false),
          isFalse);
      expect(
          shouldPromptCredsOnLaunch(mode: 'login', isLaunchFromStartUp: true),
          isTrue);
    });

    test('always prompts regardless of launch source', () {
      expect(
          shouldPromptCredsOnLaunch(mode: 'always', isLaunchFromStartUp: false),
          isTrue);
      expect(
          shouldPromptCredsOnLaunch(mode: 'always', isLaunchFromStartUp: true),
          isTrue);
    });

    test('unknown mode falls back to off behaviour', () {
      expect(
          shouldPromptCredsOnLaunch(mode: 'nope', isLaunchFromStartUp: true),
          isFalse);
    });
  });

  group('isCredentialPromptProxyType', () {
    test('true only for http and socks5, case-insensitive', () {
      expect(isCredentialPromptProxyType('http'), isTrue);
      expect(isCredentialPromptProxyType('HTTP'), isTrue);
      expect(isCredentialPromptProxyType('socks5'), isTrue);
      expect(isCredentialPromptProxyType('Socks5'), isTrue);
      expect(isCredentialPromptProxyType(' http '), isTrue);
    });

    test('false for shadowsocks, direct, empty, and null', () {
      expect(isCredentialPromptProxyType('shadowsocks'), isFalse);
      expect(isCredentialPromptProxyType('direct'), isFalse);
      expect(isCredentialPromptProxyType('socks'), isFalse);
      expect(isCredentialPromptProxyType(''), isFalse);
      expect(isCredentialPromptProxyType(null), isFalse);
    });
  });

  group('shouldPromptCredsOnLaunch extended params', () {
    test('post-update relaunch never prompts, even in always mode', () {
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'always',
              isLaunchFromStartUp: true,
              isPostUpdateRelaunch: true),
          isFalse);
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: true,
              isPostUpdateRelaunch: true),
          isFalse);
    });

    test('login mode prompts when Launch at Login is off', () {
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: false),
          isTrue);
    });

    test('login mode with autoLaunch on still needs startup launch', () {
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: true),
          isFalse);
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: true,
              autoLaunchEnabled: true),
          isTrue);
    });

    test(
        'login mode with currentOsSessionId prompts on new session even when launched manually',
        () {
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: true,
              currentOsSessionId: 'sess-2',
              lastPromptedOsSessionId: 'sess-1'),
          isTrue);
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: true,
              currentOsSessionId: 'sess-2',
              lastPromptedOsSessionId: ''),
          isTrue);
    });

    test(
        'login mode with matching currentOsSessionId skips same-session manual relaunch',
        () {
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: true,
              currentOsSessionId: 'sess-2',
              lastPromptedOsSessionId: 'sess-2'),
          isFalse);
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'login',
              isLaunchFromStartUp: true,
              autoLaunchEnabled: true,
              currentOsSessionId: 'sess-2',
              lastPromptedOsSessionId: 'sess-2'),
          isTrue);
      expect(
          shouldPromptCredsOnLaunch(
              mode: 'always',
              isLaunchFromStartUp: false,
              autoLaunchEnabled: true,
              currentOsSessionId: 'sess-2',
              lastPromptedOsSessionId: 'sess-2'),
          isTrue);
    });
  });

  group('hasLaunchFromStartupArg', () {
    test('matches launch_from_startup, --autostart, and --startup', () {
      expect(hasLaunchFromStartupArg(const ['launch_from_startup']), isTrue);
      expect(hasLaunchFromStartupArg(const ['--autostart']), isTrue);
      expect(hasLaunchFromStartupArg(const ['--startup']), isTrue);
      expect(hasLaunchFromStartupArg(const ['--foo', '--autostart']), isTrue);
      expect(hasLaunchFromStartupArg(const []), isFalse);
      expect(hasLaunchFromStartupArg(const ['--debug']), isFalse);
    });
  });

  group('lastPromptedOsSessionId prefs', () {
    test('defaults to empty, round-trips, and clears when empty', () async {
      expect(await readLastPromptedOsSessionId(), '');
      await writeLastPromptedOsSessionId('boot-42');
      expect(await readLastPromptedOsSessionId(), 'boot-42');
      await writeLastPromptedOsSessionId('');
      expect(await readLastPromptedOsSessionId(), '');
    });
  });

  group('post-update relaunch prefs', () {
    test('consume returns true once then false on second call', () async {
      final now = DateTime.parse('2026-01-01T12:00:00Z');
      await writePostUpdateRelaunchAt(now: now);
      expect(
          await consumeRecentPostUpdateRelaunch(
              now: now.add(const Duration(seconds: 2))),
          isTrue);
      // Marker is consumed, so a second call sees nothing.
      expect(
          await consumeRecentPostUpdateRelaunch(
              now: now.add(const Duration(seconds: 3))),
          isFalse);
    });

    test('expired marker returns false', () async {
      final now = DateTime.parse('2026-01-01T12:00:00Z');
      await writePostUpdateRelaunchAt(now: now);
      expect(
          await consumeRecentPostUpdateRelaunch(
              now: now.add(const Duration(minutes: 10))),
          isFalse);
    });

    test('future marker beyond skew returns false', () async {
      final now = DateTime.parse('2026-01-01T12:00:00Z');
      await writePostUpdateRelaunchAt(now: now);
      expect(
          await consumeRecentPostUpdateRelaunch(
              now: now.subtract(const Duration(minutes: 5))),
          isFalse);
    });

    test('no marker returns false', () async {
      expect(await consumeRecentPostUpdateRelaunch(), isFalse);
    });
  });

  group('promptCredsPendingIds prefs', () {
    test('round-trips and dedupes', () async {
      await writePromptCredsPendingIds(['a', 'b', 'a', '']);
      final ids = await readPromptCredsPendingIds();
      expect(ids.toSet(), {'a', 'b'});
    });

    test('remove drops one id and clears key when empty', () async {
      await writePromptCredsPendingIds(['a', 'b']);
      await removePromptCredsPendingId('a');
      expect(await readPromptCredsPendingIds(), ['b']);
      await removePromptCredsPendingId('b');
      expect(await readPromptCredsPendingIds(), isEmpty);
    });
  });

  group('Setting.promptCredsOnLogin round-trip', () {
    test('serializes and deserializes, normalizing', () {
      final s = const Setting().copyWith(promptCredsOnLogin: 'login');
      expect(s.promptCredsOnLogin, 'login');
      final json = s.toJson();
      expect(json['promptCredsOnLogin'], 'login');
      final back = Setting.fromJson(json);
      expect(back.promptCredsOnLogin, 'login');
    });

    test('defaults to off and clamps unknown', () {
      expect(const Setting().promptCredsOnLogin, 'off');
      final back =
          Setting.fromJson({'promptCredsOnLogin': 'bogus'});
      expect(back.promptCredsOnLogin, 'off');
    });
  });

  group('CoreManager.saveSetting persists promptCredsOnLogin', () {
    final prevOverrides = HttpOverrides.current;

    setUp(() => HttpOverrides.global = null);
    tearDown(() => HttpOverrides.global = prevOverrides);

    // A raw config with the fields saveSetting reads back. Mode and autoLaunch
    // match the Setting under test so no live restart or auto-launch side
    // effect fires during the test.
    Map<String, dynamic> rawConfig() => <String, dynamic>{
          'mode': 'mixed',
          'autoLaunch': false,
          'autoConnect': true,
          'defaultInterface': '',
          'localServer': {'port': 1090, 'allowLan': false},
          'bypassCidrs': <String>[],
          'sendAppIdentity': true,
          'appIdentitySecret': '',
          'dns': {'server': <String, dynamic>{}},
          'hijackDns': {'enabled': false},
          'autoMode': {
            'enabled': false,
            'type': 'fallback',
            'url': 'https://google.com',
          },
        };

    Future<Map<String, dynamic>?> putBodyFor(String mode) async {
      final server = _FakeSettingServer(rawConfig());
      await server.start();
      addTearDown(server.close);

      final mgr = CoreManager(
        '127.0.0.1:${server.port}',
        null,
        'test-token',
        () {},
        isWindowsOverride: false,
        isMacOSOverride: false,
      );

      await mgr.saveSetting(
        const Setting().copyWith(promptCredsOnLogin: mode),
      );
      return server.lastPutBody;
    }

    for (final mode in const ['off', 'login', 'always']) {
      test('sends "$mode" in the PUT /setting body', () async {
        final body = await putBodyFor(mode);
        expect(body, isNotNull);
        expect(body!['promptCredsOnLogin'], mode);
      });
    }

    test('clamps an unknown mode to off in the PUT body', () async {
      // copyWith normalizes, so an invalid value lands as 'off' on the wire.
      final body = await putBodyFor('bogus');
      expect(body, isNotNull);
      expect(body!['promptCredsOnLogin'], 'off');
    });
  });

  group('selectStartupCredentialPromptIds', () {
    StartupCredentialProxy proxy(
      String id, {
      String type = 'http',
      String? username,
      bool hasEmptyPassword = true,
      bool clearedThisRun = false,
      bool pendingFromPriorRun = false,
    }) =>
        StartupCredentialProxy(
          id: id,
          type: type,
          username: username,
          hasEmptyPassword: hasEmptyPassword,
          clearedThisRun: clearedThisRun,
          pendingFromPriorRun: pendingFromPriorRun,
        );

    test('excludes non-prompt proxy types even when cleared', () {
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('ss', type: 'shadowsocks', clearedThisRun: true),
          proxy('http', type: 'http', username: 'u', clearedThisRun: true),
        ],
        selectedId: 'ss',
      );
      expect(ids, ['http']);
    });

    test('includes a pending-from-prior-run proxy with a blank username', () {
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('a',
              type: 'http',
              username: '',
              hasEmptyPassword: true,
              pendingFromPriorRun: true),
        ],
        selectedId: 'a',
      );
      expect(ids, ['a']);
    });

    test('puts the currently selected proxy first', () {
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('a', username: 'ua', clearedThisRun: true),
          proxy('b', username: 'ub', clearedThisRun: true),
          proxy('c', username: 'uc', clearedThisRun: true),
        ],
        selectedId: 'b',
      );
      expect(ids, ['b', 'a', 'c']);
    });

    test('keeps list order when the selected proxy does not qualify', () {
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('a', username: 'ua', clearedThisRun: true),
          // Selected 'b' has neither a cleared password nor a username, so it
          // must not be prompted and must not be forced to the front.
          proxy('b', username: null, hasEmptyPassword: true),
          proxy('c', username: 'uc', clearedThisRun: true),
        ],
        selectedId: 'b',
      );
      expect(ids, ['a', 'c']);
    });

    test('includes a just-cleared proxy even without a username', () {
      // A proxy whose stored password was wiped this run is prompted so the
      // user can re-enter credentials, regardless of whether the list endpoint
      // exposed a username.
      final ids = selectStartupCredentialPromptIds(
        [proxy('a', username: null, clearedThisRun: true)],
        selectedId: null,
      );
      expect(ids, ['a']);
    });

    test(
        'includes an already-blank-password proxy that still has a username '
        '(post-cancel reboot case)', () {
      // User A signed out (password wiped). User B launched Lux, saw the prompt,
      // and cancelled without entering credentials. On User C's launch nothing
      // is cleared this run, but the proxy still has an empty password and a
      // lingering username, so User C must STILL be prompted.
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('a',
              username: 'shared-user',
              hasEmptyPassword: true,
              clearedThisRun: false),
        ],
        selectedId: 'a',
      );
      expect(ids, ['a']);
    });

    test('excludes direct/non-auth proxies with neither password nor username',
        () {
      final ids = selectStartupCredentialPromptIds(
        [
          // Direct proxy: no username, empty password, nothing cleared.
          proxy('direct', username: null, hasEmptyPassword: true),
          // Proxy that still holds its own password and was not cleared.
          proxy('held',
              username: 'u', hasEmptyPassword: false, clearedThisRun: false),
        ],
        selectedId: 'direct',
      );
      expect(ids, isEmpty);
    });

    test('empty input yields an empty list', () {
      expect(
        selectStartupCredentialPromptIds(const [], selectedId: 'x'),
        isEmpty,
      );
    });

    test('orders selected-first then remaining qualifiers in list order', () {
      final ids = selectStartupCredentialPromptIds(
        [
          proxy('a', username: 'ua', clearedThisRun: true),
          proxy('skip', username: null, hasEmptyPassword: true),
          proxy('b',
              username: 'ub', hasEmptyPassword: true, clearedThisRun: false),
          proxy('c', username: 'uc', clearedThisRun: true),
        ],
        selectedId: 'c',
      );
      // 'skip' excluded (no username, not cleared); 'c' first (selected); then
      // a, b in original order.
      expect(ids, ['c', 'a', 'b']);
    });
  });

  group('executeStartupCredentialPrompt sequence', () {
    test(
        'waits through isTransitioning, stops BEFORE clearing, clears only '
        'http/socks5, persists pending, opens selected-first', () async {
      final calls = <String>[];
      // Simulate a transition that settles after two polls, then started.
      final statuses = <({bool isStarted, bool isTransitioning})>[
        (isStarted: false, isTransitioning: true),
        (isStarted: false, isTransitioning: true),
        (isStarted: true, isTransitioning: false),
      ];
      var statusIdx = 0;
      List<String>? persisted;
      List<String>? opened;

      final result = await executeStartupCredentialPrompt(
        getManagerStatus: () async {
          final s = statuses[statusIdx < statuses.length
              ? statusIdx++
              : statuses.length - 1];
          calls.add('status(isTransitioning=${s.isTransitioning},'
              'isStarted=${s.isStarted})');
          return s;
        },
        manualStop: () async {
          calls.add('manualStop');
        },
        getProxyList: () async => (
          proxies: const [
            StartupProxyInfo(
                id: 'http1', type: 'http', username: 'u', hasInlinePassword: true),
            StartupProxyInfo(
                id: 'socks1', type: 'socks5', username: 'u', hasInlinePassword: true),
            StartupProxyInfo(id: 'ss1', type: 'shadowsocks', username: null),
            StartupProxyInfo(id: 'direct1', type: 'direct', username: null),
          ],
          selectedId: 'socks1',
        ),
        hasStoredPassword: (id) async => true,
        resetProxyPassword: (id) async {
          calls.add('reset($id)');
          return true;
        },
        readPendingIds: () async => const [],
        writePendingIds: (ids) async {
          persisted = ids;
        },
        openPrompt: (ids) async {
          opened = ids;
        },
        pollDelay: const Duration(milliseconds: 1),
      );

      expect(result.opened, isTrue);
      // manualStop happens BEFORE any reset.
      final stopIdx = calls.indexOf('manualStop');
      final firstReset = calls.indexWhere((c) => c.startsWith('reset('));
      expect(stopIdx, greaterThanOrEqualTo(0));
      expect(firstReset, greaterThan(stopIdx));
      // Only http/socks5 cleared, never shadowsocks or direct.
      expect(calls.contains('reset(http1)'), isTrue);
      expect(calls.contains('reset(socks1)'), isTrue);
      expect(calls.contains('reset(ss1)'), isFalse);
      expect(calls.contains('reset(direct1)'), isFalse);
      // Selected (socks1) first.
      expect(opened!.first, 'socks1');
      expect(opened!.toSet(), {'socks1', 'http1'});
      expect(persisted!.toSet(), {'socks1', 'http1'});
    });

    test('empty prompt list returns false and never opens', () async {
      var openedCalled = false;
      final result = await executeStartupCredentialPrompt(
        getManagerStatus: () async =>
            (isStarted: false, isTransitioning: false),
        manualStop: () async {},
        getProxyList: () async => (
          proxies: const [
            StartupProxyInfo(id: 'ss1', type: 'shadowsocks', username: null),
            StartupProxyInfo(id: 'direct1', type: 'direct', username: null),
            StartupProxyInfo(id: 'noauth', type: 'http', username: null),
          ],
          selectedId: 'direct1',
        ),
        hasStoredPassword: (id) async => false,
        resetProxyPassword: (id) async => false,
        readPendingIds: () async => const [],
        writePendingIds: (ids) async {},
        openPrompt: (ids) async {
          openedCalled = true;
        },
        pollDelay: const Duration(milliseconds: 1),
      );
      expect(result.opened, isFalse);
      expect(openedCalled, isFalse);
    });

    test(
        'post-cancel reboot: pending id with blank username and no stored '
        'password still prompts; removePromptCredsPendingId clears it on save',
        () async {
      List<String>? opened;
      final result = await executeStartupCredentialPrompt(
        getManagerStatus: () async =>
            (isStarted: false, isTransitioning: false),
        manualStop: () async {},
        getProxyList: () async => (
          proxies: const [
            StartupProxyInfo(id: 'http1', type: 'http', username: ''),
          ],
          selectedId: 'http1',
        ),
        hasStoredPassword: (id) async => false,
        resetProxyPassword: (id) async => false,
        readPendingIds: () async => const ['http1'],
        writePendingIds: (ids) async {
          await writePromptCredsPendingIds(ids);
        },
        openPrompt: (ids) async {
          opened = ids;
        },
        pollDelay: const Duration(milliseconds: 1),
      );
      expect(result.opened, isTrue);
      expect(opened, ['http1']);
      // Simulate the save callback removing the pending id.
      await removePromptCredsPendingId('http1');
      expect(await readPromptCredsPendingIds(), isEmpty);
    });
  });
}
