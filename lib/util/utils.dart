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
Future<String> getHomeDir() async {
  PackageInfo packageInfo = await PackageInfo.fromPlatform();
  final Directory appDocumentsDir = await getApplicationSupportDirectory();
  final Version currentVersion = Version.parse(packageInfo.version);
  final suffix = kReleaseMode ? '' : '-dev';
  final dir = path.join(appDocumentsDir.path, '${currentVersion.major}.0$suffix');
  try {
    Directory(dir).createSync(recursive: true);
  } catch (_) {}
  if (Platform.isWindows) {
    _migrateWindowsConfigDir(dir, suffix);
  }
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
    switch (e.type) {
      case DioExceptionType.connectionError:
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        final host = e.requestOptions.uri.host;
        if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
          return 'Lux background engine is reconnecting. Please try again in a moment.';
        }
        return 'Connection error while contacting server.';
      default:
        break;
    }
    if (e.message != null && e.message!.trim().isNotEmpty) {
      return e.message!.trim();
    }
  }
  return e.toString();
}

Future<void> setAutoConnect(CoreManager? coreManager) async {
  var isAutoConnect = await readAutoConnect();
  if (isAutoConnect) {
    try {
      await Future.delayed(const Duration(seconds: 2));
      await coreManager?.start();
      notifier.show(tr().connectOnOpenMsg);
    } catch (e) {
      final msg = extractErrorMessage(e);
      notifier.show(tr().connectOnOpenErrMsg(msg));
    }
  }
}

Future<void> setAutoLaunch(CoreManager? coreManager) async {
  try {
    var isAutoLaunch = await readAutoLaunch();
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

Future<String> getAppVersion() async {
  try {
    String pubspec = File(Paths.pubspec).readAsStringSync();
    final parsed = loadYaml(pubspec);
    if (parsed['version'] is String) {
      final version = parsed['version'] as String;
      return version;
    }
    throw "invalid version";
  } catch (e) {
    PackageInfo packageInfo = await PackageInfo.fromPlatform();
    return packageInfo.version;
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
