import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/error.dart';
import 'package:lux/model/app.dart';
import 'package:lux/util/elevate.dart';
import 'package:lux/util/process_manager.dart';
import 'package:lux/util/utils.dart';

import 'test_env.dart';

/// A CoreManager whose macOS launch paths are fully in-memory so the Limited
/// Mode fallback can be exercised without a real lux_core process or HTTP.
class _MacCoreManager extends CoreManager {
  _MacCoreManager({
    required AppStateModel appState,
    required ProcessManager coreProcess,
    required Future<bool> Function() readMacElevationDeclinedFn,
    required Future<void> Function(bool) writeMacElevationDeclinedFn,
    required Future<bool> Function() isMacSudoersConfiguredFn,
  }) : super(
          '127.0.0.1:1',
          coreProcess,
          'test-token',
          _noop,
          appState: appState,
          isWindowsOverride: false,
          isMacOSOverride: true,
          readMacElevationDeclinedFn: readMacElevationDeclinedFn,
          writeMacElevationDeclinedFn: writeMacElevationDeclinedFn,
          isMacSudoersConfiguredFn: isMacSudoersConfiguredFn,
        );

  static void _noop() {}

  bool throwCancelledOnRun = false;
  int runCalls = 0;
  int unprivilegedCalls = 0;

  @override
  Future<void> run({bool allowUnprivilegedMacOS = false}) async {
    runCalls++;
    if (throwCancelledOnRun) {
      throw CoreElevationCancelledError();
    }
  }

  @override
  Future<void> runUnprivilegedMacOS() async {
    unprivilegedCalls++;
    // Mirror the real method's observable effect without touching HTTP.
    appState.updateMacosLimitedMode(true);
  }
}

/// A ProcessManager that records the `allowUnprivilegedMacOS` flag passed to
/// `run()` instead of spawning a real lux_core process.
class _RecordingProcessManager extends ProcessManager {
  _RecordingProcessManager()
      : super('lux_core', const [], false, isWindowsOverride: false);

  final List<bool> runFlags = <bool>[];

  @override
  Future<void> run({bool allowUnprivilegedMacOS = false}) async {
    runFlags.add(allowUnprivilegedMacOS);
  }
}

/// A CoreManager whose HTTP-dependent steps are stubbed so `restartCore()` can
/// run fully in-memory and the flag forwarded to `coreProcess.run()` observed.
class _RestartCoreManager extends CoreManager {
  _RestartCoreManager({
    required AppStateModel appState,
    required ProcessManager coreProcess,
  }) : super(
          '127.0.0.1:1',
          coreProcess,
          'test-token',
          _noop,
          appState: appState,
          isWindowsOverride: false,
          isMacOSOverride: true,
        );

  static void _noop() {}

  @override
  Future<void> ping() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('macOS sudoers rule generator', () {
    const canonical =
        '/Applications/Lux.app/Contents/Frameworks/App.framework/Resources/flutter_assets/assets/bin/lux_core_real';
    const helperDir = '/Library/PrivilegedHelperTools/com.github.igoogolx.lux';

    test('grants to %staff, never a single username', () {
      final content = buildSudoersContent(canonical, helperDir);
      // Every rule line must be scoped to the staff group.
      final lines = content
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line.startsWith('%staff ALL=(root) NOPASSWD:'), isTrue,
            reason: 'rule not scoped to %staff: $line');
      }
      // Must not pin to a concrete username (e.g. from \$USER).
      final user = Platform.environment['USER'] ?? '';
      if (user.isNotEmpty) {
        expect(content.contains('$user ALL=(root)'), isFalse);
      }
      expect(content.contains(RegExp(r'^\w+ ALL=\(root\)', multiLine: true)),
          isFalse,
          reason: 'a bare-username rule must never be emitted');
    });

    test('pins the exact canonical binary and helper script paths', () {
      final content = buildSudoersContent(canonical, helperDir);
      expect(content.contains('%staff ALL=(root) NOPASSWD: $canonical *'),
          isTrue);
      expect(
          content.contains(
              '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_proxy_apply.sh *'),
          isTrue);
      expect(
          content.contains(
              '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_proxy_clear.sh'),
          isTrue);
      expect(
          content.contains(
              '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_cert_install.sh'),
          isTrue);
      expect(
          content.contains(
              '%staff ALL=(root) NOPASSWD: /bin/bash $helperDir/lux_updater.sh'),
          isTrue);
    });
  });

  group('unique per-invocation temp script', () {
    test('elevate.dart no longer hardcodes a shared /tmp script path', () {
      final src = File('lib/util/elevate.dart').readAsStringSync();
      // Strip line comments so a doc reference to the old path can't mask a
      // real regression. The shared file was root-owned after the first user
      // ran setup, so a second standard account hit "Permission denied".
      final code = src
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      expect(code.contains("File('/tmp/lux_elevate_setup.sh')"), isFalse,
          reason: 'the hardcoded shared temp File must not be used');
      expect(code.contains('/tmp/lux_elevate_setup.sh'), isFalse,
          reason: 'no code path may reference the shared temp script');
      expect(code.contains("Directory.systemTemp.createTempSync('lux_elevate_')"),
          isTrue,
          reason: 'a unique per-invocation temp directory must be created');
    });

    test('systemTemp.createTempSync yields a unique directory each call', () {
      final a = Directory.systemTemp.createTempSync('lux_elevate_');
      final b = Directory.systemTemp.createTempSync('lux_elevate_');
      try {
        expect(a.path, isNot(equals(b.path)));
      } finally {
        a.deleteSync(recursive: true);
        b.deleteSync(recursive: true);
      }
    });
  });

  group('isUserCancelled', () {
    test('exit 0 is never a cancellation', () {
      expect(isUserCancelled(0, 'User canceled.'), isFalse);
    });
    test('detects osascript user-cancel (-128) and auth failures', () {
      expect(isUserCancelled(1, 'execution error: User canceled. (-128)'),
          isTrue);
      expect(isUserCancelled(1, 'User cancelled'), isTrue);
      expect(isUserCancelled(1, 'authentication failed'), isTrue);
      expect(isUserCancelled(1, 'The administrator is not authorized'), isTrue);
    });
    test('an unrelated non-zero failure is not a cancellation', () {
      expect(isUserCancelled(1, 'sudoers validation failed; entry removed'),
          isFalse);
    });
  });

  group('macosElevationDeclined prefs round-trip', () {
    late File prefsFile;

    setUpAll(() async {
      installTestEnv(version: '1.50.170');
      prefsFile = File(
          '${await getHomeDir()}${Platform.pathSeparator}lux_prefs.json');
    });

    setUp(() {
      if (prefsFile.existsSync()) prefsFile.deleteSync();
      resetPrefsCacheForTest();
    });

    test('defaults to false, persists true, then clears', () async {
      expect(await readMacosElevationDeclined(), isFalse);

      await writeMacosElevationDeclined(true);
      expect(await readMacosElevationDeclined(), isTrue);
      final onDisk =
          jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(onDisk['macosElevationDeclined'], isTrue);

      await writeMacosElevationDeclined(false);
      expect(await readMacosElevationDeclined(), isFalse);
      final cleared =
          jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(cleared.containsKey('macosElevationDeclined'), isFalse);
    });
  });

  group('macOS elevation fallback', () {
    late ProcessManager coreProcess;

    setUp(() {
      coreProcess = ProcessManager('lux_core', const [], false,
          isWindowsOverride: false);
    });

    test(
        'a cancelled prompt falls back to Limited Mode without spinning forever',
        () async {
      bool declined = false;
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final mgr = _MacCoreManager(
        appState: appState,
        coreProcess: coreProcess,
        readMacElevationDeclinedFn: () async => declined,
        writeMacElevationDeclinedFn: (v) async => declined = v,
        isMacSudoersConfiguredFn: () async => false,
      )..throwCancelledOnRun = true;

      // Must complete (no hang) and end in Limited Mode.
      await mgr.startInitialCore()
          .timeout(const Duration(seconds: 5));

      expect(mgr.runCalls, 1, reason: 'the normal elevated launch is attempted');
      expect(mgr.unprivilegedCalls, 1,
          reason: 'cancellation triggers the unprivileged fallback');
      expect(appState.macosLimitedMode, isTrue);
      expect(declined, isTrue,
          reason: 'the decline is persisted so later launches skip the nag');
      mgr.dispose();
    });

    test(
        'previously declined + no sudoers starts unprivileged with no prompt',
        () async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      final mgr = _MacCoreManager(
        appState: appState,
        coreProcess: coreProcess,
        readMacElevationDeclinedFn: () async => true,
        writeMacElevationDeclinedFn: (_) async {},
        isMacSudoersConfiguredFn: () async => false,
      );

      await mgr.startInitialCore().timeout(const Duration(seconds: 5));

      expect(mgr.runCalls, 0,
          reason: 'no elevated launch (which could prompt) is attempted');
      expect(mgr.unprivilegedCalls, 1);
      expect(appState.macosLimitedMode, isTrue);
      mgr.dispose();
    });
  });

  group('restartCore forwards Limited Mode to coreProcess.run', () {
    test(
        'passes allowUnprivilegedMacOS: true when macosLimitedMode is true',
        () async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      appState.updateMacosLimitedMode(true);
      final proc = _RecordingProcessManager();
      final mgr = _RestartCoreManager(appState: appState, coreProcess: proc);

      await mgr.restartCore().timeout(const Duration(seconds: 5));

      expect(proc.runFlags, [true],
          reason:
              'a watchdog/limited-mode restart must never re-trigger an admin '
              'prompt');
      mgr.dispose();
    });

    test(
        'passes allowUnprivilegedMacOS: false when macosLimitedMode is false',
        () async {
      final appState = AppStateModel(ThemeMode.light, const Locale('en'));
      expect(appState.macosLimitedMode, isFalse);
      final proc = _RecordingProcessManager();
      final mgr = _RestartCoreManager(appState: appState, coreProcess: proc);

      await mgr.restartCore().timeout(const Duration(seconds: 5));

      expect(proc.runFlags, [false],
          reason: 'a full-mode restart keeps the normal (elevated) launch path');
      mgr.dispose();
    });
  });
}
