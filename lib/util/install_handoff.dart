/// Pure helpers for ensuring a single authoritative machine-wide Lux install
/// is launched when an Admin has installed Lux for all users (Windows
/// `C:\Program Files\lux\lux.exe` or macOS `/Applications/Lux.app`).
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:lux/core/policy_config.dart';
import 'package:path/path.dart' as p;

/// Environment variable set on handoff launches to guarantee redirect loops
/// are impossible.
const String luxHandoffEnvKey = 'LUX_HANDOFF_DONE';

/// Sentinel argument appended when redirecting through macOS `/usr/bin/open`
/// (which does not reliably forward custom environment variables across all
/// macOS versions). Stripped before app startup logic inspects `args`.
const String luxHandoffArg = '--lux-handoff-done';

/// Canonical macOS all-users app bundle path.
const String macOsCanonicalAppPath = '/Applications/Lux.app';

/// Canonical macOS app executable path (`PRODUCT_NAME = Lux`).
const String macOsCanonicalExecutablePath =
    '/Applications/Lux.app/Contents/MacOS/Lux';

/// Canonical macOS global LaunchAgent installed by Admin for all users.
const String macOsGlobalLaunchAgentPath =
    '/Library/LaunchAgents/com.github.igoogolx.lux.login.plist';

/// Relative path of the per-user duplicate LaunchAgent under `$HOME`.
const String macOsPerUserLaunchAgentRelPath =
    'Library/LaunchAgents/com.github.igoogolx.lux.login.plist';

enum InstallHandoffAction {
  none,
  redirect,
}

@immutable
class InstallHandoffDecision {
  final InstallHandoffAction action;
  final String? launchExecutable;
  final List<String> launchArgs;
  final Map<String, String> environment;
  final String? reason;

  const InstallHandoffDecision.none([this.reason])
      : action = InstallHandoffAction.none,
        launchExecutable = null,
        launchArgs = const [],
        environment = const {};

  const InstallHandoffDecision.redirect({
    required this.launchExecutable,
    required this.launchArgs,
    required this.environment,
    this.reason,
  }) : action = InstallHandoffAction.redirect;

  bool get shouldRedirect => action == InstallHandoffAction.redirect;
}

/// Removes the internal [luxHandoffArg] sentinel before normal argument checks.
List<String> stripInstallHandoffArgs(List<String> args) =>
    args.where((a) => a != luxHandoffArg).toList(growable: false);

String _normWin(String raw) {
  var s = raw.trim().replaceAll('/', '\\');
  while (s.length > 3 && s.endsWith('\\')) {
    s = s.substring(0, s.length - 1);
  }
  return s.toLowerCase();
}

/// Returns `true` when [executablePath] lives inside a Windows per-user
/// `AppData\Local\Programs\lux` install directory.
bool isWindowsPerUserLuxPath(String executablePath) {
  final norm = _normWin(executablePath);
  return norm.contains(r'\appdata\local\programs\lux\') ||
      norm.endsWith(r'\appdata\local\programs\lux');
}

/// Resolves the canonical machine-wide Windows `lux.exe` path from [env].
String windowsCanonicalExecutablePath(Map<String, String> env) {
  final rawPf = env['ProgramFiles'] ?? env['PROGRAMFILES'] ?? '';
  final pf = rawPf.trim().isNotEmpty ? rawPf.trim() : r'C:\Program Files';
  return p.windows.join(pf, 'lux', 'lux.exe');
}

/// Returns `true` when [path] appears to be a local development / CI build
/// directory on macOS rather than an installed app bundle.
bool isMacOsDevBuildPath(String path) {
  final lower = path.toLowerCase();
  return lower.contains('/build/macos/') ||
      lower.contains('/deriveddata/') ||
      lower.contains('/macos/build/products/') ||
      lower.contains('/.dart_tool/') ||
      lower.contains('/debug/') ||
      lower.contains('/profile/');
}

/// Extracts the enclosing `.app` bundle path from a macOS executable path
/// (e.g. `/Users/bob/Downloads/Lux.app/Contents/MacOS/Lux` →
/// `/Users/bob/Downloads/Lux.app`), or returns `null` if not inside a `.app`.
String? extractMacOsAppBundlePath(String executablePath) {
  final normalized = executablePath.trim().replaceAll('\\', '/');
  final stripped = normalized.startsWith('/System/Volumes/Data/')
      ? normalized.substring('/System/Volumes/Data'.length)
      : normalized;
  final marker = '.app/Contents/MacOS/';
  final idx = stripped.toLowerCase().indexOf(marker.toLowerCase());
  if (idx < 0) return null;
  return stripped.substring(0, idx + 4);
}

bool _isSameMacOsCanonicalApp(String appBundlePath) {
  var norm = appBundlePath.trim().replaceAll('\\', '/');
  while (norm.length > 1 && norm.endsWith('/')) {
    norm = norm.substring(0, norm.length - 1);
  }
  return norm.toLowerCase() == macOsCanonicalAppPath.toLowerCase();
}

/// Pure decision function determining whether the current process should
/// redirect to the single authoritative machine-wide Lux installation.
InstallHandoffDecision decideInstallHandoff({
  required bool isReleaseMode,
  required bool isWindows,
  required bool isMacOS,
  required String resolvedExecutable,
  required Map<String, String> environment,
  required List<String> args,
  required bool Function(String path) fileExists,
  required bool machinePolicyExists,
  bool isMacSudoersConfigured = false,
}) {
  if (!isReleaseMode) {
    return const InstallHandoffDecision.none('not-release-mode');
  }
  if (environment[luxHandoffEnvKey] == '1' || args.contains(luxHandoffArg)) {
    return const InstallHandoffDecision.none('handoff-already-done');
  }

  final forwardedArgs = stripInstallHandoffArgs(args);

  if (isWindows) {
    if (!isWindowsPerUserLuxPath(resolvedExecutable)) {
      return const InstallHandoffDecision.none('windows-not-per-user');
    }
    final canonicalExe = windowsCanonicalExecutablePath(environment);
    if (_normWin(resolvedExecutable) == _normWin(canonicalExe)) {
      return const InstallHandoffDecision.none('windows-already-canonical');
    }
    if (!fileExists(canonicalExe)) {
      return const InstallHandoffDecision.none('windows-canonical-missing');
    }
    return InstallHandoffDecision.redirect(
      launchExecutable: canonicalExe,
      launchArgs: forwardedArgs,
      environment: const {luxHandoffEnvKey: '1'},
      reason: 'windows-per-user-to-program-files',
    );
  }

  if (isMacOS) {
    if (isMacOsDevBuildPath(resolvedExecutable)) {
      return const InstallHandoffDecision.none('macos-dev-build-path');
    }
    final bundlePath = extractMacOsAppBundlePath(resolvedExecutable);
    if (bundlePath == null) {
      return const InstallHandoffDecision.none('macos-not-app-bundle');
    }
    if (_isSameMacOsCanonicalApp(bundlePath)) {
      return const InstallHandoffDecision.none('macos-already-canonical');
    }
    final canonicalExists = fileExists(macOsCanonicalExecutablePath) ||
        fileExists('/Applications/Lux.app/Contents/MacOS/lux');
    if (!canonicalExists) {
      return const InstallHandoffDecision.none('macos-canonical-missing');
    }
    if (!machinePolicyExists && !isMacSudoersConfigured) {
      return const InstallHandoffDecision.none(
          'macos-no-admin-policy-or-sudoers');
    }
    return InstallHandoffDecision.redirect(
      launchExecutable: '/usr/bin/open',
      launchArgs: [
        '-a',
        macOsCanonicalAppPath,
        '--args',
        ...forwardedArgs,
        luxHandoffArg,
      ],
      environment: const {luxHandoffEnvKey: '1'},
      reason: 'macos-duplicate-bundle-to-applications',
    );
  }

  return const InstallHandoffDecision.none('unsupported-platform');
}

/// Checks whether this process should hand off to the canonical machine-wide
/// Lux binary and, if so, starts it detached and returns `true` so `main()`
/// exits immediately.
Future<bool> maybePerformInstallHandoff(
  List<String> args, {
  Future<bool> Function()? isMacSudoersConfigured,
  bool? isReleaseModeOverride,
}) async {
  final release = isReleaseModeOverride ?? kReleaseMode;
  if (!release) return false;
  if (!Platform.isWindows && !Platform.isMacOS) return false;
  if (Platform.environment[luxHandoffEnvKey] == '1' ||
      args.contains(luxHandoffArg)) {
    return false;
  }

  final policyExists = File(
    machinePolicyPath(
      isWindows: Platform.isWindows,
      isMacOS: Platform.isMacOS,
    ),
  ).existsSync();

  var sudoersOk = false;
  if (Platform.isMacOS && !policyExists) {
    final bundlePath = extractMacOsAppBundlePath(Platform.resolvedExecutable);
    final isCandidate = bundlePath != null &&
        !isMacOsDevBuildPath(Platform.resolvedExecutable) &&
        !_isSameMacOsCanonicalApp(bundlePath) &&
        (File(macOsCanonicalExecutablePath).existsSync() ||
            File('/Applications/Lux.app/Contents/MacOS/lux').existsSync());
    if (isCandidate && isMacSudoersConfigured != null) {
      try {
        sudoersOk = await isMacSudoersConfigured();
      } catch (_) {
        sudoersOk = false;
      }
    }
  }

  final decision = decideInstallHandoff(
    isReleaseMode: release,
    isWindows: Platform.isWindows,
    isMacOS: Platform.isMacOS,
    resolvedExecutable: Platform.resolvedExecutable,
    environment: Platform.environment,
    args: args,
    fileExists: (path) => File(path).existsSync(),
    machinePolicyExists: policyExists,
    isMacSudoersConfigured: sudoersOk,
  );

  if (!decision.shouldRedirect || decision.launchExecutable == null) {
    return false;
  }

  try {
    final mergedEnv = Map<String, String>.from(Platform.environment)
      ..addAll(decision.environment);
    await Process.start(
      decision.launchExecutable!,
      decision.launchArgs,
      environment: mergedEnv,
      mode: ProcessStartMode.detached,
      runInShell: false,
    );
    return true;
  } catch (e) {
    debugPrint('[InstallHandoff] redirect failed (${decision.reason}): $e');
    return false;
  }
}

/// Removes a duplicate per-user macOS LaunchAgent when the global all-users
/// `/Library/LaunchAgents/com.github.igoogolx.lux.login.plist` exists, so
/// macOS never launches Lux twice or launches a stale copy at login.
Future<bool> cleanupDuplicateMacOsLaunchAgent({
  bool? isMacOSOverride,
  String? homeDirOverride,
  String globalPlistPath = macOsGlobalLaunchAgentPath,
}) async {
  final isMac = isMacOSOverride ?? Platform.isMacOS;
  if (!isMac) return false;
  try {
    if (!await File(globalPlistPath).exists()) return false;
    final home = homeDirOverride ?? Platform.environment['HOME'] ?? '';
    if (home.isEmpty) return false;
    final userPlist = File(p.join(home, macOsPerUserLaunchAgentRelPath));
    if (!await userPlist.exists()) return false;
    await userPlist.delete();
    return true;
  } catch (e) {
    debugPrint('[InstallHandoff] failed to remove duplicate LaunchAgent: $e');
    return false;
  }
}
