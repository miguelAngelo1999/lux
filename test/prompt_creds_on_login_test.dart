import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/util/utils.dart';

import 'test_env.dart';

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

  group('selectStartupCredentialPromptIds', () {
    StartupCredentialProxy proxy(
      String id, {
      String? username,
      bool hasEmptyPassword = true,
      bool clearedThisRun = false,
    }) =>
        StartupCredentialProxy(
          id: id,
          username: username,
          hasEmptyPassword: hasEmptyPassword,
          clearedThisRun: clearedThisRun,
        );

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
}
