import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/util/install_handoff.dart';
import 'package:lux/util/notifier.dart';
import 'package:lux/util/rule_labels.dart';
import 'package:lux/util/t_text.dart';
import 'package:lux/util/updater.dart';
import 'package:lux/util/utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('install_handoff decisions', () {
    test('redirects Windows per-user install to Program Files in release mode',
        () {
      final decision = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: true,
        isMacOS: false,
        resolvedExecutable:
            r'C:\Users\bob\AppData\Local\Programs\lux\lux.exe',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        args: const ['launch_from_startup'],
        fileExists: (p) =>
            p.toLowerCase() == r'c:\program files\lux\lux.exe',
        machinePolicyExists: false,
      );

      expect(decision.shouldRedirect, isTrue);
      expect(decision.launchExecutable, r'C:\Program Files\lux\lux.exe');
      expect(decision.launchArgs, const ['launch_from_startup']);
      expect(decision.environment[luxHandoffEnvKey], '1');
    });

    test('skips redirect when LUX_HANDOFF_DONE=1 or sentinel arg is present',
        () {
      final byEnv = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: true,
        isMacOS: false,
        resolvedExecutable:
            r'C:\Users\bob\AppData\Local\Programs\lux\lux.exe',
        environment: const {
          'ProgramFiles': r'C:\Program Files',
          luxHandoffEnvKey: '1',
        },
        args: const [],
        fileExists: (_) => true,
        machinePolicyExists: true,
      );
      expect(byEnv.shouldRedirect, isFalse);

      final byArg = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: false,
        isMacOS: true,
        resolvedExecutable: '/Users/bob/Downloads/Lux.app/Contents/MacOS/Lux',
        environment: const {},
        args: const ['launch_from_startup', luxHandoffArg],
        fileExists: (_) => true,
        machinePolicyExists: true,
      );
      expect(byArg.shouldRedirect, isFalse);
      expect(
        stripInstallHandoffArgs(const ['launch_from_startup', luxHandoffArg]),
        const ['launch_from_startup'],
      );
    });

    test('skips redirect in non-release mode on Windows and macOS', () {
      expect(
        decideInstallHandoff(
          isReleaseMode: false,
          isWindows: true,
          isMacOS: false,
          resolvedExecutable:
              r'C:\Users\bob\AppData\Local\Programs\lux\lux.exe',
          environment: const {'ProgramFiles': r'C:\Program Files'},
          args: const [],
          fileExists: (_) => true,
          machinePolicyExists: true,
        ).shouldRedirect,
        isFalse,
      );

      expect(
        decideInstallHandoff(
          isReleaseMode: false,
          isWindows: false,
          isMacOS: true,
          resolvedExecutable: '/Users/bob/Downloads/Lux.app/Contents/MacOS/Lux',
          environment: const {},
          args: const [],
          fileExists: (_) => true,
          machinePolicyExists: true,
        ).shouldRedirect,
        isFalse,
      );
    });

    test('redirects macOS duplicate bundle when policy or sudoers configured',
        () {
      final withPolicy = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: false,
        isMacOS: true,
        resolvedExecutable:
            '/Users/bob/Applications/Lux.app/Contents/MacOS/Lux',
        environment: const {},
        args: const ['launch_from_startup'],
        fileExists: (p) => p == macOsCanonicalExecutablePath,
        machinePolicyExists: true,
        isMacSudoersConfigured: false,
      );
      expect(withPolicy.shouldRedirect, isTrue);
      expect(withPolicy.launchExecutable, '/usr/bin/open');
      expect(
        withPolicy.launchArgs,
        const [
          '-a',
          macOsCanonicalAppPath,
          '--args',
          'launch_from_startup',
          luxHandoffArg,
        ],
      );

      final withSudoers = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: false,
        isMacOS: true,
        resolvedExecutable: '/Users/bob/Downloads/Lux.app/Contents/MacOS/Lux',
        environment: const {},
        args: const [],
        fileExists: (p) => p == macOsCanonicalExecutablePath,
        machinePolicyExists: false,
        isMacSudoersConfigured: true,
      );
      expect(withSudoers.shouldRedirect, isTrue);

      final withoutEither = decideInstallHandoff(
        isReleaseMode: true,
        isWindows: false,
        isMacOS: true,
        resolvedExecutable: '/Users/bob/Downloads/Lux.app/Contents/MacOS/Lux',
        environment: const {},
        args: const [],
        fileExists: (p) => p == macOsCanonicalExecutablePath,
        machinePolicyExists: false,
        isMacSudoersConfigured: false,
      );
      expect(withoutEither.shouldRedirect, isFalse);
    });

    test('never redirects macOS dev builds or canonical /Applications/Lux.app',
        () {
      for (final devPath in const [
        '/Users/dev/lux/build/macos/Build/Products/Release/Lux.app/Contents/MacOS/Lux',
        '/Users/dev/Library/Developer/Xcode/DerivedData/Runner-abc/Build/Products/Debug/Lux.app/Contents/MacOS/Lux',
        '/Users/dev/lux/macos/Build/Products/Profile/Lux.app/Contents/MacOS/Lux',
        '/Applications/Lux.app/Contents/MacOS/Lux',
      ]) {
        expect(
          decideInstallHandoff(
            isReleaseMode: true,
            isWindows: false,
            isMacOS: true,
            resolvedExecutable: devPath,
            environment: const {},
            args: const [],
            fileExists: (_) => true,
            machinePolicyExists: true,
            isMacSudoersConfigured: true,
          ).shouldRedirect,
          isFalse,
          reason: 'Should not redirect $devPath',
        );
      }
    });

    test('removes duplicate per-user macOS LaunchAgent only when global exists',
        () async {
      final tmp = await Directory.systemTemp.createTemp('lux_launchagent_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final globalPlist = File('${tmp.path}/global.plist');
      final userPlist = File('${tmp.path}/$macOsPerUserLaunchAgentRelPath');
      await userPlist.parent.create(recursive: true);
      await userPlist.writeAsString('<plist/>');

      // Global absent -> keep per-user plist.
      final removedWithoutGlobal = await cleanupDuplicateMacOsLaunchAgent(
        isMacOSOverride: true,
        homeDirOverride: tmp.path,
        globalPlistPath: globalPlist.path,
      );
      expect(removedWithoutGlobal, isFalse);
      expect(await userPlist.exists(), isTrue);

      // Global present -> remove duplicate per-user plist.
      await globalPlist.writeAsString('<plist/>');
      final removedWithGlobal = await cleanupDuplicateMacOsLaunchAgent(
        isMacOSOverride: true,
        homeDirOverride: tmp.path,
        globalPlistPath: globalPlist.path,
      );
      expect(removedWithGlobal, isTrue);
      expect(await userPlist.exists(), isFalse);
    });
  });

  group('Windows updater scope flag', () {
    test('passes /ALLUSERS for Program Files and /CURRENTUSER for AppData\\Local',
        () {
      expect(
        resolveWindowsInstallerScopeFlag(r'C:\Program Files\lux\lux.exe'),
        '/ALLUSERS',
      );
      expect(
        resolveWindowsInstallerScopeFlag(r'C:\Program Files (x86)\lux\lux.exe'),
        '/ALLUSERS',
      );
      expect(
        resolveWindowsInstallerScopeFlag(
          r'C:\Users\bob\AppData\Local\Programs\lux\lux.exe',
        ),
        '/CURRENTUSER',
      );

      final allUsersScript = buildWindowsUpdaterScript(
        r'C:\Temp\lux-setup.exe',
        installDir: r'C:\Program Files\lux',
        executablePath: r'C:\Program Files\lux\lux.exe',
      );
      expect(allUsersScript, contains("'/ALLUSERS','/VERYSILENT'"));
      expect(allUsersScript, isNot(contains("'/CURRENTUSER'")));

      final currentUserScript = buildWindowsUpdaterScript(
        r'C:\Temp\lux-setup.exe',
        installDir: r'C:\Users\bob\AppData\Local\Programs\lux',
        executablePath: r'C:\Users\bob\AppData\Local\Programs\lux\lux.exe',
      );
      expect(currentUserScript, contains("'/CURRENTUSER','/VERYSILENT'"));
      expect(currentUserScript, isNot(contains("'/ALLUSERS'")));
    });
  });

  group('formatRuleDisplayName', () {
    setUpAll(() async {
      await TranslationCache.load();
    });

    test('formats built-in rule IDs in English and Portuguese', () {
      expect(formatRuleDisplayName('custom_rules'), 'Custom Rules');
      expect(
        formatRuleDisplayName(
          'custom_rules',
          translate: (k) => TranslationCache.translate(k, 'pt'),
        ),
        'Regras Personalizadas',
      );
      expect(formatRuleDisplayName('proxy_all'), 'Proxy All');
      expect(
        formatRuleDisplayName(
          'proxy_all',
          translate: (k) => TranslationCache.translate(k, 'pt'),
        ),
        'Proxy Tudo',
      );
      expect(formatRuleDisplayName('bypass_all'), 'Bypass All');
      expect(
        formatRuleDisplayName(
          'bypass_all',
          translate: (k) => TranslationCache.translate(k, 'pt'),
        ),
        'Ignorar Tudo',
      );
      expect(formatRuleDisplayName('bypass_cn'), 'Bypass CN');
      expect(formatRuleDisplayName('proxy_gfw'), 'Proxy GFW');
      expect(formatRuleDisplayName('direct'), 'Direct');
      expect(
        formatRuleDisplayName('bypass_except_proxy'),
        'Bypass (keep proxy rules)',
      );
    });

    test('humanizes unknown snake_case and kebab-case IDs', () {
      expect(formatRuleDisplayName('my_office_rules'), 'My Office Rules');
      expect(formatRuleDisplayName('corp-vpn-dns'), 'Corp VPN DNS');
      expect(formatRuleDisplayName('   '), '');
    });
  });

  group('notification sanitizer and rate limiter', () {
    const rawWinPtBrToast =
        'DioException [connection error]: The connection errored: O computador remoto recusou a conexão de rede '
        'This indicates an error which most likely cannot be solved by the library. '
        'Error: SocketException: O computador remoto recusou a conexão de rede '
        '(OS Error: O computador remoto recusou a conexão de rede, errno = 1225), address = 127.0.0.1, port = 54321';

    tearDown(() {
      notifier.resetForTest();
    });

    test('suppresses raw DioException connectionError and PT-BR errno 1225', () {
      expect(sanitizeNotificationBody(rawWinPtBrToast), isNull);
      expect(
        sanitizeNotificationBody(
          'DioException [connection timeout]: The request connection took longer than 0:00:10.000000',
        ),
        isNull,
      );
      expect(
        sanitizeNotificationBody('SocketException: Connection refused, errno = 111'),
        isNull,
      );
    });

    test('never emits raw "DioException [" text', () {
      final badResp = sanitizeNotificationBody(
        'DioException [bad response]: This exception was thrown because the response has a status code of 500',
      );
      expect(badResp, isNotNull);
      expect(badResp, isNot(contains('DioException [')));

      final dio = DioException.connectionError(
        requestOptions: RequestOptions(path: 'http://[::1]:8000/ping'),
        reason: 'connection refused',
      );
      expect(isTransientCoreConnectionError(dio), isTrue);
      expect(extractErrorMessage(dio), isNot(contains('DioException [')));

      final wrappedSocket = DioException(
        requestOptions: RequestOptions(path: 'http://127.0.0.1:8000/manager'),
        type: DioExceptionType.unknown,
        error: const SocketException(
          'O computador remoto recusou a conexão de rede',
          osError: OSError('O computador remoto recusou a conexão de rede', 1225),
        ),
      );
      expect(isTransientCoreConnectionError(wrappedSocket), isTrue);
      expect(
        extractErrorMessage(wrappedSocket),
        isNot(contains('DioException [')),
      );
    });

    test('deduplicates rapid repeated notifications within cooldown window',
        () async {
      final emitted = <String>[];
      var now = DateTime(2026, 12, 23, 15, 0, 0);
      notifier.debugIsMacOSOverride = false;
      notifier.debugClock = () => now;
      notifier.debugOnShow = (body, _, __) => emitted.add(body);

      // Raw DioException is completely suppressed.
      await notifier.show(rawWinPtBrToast);
      expect(emitted, isEmpty);

      // Repeated normal message is allowed once per 60s.
      await notifier.show('Proxy switched to Office');
      await notifier.show('Proxy switched to Office');
      now = now.add(const Duration(seconds: 30));
      await notifier.show('Proxy switched to Office');
      expect(emitted, hasLength(1));

      now = now.add(const Duration(seconds: 31));
      await notifier.show('Proxy switched to Office');
      expect(emitted, hasLength(2));

      // Shutdown suppresses all subsequent notifications.
      notifier.suppressDuringShutdown();
      now = now.add(const Duration(minutes: 5));
      await notifier.show('Proxy switched to Office');
      expect(emitted, hasLength(2));
    });
  });

  group('windows/packaging/exe/setup.iss invariants', () {
    test('has CleanupStalePerUserInstalls and balanced Pascal begin/end', () {
      final iss = File('windows/packaging/exe/setup.iss').readAsStringSync();
      expect(iss, contains('UsePreviousPrivileges=no'));
      expect(iss, isNot(contains('UsePreviousPrivileges=yes')));
      expect(iss, contains('procedure CleanupStalePerUserInstalls();'));
      expect(iss, contains('CleanupStalePerUserInstalls();'));
      expect(
        iss,
        contains(
          "RegDeleteKeyIncludingSubkeys(\n    HKCU,\n    'Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{80DF132E-434A-4DAB-9BC8-48A79C8383B9}_is1'\n  );",
        ),
      );
      expect(iss, contains("ProfileName <> 'PUBLIC'"));
      expect(iss, contains("ProfileName <> 'DEFAULT'"));
      expect(iss, contains("ProfileName <> 'DEFAULT USER'"));
      expect(iss, contains("ProfileName <> 'ALL USERS'"));
      expect(iss, contains(r"\AppData\Local\Programs\lux"));
      expect(iss, contains(r"\AppData\Roaming\Microsoft\Windows\Start Menu\Programs"));
      expect(iss, contains(r"\Desktop\Lux.lnk"));
      expect(iss, contains('/delete /tn LuxApp /f'));
      expect(
        iss,
        contains(
          "RegDeleteValue(HKCU, 'Software\\Microsoft\\Windows\\CurrentVersion\\Run', 'Lux');",
        ),
      );

      final codeIdx = iss.lastIndexOf('[Code]');
      expect(codeIdx, greaterThanOrEqualTo(0));
      final code = iss.substring(codeIdx);

      // CleanupStalePerUserInstalls must never delete roaming user config/data.
      final fnStart = code.indexOf('procedure CleanupStalePerUserInstalls();');
      final fnEnd = code.indexOf('procedure CurStepChanged(', fnStart);
      final fnBody = code.substring(fnStart, fnEnd);
      expect(fnBody.toLowerCase(), isNot(contains('com.github.igoogolx')));

      // Strip // comments, (* ... *) comments, and single-quoted strings
      // before checking begin vs end keyword balance.
      final stripped = code
          .replaceAll(RegExp(r'//.*'), '')
          .replaceAll(RegExp(r'\(\*[\s\S]*?\*\)'), '')
          .replaceAll(RegExp(r"'([^']|'')*'"), "''");

      final openers = RegExp(r'\bbegin\b', caseSensitive: false)
          .allMatches(stripped)
          .length;
      final closers = RegExp(r'\bend\b', caseSensitive: false)
          .allMatches(stripped)
          .length;
      expect(openers, greaterThan(0));
      expect(
        closers,
        equals(openers),
        reason: 'Pascal begin ($openers) and end ($closers) must match',
      );
    });
  });
}
