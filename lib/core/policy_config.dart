import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'core_config.dart';

/// Shared / Community PC machine-wide policy schema (version 1).
///
/// Mirrors the Go core's `policy.json` contract exactly:
/// ```json
/// {
///   "version": 1,
///   "promptCredsOnLogin": "login",
///   "promptAdmins": true,
///   "restrictStandardUsers": true,
///   "clearCredsOnLogoff": true,
///   "allowProxySwitching": true,
///   "lockQuit": false,
///   "defaultMode": "mixed"
/// }
/// ```
@immutable
class MachinePolicy {
  final int version;
  final String promptCredsOnLogin;
  final bool promptAdmins;
  final bool restrictStandardUsers;
  final bool clearCredsOnLogoff;
  final bool allowProxySwitching;
  final bool lockQuit;
  final String defaultMode;

  const MachinePolicy({
    this.version = 1,
    this.promptCredsOnLogin = '',
    this.promptAdmins = true,
    this.restrictStandardUsers = false,
    this.clearCredsOnLogoff = false,
    this.allowProxySwitching = true,
    this.lockQuit = false,
    this.defaultMode = '',
  });

  static String _normalizeDefaultMode(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'mixed':
        return 'mixed';
      case 'system':
        return 'system';
      case 'tun':
        return 'tun';
      default:
        return '';
    }
  }

  static String _normalizePolicyPromptMode(String? raw) {
    final trimmed = raw?.trim().toLowerCase() ?? '';
    if (trimmed.isEmpty) return '';
    return normalizePromptCredsOnLoginMode(trimmed);
  }

  factory MachinePolicy.fromJson(Map<String, dynamic> json) {
    return MachinePolicy(
      version: (json['version'] as num?)?.toInt() ?? 1,
      promptCredsOnLogin:
          _normalizePolicyPromptMode(json['promptCredsOnLogin'] as String?),
      promptAdmins: json.containsKey('promptAdmins')
          ? json['promptAdmins'] == true
          : true,
      restrictStandardUsers: json['restrictStandardUsers'] == true,
      clearCredsOnLogoff: json['clearCredsOnLogoff'] == true,
      allowProxySwitching: json.containsKey('allowProxySwitching')
          ? json['allowProxySwitching'] == true
          : true,
      lockQuit: json['lockQuit'] == true,
      defaultMode: _normalizeDefaultMode(json['defaultMode'] as String?),
    );
  }

  Map<String, dynamic> toJson() => {
        'version': version,
        if (promptCredsOnLogin.isNotEmpty)
          'promptCredsOnLogin': promptCredsOnLogin,
        'promptAdmins': promptAdmins,
        'restrictStandardUsers': restrictStandardUsers,
        'clearCredsOnLogoff': clearCredsOnLogoff,
        'allowProxySwitching': allowProxySwitching,
        'lockQuit': lockQuit,
        if (defaultMode.isNotEmpty) 'defaultMode': defaultMode,
      };

  MachinePolicy copyWith({
    int? version,
    String? promptCredsOnLogin,
    bool? promptAdmins,
    bool? restrictStandardUsers,
    bool? clearCredsOnLogoff,
    bool? allowProxySwitching,
    bool? lockQuit,
    String? defaultMode,
  }) {
    return MachinePolicy(
      version: version ?? this.version,
      promptCredsOnLogin: promptCredsOnLogin ?? this.promptCredsOnLogin,
      promptAdmins: promptAdmins ?? this.promptAdmins,
      restrictStandardUsers:
          restrictStandardUsers ?? this.restrictStandardUsers,
      clearCredsOnLogoff: clearCredsOnLogoff ?? this.clearCredsOnLogoff,
      allowProxySwitching: allowProxySwitching ?? this.allowProxySwitching,
      lockQuit: lockQuit ?? this.lockQuit,
      defaultMode: defaultMode ?? this.defaultMode,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MachinePolicy &&
        other.version == version &&
        other.promptCredsOnLogin == promptCredsOnLogin &&
        other.promptAdmins == promptAdmins &&
        other.restrictStandardUsers == restrictStandardUsers &&
        other.clearCredsOnLogoff == clearCredsOnLogoff &&
        other.allowProxySwitching == allowProxySwitching &&
        other.lockQuit == lockQuit &&
        other.defaultMode == defaultMode;
  }

  @override
  int get hashCode => Object.hash(
        version,
        promptCredsOnLogin,
        promptAdmins,
        restrictStandardUsers,
        clearCredsOnLogoff,
        allowProxySwitching,
        lockQuit,
        defaultMode,
      );
}

/// Response model for the Go core's `GET /policy` endpoint.
@immutable
class PolicyStatus {
  final bool managed;
  final bool isAdmin;
  final bool isRestricted;
  final bool seedPresent;
  final String osSessionId;
  final MachinePolicy policy;

  const PolicyStatus({
    this.managed = false,
    this.isAdmin = false,
    this.isRestricted = false,
    this.seedPresent = false,
    this.osSessionId = '',
    this.policy = const MachinePolicy(),
  });

  static const PolicyStatus unmanaged = PolicyStatus();

  factory PolicyStatus.fromJson(Map<String, dynamic> json) {
    final rawPolicy = json['policy'];
    final parsedPolicy = rawPolicy is Map
        ? MachinePolicy.fromJson(Map<String, dynamic>.from(rawPolicy))
        : const MachinePolicy();
    return PolicyStatus(
      managed: json['managed'] == true,
      isAdmin: json['isAdmin'] == true,
      isRestricted: json['isRestricted'] == true,
      seedPresent: json['seedPresent'] == true,
      osSessionId: json['osSessionId']?.toString() ?? '',
      policy: parsedPolicy,
    );
  }

  Map<String, dynamic> toJson() => {
        'managed': managed,
        'isAdmin': isAdmin,
        'isRestricted': isRestricted,
        'seedPresent': seedPresent,
        'osSessionId': osSessionId,
        'policy': policy.toJson(),
      };

  PolicyStatus copyWith({
    bool? managed,
    bool? isAdmin,
    bool? isRestricted,
    bool? seedPresent,
    String? osSessionId,
    MachinePolicy? policy,
  }) {
    return PolicyStatus(
      managed: managed ?? this.managed,
      isAdmin: isAdmin ?? this.isAdmin,
      isRestricted: isRestricted ?? this.isRestricted,
      seedPresent: seedPresent ?? this.seedPresent,
      osSessionId: osSessionId ?? this.osSessionId,
      policy: policy ?? this.policy,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PolicyStatus &&
        other.managed == managed &&
        other.isAdmin == isAdmin &&
        other.isRestricted == isRestricted &&
        other.seedPresent == seedPresent &&
        other.osSessionId == osSessionId &&
        other.policy == policy;
  }

  @override
  int get hashCode => Object.hash(
        managed,
        isAdmin,
        isRestricted,
        seedPresent,
        osSessionId,
        policy,
      );
}

/// Platform path for machine-wide `policy.json`.
String machinePolicyPath({bool? isWindows, bool? isMacOS}) {
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) return r'C:\ProgramData\Lux\policy.json';
  if (mac) return '/Library/Application Support/Lux/policy.json';
  return '/etc/lux/policy.json';
}

/// Platform path for machine-wide credential-free `seed_config.json`.
String machineSeedConfigPath({bool? isWindows, bool? isMacOS}) {
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) return r'C:\ProgramData\Lux\seed_config.json';
  if (mac) return '/Library/Application Support/Lux/seed_config.json';
  return '/etc/lux/seed_config.json';
}

/// Synchronously reads the machine-wide `policy.json` from disk, returning
/// `null` when absent or malformed.
MachinePolicy? readLocalMachinePolicySync({String? pathOverride}) {
  try {
    final file = File(pathOverride ?? machinePolicyPath());
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) {
      return MachinePolicy.fromJson(Map<String, dynamic>.from(decoded));
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Asynchronously reads the machine-wide `policy.json` from disk, returning
/// `null` when absent or malformed.
Future<MachinePolicy?> readLocalMachinePolicy({String? pathOverride}) async {
  try {
    final file = File(pathOverride ?? machinePolicyPath());
    if (!await file.exists()) return null;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is Map) {
      return MachinePolicy.fromJson(Map<String, dynamic>.from(decoded));
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Deep-clones arbitrary JSON-like values so callers can mutate the copy
/// without ever mutating the original map or nested lists/maps.
dynamic _deepCloneJson(dynamic value) {
  if (value is Map) {
    final out = <String, dynamic>{};
    value.forEach((k, v) {
      out[k.toString()] = _deepCloneJson(v);
    });
    return out;
  }
  if (value is List) {
    return value.map(_deepCloneJson).toList();
  }
  return value;
}

/// Deep-clones [raw] config, strips `password`, `passwd`, `auth_str`, and
/// `username` from all `http`/`socks5` proxy entries under both `"proxy"` (Go
/// core's `config.json` key) and `"proxies"` (without mutating [raw]), and
/// optionally sets `setting['mode'] = defaultMode` when specified.
Map<String, dynamic> stripCredentialsFromConfigMap(
  Map<String, dynamic> raw, {
  String? defaultMode,
}) {
  final cloned = _deepCloneJson(raw) as Map<String, dynamic>;

  for (final key in const ['proxy', 'proxies']) {
    final proxies = cloned[key];
    if (proxies is List) {
      for (final entry in proxies) {
        if (entry is Map<String, dynamic>) {
          final type = (entry['type'] as String? ?? '').trim().toLowerCase();
          if (type == 'http' || type == 'socks5') {
            entry.remove('password');
            entry.remove('passwd');
            entry.remove('auth_str');
            entry.remove('username');
          }
        }
      }
    }
  }

  final normalizedMode = defaultMode?.trim().toLowerCase() ?? '';
  if (normalizedMode == 'mixed' ||
      normalizedMode == 'system' ||
      normalizedMode == 'tun') {
    final existingSetting = cloned['setting'];
    final settingMap = existingSetting is Map<String, dynamic>
        ? existingSetting
        : <String, dynamic>{};
    settingMap['mode'] = normalizedMode;
    cloned['setting'] = settingMap;
  }

  return cloned;
}

/// Resolves the effective `promptCredsOnLogin` mode (`'off'`, `'login'`, or
/// `'always'`). A non-empty [MachinePolicy.promptCredsOnLogin] overrides the
/// user's local [localPrefsMode] for standard users, and for administrators
/// when [MachinePolicy.promptAdmins] is true.
String effectivePromptCredsOnLoginMode({
  required String localPrefsMode,
  MachinePolicy? machinePolicy,
  bool isAdmin = false,
}) {
  final policyMode = machinePolicy?.promptCredsOnLogin.trim() ?? '';
  if (policyMode.isNotEmpty && (!isAdmin || machinePolicy!.promptAdmins)) {
    return normalizePromptCredsOnLoginMode(policyMode);
  }
  return normalizePromptCredsOnLoginMode(localPrefsMode);
}

/// Pure helper determining whether saved HTTP/SOCKS5 credentials should be
/// cleared on logoff/user switch or explicit app exit.
bool shouldClearCredsForPolicy({
  required MachinePolicy? machinePolicy,
  required String effectiveMode,
  required bool isAdmin,
  required bool isLogoffOrUserSwitch,
}) {
  final policyClearOnLogoff = (machinePolicy?.clearCredsOnLogoff ?? false) &&
      (!isAdmin || (machinePolicy?.promptAdmins ?? true));
  if (isLogoffOrUserSwitch) {
    return policyClearOnLogoff || effectiveMode != 'off';
  }
  return policyClearOnLogoff || effectiveMode == 'always';
}

/// Parses `whoami.exe /groups /fo csv /nh` output to check for the
/// locale-independent Administrators well-known SID (`S-1-5-32-544`).
@visibleForTesting
bool parseWindowsWhoamiGroupsIsAdmin(String output) {
  return RegExp(r'(^|[^0-9-])S-1-5-32-544([^0-9-]|$)').hasMatch(output);
}

/// Checks locally whether the current OS account is an administrator.
Future<bool> isCurrentUserOsAdmin({
  Future<ProcessResult> Function(String exe, List<String> args)? runProcess,
}) async {
  final exec = runProcess ??
      (String exe, List<String> args) =>
          Process.run(exe, args, runInShell: false);
  try {
    if (Platform.isMacOS) {
      var user = (Platform.environment['USER'] ?? '').trim();
      if (user.isEmpty) {
        final idRes = await exec('id', ['-un']);
        if (idRes.exitCode == 0) {
          user = (idRes.stdout?.toString() ?? '').trim();
        }
      }
      if (user.isEmpty) return false;
      final res = await exec('dseditgroup', ['-o', 'checkmember', '-m', user, 'admin']);
      return res.exitCode == 0;
    }
    if (Platform.isWindows) {
      final res = await exec('whoami.exe', ['/groups', '/fo', 'csv', '/nh']);
      if (res.exitCode != 0) return false;
      return parseWindowsWhoamiGroupsIsAdmin(res.stdout?.toString() ?? '');
    }
    final uidRes = await exec('id', ['-u']);
    if (uidRes.exitCode == 0 && (uidRes.stdout?.toString() ?? '').trim() == '0') {
      return true;
    }
    final grpRes = await exec('id', ['-Gn']);
    if (grpRes.exitCode == 0) {
      final groups = (grpRes.stdout?.toString() ?? '').split(RegExp(r'\s+'));
      return groups.contains('sudo') ||
          groups.contains('wheel') ||
          groups.contains('admin');
    }
  } catch (_) {}
  return false;
}
