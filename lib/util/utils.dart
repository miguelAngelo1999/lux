import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:intl/intl.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:lux/const/const.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/tr.dart';
import 'package:lux/util/notifier.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:version/version.dart';
import 'package:win32_registry/win32_registry.dart';
import 'package:yaml/yaml.dart';

/// Directory holding config.json, lux_prefs.json and logs.
///
/// Debug and profile builds get a `-dev` sibling directory. Without this a
/// locally built app shares config.json with the copy installed in
/// /Applications: both cores read and rewrite the same rules and proxies, and
/// a test run can leave the installed app stopped with the system proxy still
/// pointing at a port nothing listens on, which takes the machine offline.
String? _cachedHomeDir;

Future<String> getHomeDir() async {
  if (_cachedHomeDir != null) return _cachedHomeDir!;
  final results = await Future.wait<Object>([
    PackageInfo.fromPlatform(),
    getApplicationSupportDirectory(),
  ]);
  final packageInfo = results[0] as PackageInfo;
  final appDocumentsDir = results[1] as Directory;
  final Version currentVersion = Version.parse(packageInfo.version);
  final suffix = kReleaseMode ? '' : '-dev';
  final dir = path.join(appDocumentsDir.path, '${currentVersion.major}.0$suffix');
  try {
    Directory(dir).createSync(recursive: true);
  } catch (_) {}
  if (Platform.isWindows) {
    _migrateWindowsConfigDir(dir, suffix);
  }
  _cachedHomeDir = dir;
  return dir;
}

void _migrateWindowsConfigDir(String canonicalDir, String suffix) {
  try {
    Directory(canonicalDir).createSync(recursive: true);
    final appData = Platform.environment['APPDATA'] ?? '';
    if (appData.isEmpty) return;
    final legacyDir = path.join(appData, 'com.github.igoogolx.lux', '1.0$suffix');
    final legacyDirObj = Directory(legacyDir);
    if (!legacyDirObj.existsSync()) return;

    final legacyCfg = File(path.join(legacyDir, 'config.json'));
    final canonicalCfg = File(path.join(canonicalDir, 'config.json'));

    if (legacyCfg.existsSync()) {
      bool shouldMigrate = false;
      if (!canonicalCfg.existsSync()) {
        shouldMigrate = true;
      } else {
        final legacyMod = legacyCfg.lastModifiedSync();
        final canonicalMod = canonicalCfg.lastModifiedSync();
        if (legacyMod.isAfter(canonicalMod)) {
          shouldMigrate = true;
        }
      }

      if (shouldMigrate) {
        if (canonicalCfg.existsSync()) {
          try {
            canonicalCfg.copySync('${canonicalCfg.path}.bak_pre_migration');
          } catch (_) {}
        }
        legacyCfg.copySync(canonicalCfg.path);
      }
    }

    final legacyPrefs = File(path.join(legacyDir, 'lux_prefs.json'));
    final canonicalPrefs = File(path.join(canonicalDir, 'lux_prefs.json'));
    if (legacyPrefs.existsSync() && !canonicalPrefs.existsSync()) {
      legacyPrefs.copySync(canonicalPrefs.path);
    }
  } catch (_) {}
}

Future<Map<String, dynamic>> readJsonFile(String filePath) async {
  var input = await File(filePath).readAsString();
  var map = jsonDecode(input);
  if (map is Map<String, dynamic>) {
    return map;
  }
  return {};
}

void exitApp() async {
  if (Platform.isWindows) {
    try {
      Process.runSync('taskkill', ['/F', '/IM', 'lux_core.exe']);
    } catch (_) {}
  }
  // Remove the single-instance lock file so a future launch isn't blocked
  if (Platform.isMacOS) {
    try {
      final appDir = Platform.environment['HOME'] ?? '';
      final lockFile = File('$appDir/Library/Application Support/com.github.igoogolx.lux/1.0/lux_app.lock');
      if (await lockFile.exists()) await lockFile.delete();
    } catch (_) {}
  }
  exit(0);
}

/// Returns `true` when [host] refers to the local loopback core API.
bool isLocalCoreHost(String host) {
  final h = host.trim().toLowerCase();
  return h.isEmpty ||
      h == '127.0.0.1' ||
      h == 'localhost' ||
      h == '::1' ||
      h == '[::1]' ||
      h == '0.0.0.0';
}

/// Returns `true` when [e] represents a transient connection-refused or timeout
/// error contacting the local `lux_core` daemon (including `SocketException`
/// wrapped inside `DioExceptionType.unknown` and Windows PT-BR errno 1225).
bool isTransientCoreConnectionError(Object e) {
  if (e is DioException) {
    final host = e.requestOptions.uri.host;
    final isConnType = e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout;
    if (isLocalCoreHost(host) && isConnType) {
      return true;
    }
    final inner = e.error;
    if (inner is SocketException &&
        (isLocalCoreHost(host) ||
            isTransientConnectionRefusedText(inner.toString()))) {
      return true;
    }
    if (isTransientConnectionRefusedText(e.toString())) {
      return true;
    }
    return false;
  }
  if (e is SocketException) {
    return isTransientConnectionRefusedText(e.toString());
  }
  return isTransientConnectionRefusedText(e.toString());
}

String extractErrorMessage(dynamic e) {
  if (e is DioException) {
    final data = e.response?.data;
    if (data is Map) {
      if (data['message'] != null &&
          data['message'].toString().trim().isNotEmpty) {
        return data['message'].toString().trim();
      }
      if (data['error'] != null &&
          data['error'].toString().trim().isNotEmpty) {
        return data['error'].toString().trim();
      }
    } else if (data is String && data.trim().isNotEmpty) {
      return data.trim();
    }
    final host = e.requestOptions.uri.host;
    switch (e.type) {
      case DioExceptionType.connectionError:
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        if (isLocalCoreHost(host)) {
          return 'Lux background engine is reconnecting. Please try again in a moment.';
        }
        return 'Connection error while contacting server.';
      case DioExceptionType.unknown:
        if (e.error is SocketException ||
            isTransientConnectionRefusedText(e.toString())) {
          if (isLocalCoreHost(host)) {
            return 'Lux background engine is reconnecting. Please try again in a moment.';
          }
          return 'Connection error while contacting server.';
        }
        return 'Connection error while contacting server.';
      case DioExceptionType.badResponse:
        final status = e.response?.statusCode;
        return status != null
            ? 'Request failed (HTTP $status).'
            : 'Request failed.';
      case DioExceptionType.cancel:
        return 'Request cancelled.';
      case DioExceptionType.badCertificate:
        return 'Certificate validation failed.';
    }
  }
  if (e is SocketException) {
    return isTransientConnectionRefusedText(e.toString())
        ? 'Lux background engine is reconnecting. Please try again in a moment.'
        : 'Connection error while contacting server.';
  }
  final raw = e.toString();
  final sanitized = sanitizeNotificationBody(raw);
  return sanitized ??
      'Lux background engine is reconnecting. Please try again in a moment.';
}

Future<void> setAutoConnect(CoreManager? coreManager) async {
  if (coreManager == null) return;
  var isAutoConnect = await readAutoConnect();
  if (!isAutoConnect) return;

  coreManager.appState.userWantsRunning = true;
  try {
    // If lux_core already started the tunnel in-process via -auto_start (or
    // LuxCoreService logon pre-start), adopt it immediately without a duplicate
    // POST /manager/start.
    final status = await coreManager.getManagerStatus().catchError(
      (_) => (isStarted: false, isTransitioning: false),
    );
    if (status.isStarted) {
      coreManager.appState.updateIsStarted(true);
      coreManager.onConnectionStateChanged?.call();
      notifier.show(tr().connectOnOpenMsg);
      return;
    }
    await coreManager.start();
    coreManager.appState.updateIsStarted(true);
    coreManager.onConnectionStateChanged?.call();
    notifier.show(tr().connectOnOpenMsg);
  } catch (e) {
    // Boot/login race: Wi-Fi or NIC may still be associating. Mark
    // pausedForNoNetwork so connectivity change / auto-resume reconnects as
    // soon as the interface comes up instead of waiting for the 30s watchdog.
    coreManager.appState.userWantsRunning = true;
    coreManager.appState.pausedForNoNetwork = true;
    coreManager.startPausedPoll();
    if (!isTransientCoreConnectionError(e)) {
      final msg = extractErrorMessage(e);
      notifier.show(tr().connectOnOpenErrMsg(msg));
    }
  }
}

Future<bool> _hasWindowsLuxAppTask() async {
  try {
    final res = await Process.run(
      'schtasks',
      ['/query', '/tn', 'LuxApp'],
      runInShell: false,
    );
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

void _deleteWindowsRunKeys() {
  if (!Platform.isWindows) return;
  try {
    final key = Registry.openPath(
      RegistryHive.currentUser,
      path: r'Software\Microsoft\Windows\CurrentVersion\Run',
      desiredAccessRights: AccessRights.writeOnly,
    );
    for (final name in ['lux', 'Lux']) {
      try {
        key.deleteValue(name);
      } catch (_) {}
    }
    key.close();
  } catch (_) {}
}

String _escapeXml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

Future<bool> _createWindowsLuxAppTask(String exePath) async {
  final user = Platform.environment['USERNAME'] ?? '';
  final domain = Platform.environment['USERDOMAIN'] ?? '';
  final userId = domain.isNotEmpty && user.isNotEmpty ? '$domain\\$user' : user;
  if (userId.isEmpty) return false;

  final xml = '''<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Lux proxy — start first at logon</Description></RegistrationInfo>
  <Triggers><LogonTrigger><Enabled>true</Enabled></LogonTrigger></Triggers>
  <Principals><Principal id="Author"><UserId>${_escapeXml(userId)}</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>4</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>${_escapeXml(exePath)}</Command><Arguments>$launchFromStartupArg</Arguments></Exec></Actions>
</Task>''';

  final tmpFile = File(path.join(Directory.systemTemp.path, 'luxapp_task.xml'));
  try {
    // Write UTF-16LE with BOM so schtasks /xml parses non-ASCII usernames safely.
    final codeUnits = xml.codeUnits;
    final bytes = <int>[0xFF, 0xFE];
    for (final cu in codeUnits) {
      bytes.add(cu & 0xFF);
      bytes.add((cu >> 8) & 0xFF);
    }
    await tmpFile.writeAsBytes(bytes, flush: true);
    final res = await Process.run(
      'schtasks',
      ['/create', '/tn', 'LuxApp', '/xml', tmpFile.path, '/f'],
      runInShell: false,
    );
    return res.exitCode == 0;
  } catch (_) {
    return false;
  } finally {
    try {
      if (await tmpFile.exists()) await tmpFile.delete();
    } catch (_) {}
  }
}

Future<void> _deleteWindowsLuxAppTask() async {
  try {
    await Process.run(
      'schtasks',
      ['/delete', '/tn', 'LuxApp', '/f'],
      runInShell: false,
    );
  } catch (_) {}
}

Future<bool> _hasLegacyAutoLaunchEntry() async {
  if (Platform.isMacOS) {
    final home = Platform.environment['HOME'] ?? '';
    if (home.isEmpty) return false;
    final legacyBoot = File('$home/Library/LaunchAgents/io.github.lux.boot.plist');
    final canonical = File('$home/Library/LaunchAgents/com.github.igoogolx.lux.login.plist');
    return await legacyBoot.exists() || await canonical.exists();
  }
  if (Platform.isWindows) {
    return await _hasWindowsLuxAppTask();
  }
  return false;
}

Future<void> setAutoLaunch(CoreManager? coreManager) async {
  try {
    var isAutoLaunch = await readAutoLaunch();

    // One-time v2 migration: legacy installers created LuxApp (Windows) or
    // io.github.lux.boot.plist (macOS) even when config.json had autoLaunch=false.
    // Preserve that behavior once so upgrading users don't lose boot startup.
    if (!isAutoLaunch && coreManager != null) {
      final migrated = await readAutoLaunchMigratedV2();
      if (!migrated) {
        await writeAutoLaunchMigratedV2(true);
        if (await _hasLegacyAutoLaunchEntry()) {
          try {
            final setting = await coreManager.getSetting();
            if (!setting.autoLaunch) {
              await coreManager.saveSetting(setting.copyWith(autoLaunch: true));
              isAutoLaunch = true;
            }
          } catch (_) {}
        }
      }
    }

    if (Platform.isWindows) {
      // Remove legacy HKCU\Run\lux so it never double-launches alongside LuxApp.
      _deleteWindowsRunKeys();
      final hasTask = await _hasWindowsLuxAppTask();
      if (isAutoLaunch) {
        final created = await _createWindowsLuxAppTask(Platform.resolvedExecutable);
        if (!created) {
          // Corporate GPO fallback when Task Scheduler creation is restricted.
          PackageInfo packageInfo = await PackageInfo.fromPlatform();
          launchAtStartup.setup(
            appName: packageInfo.appName,
            appPath: Platform.resolvedExecutable,
            args: [launchFromStartupArg],
          );
          if (!await launchAtStartup.isEnabled()) {
            await launchAtStartup.enable();
          }
        }
      } else if (hasTask) {
        await _deleteWindowsLuxAppTask();
      }
      return;
    }

    PackageInfo packageInfo = await PackageInfo.fromPlatform();
    launchAtStartup.setup(
      appName: packageInfo.appName,
      appPath: Platform.resolvedExecutable,
      args: [launchFromStartupArg],
    );
    var isEnabled = await launchAtStartup.isEnabled();
    if (isAutoLaunch && !isEnabled) {
      await launchAtStartup.enable();
      return;
    }
    if (isEnabled && !isAutoLaunch) {
      await launchAtStartup.disable();
    }
  } catch (e) {
    notifier.show(tr().setAutoLaunchErrMsg(e));
  }
}

const Set<String> _supportedLocaleCodes = {
  'en',
  'pt',
  'es',
  'it',
  'fil',
  'zh',
};

String _detectSystemLocaleTag() {
  try {
    final tag = PlatformDispatcher.instance.locale.toLanguageTag();
    if (tag.isNotEmpty && tag != 'und') return tag;
  } catch (_) {}
  try {
    final envLocale = Platform.localeName;
    if (envLocale.isNotEmpty) return envLocale;
  } catch (_) {}
  try {
    return Intl.getCurrentLocale();
  } catch (_) {}
  return 'en';
}

String _matchSupportedLanguage(String raw) {
  final normalized = raw.trim().toLowerCase();
  if (normalized.isEmpty) return 'en';
  final primary = normalized.split(RegExp(r'[-_]')).first;
  // Map legacy Tagalog code "tl" to Filipino ("fil").
  final mapped = primary == 'tl' ? 'fil' : primary;
  if (_supportedLocaleCodes.contains(mapped)) return mapped;
  return 'en';
}

/// Resolves a stored language preference (`"system"`, `"en"`, `"pt"`, etc.)
/// to a concrete supported [Locale]. When set to `"system"` (or empty), adapts
/// automatically to the OS language across all supported Lux translations.
Locale convertLocale(String locale, {String? systemLocaleOverride}) {
  final cleaned = locale.trim();
  if (cleaned.isEmpty || cleaned.toLowerCase() == 'system') {
    final osTag = systemLocaleOverride ?? _detectSystemLocaleTag();
    return Locale(_matchSupportedLanguage(osTag));
  }
  return Locale(_matchSupportedLanguage(cleaned));
}

/// Convenience helper returning the resolved supported language code for UI
/// and system tray translations.
String resolveLanguageCode(String pref, {String? systemLocaleOverride}) =>
    convertLocale(pref, systemLocaleOverride: systemLocaleOverride).languageCode;

Future<Locale> getLocale() async {
  // readLocale prefers the Flutter-side preference and falls back to the
  // language recorded in config.json.
  var curLanguage = await readLocale();
  return convertLocale(curLanguage);
}

typedef InitI10nLabel = ({
  String macOSElevateServiceInfo,
  String macOSNotElevatedMsg
});

Future<InitI10nLabel> getInitI10nLabel() async {
  var locale = await getLocale();

  if (locale == const Locale('zh')) {
    return (
      macOSElevateServiceInfo: "Lux 权限提升服务",
      macOSNotElevatedMsg: "核心没有以 root 身份运行"
    );
  }
  return (
    macOSElevateServiceInfo: "Lux elevation service",
    macOSNotElevatedMsg: "Lux_core is not run as root"
  );
}

Function compareVersion = (String a, String b) {
  var versionA = Version.parse(a);
  var versionB = Version.parse(b);
  return versionA.compareTo(versionB);
};

// Update checking lives in lib/util/updater.dart. It reads the appcast feed,
// verifies the download by sha256 and installs in place, which the previous
// GitHub-tag poll could not do. Call it via
// `updater.checkForUpdate()` + `updater.showUpdateDialog()`.

String formatBytes(int bytes) {
  var unit = "";
  var value = 0.0;
  if (bytes < 1024 * 1024) {
    value = bytes / 1024;
    unit = "KB";
  } else if (bytes < 1024 * 1024 * 1024) {
    value = bytes / (1024 * 1024);
    unit = "M";
  } else {
    value = (bytes / (1024 * 1024 * 1024));
    unit = "G";
  }
  final fixedNum = value >= 1000 ? 0 : 1;
  return '${value.toStringAsFixed(fixedNum)} $unit';
}

String? _cachedAppVersion;

Future<String> getAppVersion() async {
  if (_cachedAppVersion != null) return _cachedAppVersion!;
  if (kReleaseMode) {
    final packageInfo = await PackageInfo.fromPlatform();
    _cachedAppVersion = packageInfo.version;
    return _cachedAppVersion!;
  }
  try {
    String pubspec = File(Paths.pubspec).readAsStringSync();
    final parsed = loadYaml(pubspec);
    if (parsed['version'] is String) {
      _cachedAppVersion = parsed['version'] as String;
      return _cachedAppVersion!;
    }
    throw "invalid version";
  } catch (e) {
    PackageInfo packageInfo = await PackageInfo.fromPlatform();
    _cachedAppVersion = packageInfo.version;
    return _cachedAppVersion!;
  }
}

void resetSystemProxy() {
  if (!Platform.isWindows) {
    return;
  }
  const keyPath =
      r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';
  final key = Registry.openPath(
    RegistryHive.currentUser,
    path: keyPath,
    desiredAccessRights: AccessRights.writeOnly,
  );
  const dword = RegistryValue.int32('ProxyEnable', 0);
  key.createValue(dword);
  key.close();
}
