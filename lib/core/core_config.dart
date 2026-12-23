import 'package:flutter/material.dart';
import 'dart:convert';
import 'dart:io';

import 'package:lux/util/app_log.dart';
import 'package:lux/util/utils.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import '../const/const.dart';

// ── Local app preferences (lux_prefs.json) ──────────────────────────────────
// Deliberately separate from config.json, which lux_core owns and rewrites.
// Keeping Flutter-only settings here means we can never corrupt core config
// (notably the DNS server lists) by writing our own keys into it.

Future<String> _prefsPath() async {
  final homeDir = await getHomeDir();
  return path.join(homeDir, 'lux_prefs.json');
}

// Single shared in-memory copy of lux_prefs.json. Every write helper does
// `_readPrefs()` -> mutate -> `_writePrefs()` with awaits in between; handing
// each caller its own decoded copy let two concurrent writers silently undo
// each other's key (lost update). Mutating one shared map makes every write
// persist the union of all changes. Reloaded if the file changes on disk.
Map<String, dynamic>? _prefsCache;
DateTime? _prefsCacheMtime;
int? _prefsCacheLen;
String? _prefsCachePath;
bool _prefsWriteErrorLogged = false;

Future<Map<String, dynamic>> _readPrefs() async {
  try {
    final p = await _prefsPath();
    final f = File(p);
    if (!f.existsSync()) {
      final cache = _prefsCache ??= <String, dynamic>{};
      // Only drop data that came from a file that has since been deleted;
      // keep not-yet-persisted keys from in-flight first-run writers.
      if (_prefsCachePath != p || _prefsCacheMtime != null) cache.clear();
      _prefsCachePath = p;
      _prefsCacheMtime = null;
      _prefsCacheLen = null;
      return cache;
    }
    final mtime = f.lastModifiedSync();
    final len = f.lengthSync();
    if (_prefsCache != null &&
        _prefsCachePath == p &&
        _prefsCacheMtime == mtime &&
        _prefsCacheLen == len) {
      return _prefsCache!;
    }
    final decoded = jsonDecode(f.readAsStringSync());
    final map = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    if (_prefsCache != null && _prefsCachePath == p) {
      // Keep the same instance so callers mid read-modify-write still persist.
      _prefsCache!
        ..clear()
        ..addAll(map);
    } else {
      _prefsCache = map;
    }
    _prefsCachePath = p;
    _prefsCacheMtime = mtime;
    _prefsCacheLen = len;
    return _prefsCache!;
  } catch (_) {
    // Unreadable/half-written file: keep serving the last good copy rather
    // than an empty map that a subsequent write would persist (wiping prefs).
    return _prefsCache ??= <String, dynamic>{};
  }
}

Future<void> _writePrefs(Map<String, dynamic> prefs) async {
  try {
    final p = await _prefsPath();
    if (!identical(prefs, _prefsCache)) {
      // Defensive: a caller built its own map — merge so nothing is dropped.
      (_prefsCache ??= <String, dynamic>{}).addAll(prefs);
    }
    final data = jsonEncode(_prefsCache);
    // Atomic replace: readers never observe a truncated file.
    final tmp = File('$p.tmp');
    tmp.writeAsStringSync(data, flush: true);
    try {
      tmp.renameSync(p);
    } catch (_) {
      File(p).writeAsStringSync(data, flush: true);
      try {
        tmp.deleteSync();
      } catch (_) {}
    }
    _prefsCachePath = p;
    final written = File(p);
    _prefsCacheMtime = written.lastModifiedSync();
    _prefsCacheLen = written.lengthSync();
  } catch (e) {
    // Previously swallowed silently, which hid prefs (and telemetry
    // watermarks) never persisting. Log once per session to avoid spam.
    if (!_prefsWriteErrorLogged) {
      _prefsWriteErrorLogged = true;
      appLog('PREFS', 'failed to write lux_prefs.json: $e');
    }
  }
}

/// Drops the in-memory prefs cache (tests that rewrite lux_prefs.json).
@visibleForTesting
void resetPrefsCacheForTest() {
  _prefsCache = null;
  _prefsCacheMtime = null;
  _prefsCacheLen = null;
  _prefsCachePath = null;
  _prefsWriteErrorLogged = false;
}

/// Custom appcast URL — overrides [appcastUrl] when set.
/// Stored in local prefs so it survives app updates.
Future<String?> readCustomAppcastUrl() async {
  final prefs = await _readPrefs();
  final v = prefs['customAppcastUrl'];
  return v is String && v.isNotEmpty ? v : null;
}

Future<void> writeCustomAppcastUrl(String? url) async {
  final prefs = await _readPrefs();
  if (url == null || url.isEmpty) {
    prefs.remove('customAppcastUrl');
  } else {
    prefs['customAppcastUrl'] = url;
  }
  await _writePrefs(prefs);
}

/// Returns true if the update check should be skipped because:
/// - It was checked less than [minHours] hours ago (default 24h), OR
/// - The app was just updated (installed version matches last-seen appcast version)
Future<bool> shouldSkipUpdateCheck({int minHours = 24}) async {
  final prefs = await _readPrefs();
  final lastCheckStr = prefs['lastUpdateCheckAt'];
  if (lastCheckStr is String) {
    final last = DateTime.tryParse(lastCheckStr);
    if (last != null) {
      final hoursSince = DateTime.now().difference(last).inHours;
      if (hoursSince < minHours) return true;
    }
  }
  return false;
}

Future<void> writeLastUpdateCheckAt() async {
  final prefs = await _readPrefs();
  prefs['lastUpdateCheckAt'] = DateTime.now().toIso8601String();
  await _writePrefs(prefs);
}

/// Clears the last update check timestamp so the 24-hour auto-check throttle
/// is reset immediately (e.g. when switching update channels).
Future<void> clearLastUpdateCheckAt() async {
  final prefs = await _readPrefs();
  prefs.remove('lastUpdateCheckAt');
  await _writePrefs(prefs);
}

/// Whether the user has opted in to beta updates.
Future<bool> readBetaUpdatesEnabled() async {
  final prefs = await _readPrefs();
  return prefs['betaUpdatesEnabled'] == true;
}

Future<void> writeBetaUpdatesEnabled(bool enabled) async {
  final prefs = await _readPrefs();
  prefs['betaUpdatesEnabled'] = enabled;
  // Reset the 24h auto-check throttle immediately on channel switch
  prefs.remove('lastUpdateCheckAt');
  await _writePrefs(prefs);
}

// ── Auto-switch ────────────────────────────────────────────────────────────

/// Whether the auto-proxy-switch feature is enabled (opt-in, default off).
Future<bool> readAutoSwitchEnabled() async {
  final prefs = await _readPrefs();
  return prefs['autoSwitchEnabled'] == true;
}

/// Windows only: persisted when the user cancels the one-time `LuxCoreService`
/// UAC setup (or lacks admin rights), so Lux falls back cleanly to non-elevated
/// System mode without nagging with a UAC dialog on every subsequent launch.
Future<bool> readWindowsServiceDeclined() async {
  final prefs = await _readPrefs();
  return prefs['windowsServiceDeclined'] == true;
}

Future<void> writeWindowsServiceDeclined(bool declined) async {
  final prefs = await _readPrefs();
  if (declined) {
    prefs['windowsServiceDeclined'] = true;
  } else {
    prefs.remove('windowsServiceDeclined');
  }
  await _writePrefs(prefs);
}

/// macOS only: persisted when the user cancels the one-time admin elevation
/// prompt (or a standard non-admin account cannot authenticate), so Lux falls
/// back cleanly to non-elevated System (Local Proxy) mode without re-prompting
/// for admin on every subsequent launch. Mirrors [readWindowsServiceDeclined].
Future<bool> readMacosElevationDeclined() async {
  final prefs = await _readPrefs();
  return prefs['macosElevationDeclined'] == true;
}

Future<void> writeMacosElevationDeclined(bool declined) async {
  final prefs = await _readPrefs();
  if (declined) {
    prefs['macosElevationDeclined'] = true;
  } else {
    prefs.remove('macosElevationDeclined');
  }
  await _writePrefs(prefs);
}

Future<void> writeAutoSwitchEnabled(bool enabled) async {
  final prefs = await _readPrefs();
  prefs['autoSwitchEnabled'] = enabled;
  await _writePrefs(prefs);
}

// ── Stay connected (optional failover) ──────────────────────────────────────

/// Whether optional never-give-up backup failover is enabled (default off).
Future<bool> readStayConnectedEnabled() async {
  final prefs = await _readPrefs();
  return prefs['stayConnectedEnabled'] == true;
}

Future<void> writeStayConnectedEnabled(bool enabled) async {
  final prefs = await _readPrefs();
  prefs['stayConnectedEnabled'] = enabled;
  await _writePrefs(prefs);
}

/// Backup pool mode for Stay connected: `'all'` (default) or `'selected'`.
Future<String> readBackupMode() async {
  final prefs = await _readPrefs();
  return prefs['backupMode'] == 'selected' ? 'selected' : 'all';
}

Future<void> writeBackupMode(String mode) async {
  final prefs = await _readPrefs();
  prefs['backupMode'] = mode == 'selected' ? 'selected' : 'all';
  await _writePrefs(prefs);
}

/// Selected backup proxy IDs when [readBackupMode] == `'selected'`.
Future<List<String>> readBackupProxyIds() async {
  final prefs = await _readPrefs();
  final raw = prefs['backupProxyIds'];
  if (raw is List) {
    return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  }
  return <String>[];
}

Future<void> writeBackupProxyIds(List<String> ids) async {
  final prefs = await _readPrefs();
  prefs['backupProxyIds'] = ids.where((s) => s.isNotEmpty).toSet().toList();
  await _writePrefs(prefs);
}

// ── Interface Mode (Simple vs Advanced) ─────────────────────────────────────

/// Whether power-user Advanced Mode is enabled (default false = Simple Mode).
Future<bool> readAdvancedMode() async {
  final prefs = await _readPrefs();
  return prefs['advancedMode'] == true;
}

Future<void> writeAdvancedMode(bool enabled) async {
  final prefs = await _readPrefs();
  prefs['advancedMode'] = enabled;
  await _writePrefs(prefs);
}

// ── Prompt-for-credentials-on-login (shared/community computers) ─────────────
// Opt-in, default off. When on, Lux clears saved proxy passwords and prompts
// the user for fresh credentials before connecting, so a shared or community
// computer never reuses the previous person's saved password.

/// Whether a proxy type carries a user-entered password that the shared-
/// computer flow should clear and re-prompt for. Only forward-proxy types
/// (`'http'`, `'socks5'`) use username/password credentials typed by the user.
/// Shadowsocks keys, `direct`, and every other type are left untouched so the
/// flow never wipes a pre-shared key or a password the user cannot re-enter.
bool isCredentialPromptProxyType(String? type) {
  final t = type?.trim().toLowerCase();
  return t == 'http' || t == 'socks5';
}

/// Clamps any stored/incoming value to one of the three supported modes.
/// Unknown or null values fall back to `'off'` (existing behaviour).
String normalizePromptCredsOnLoginMode(String? raw) {
  switch (raw) {
    case 'login':
      return 'login';
    case 'always':
      return 'always';
    default:
      return 'off';
  }
}

/// Reads the prompt-for-credentials mode: `'off'`, `'login'`, or `'always'`.
Future<String> readPromptCredsOnLoginMode() async {
  final prefs = await _readPrefs();
  return normalizePromptCredsOnLoginMode(prefs['promptCredsOnLoginMode'] as String?);
}

Future<void> writePromptCredsOnLoginMode(String mode) async {
  final prefs = await _readPrefs();
  prefs['promptCredsOnLoginMode'] = normalizePromptCredsOnLoginMode(mode);
  await _writePrefs(prefs);
}

/// Reads the OS login session ID for which credentials were last saved.
Future<String> readLastPromptedOsSessionId() async {
  final prefs = await _readPrefs();
  final v = prefs['lastPromptedOsSessionId'];
  return v is String ? v : '';
}

Future<void> writeLastPromptedOsSessionId(String sessionId) async {
  final prefs = await _readPrefs();
  if (sessionId.isEmpty) {
    prefs.remove('lastPromptedOsSessionId');
  } else {
    prefs['lastPromptedOsSessionId'] = sessionId;
  }
  await _writePrefs(prefs);
}

/// Pure decision helper: whether to clear credentials and prompt on this launch.
/// - When [isPostUpdateRelaunch] is true -> never prompt, so an in-app update
///   that relaunches the app mid-session never logs the active user out.
/// - `'always'` -> always prompt.
/// - `'login'`  -> when [currentOsSessionId] is non-empty, prompt when
///   launched by the OS at login/restart OR when the OS session differs from
///   [lastPromptedOsSessionId]. Otherwise fall back to
///   `isLaunchFromStartUp || !autoLaunchEnabled`.
/// - `'off'` (or unknown) -> never prompt.
bool shouldPromptCredsOnLaunch({
  required String mode,
  required bool isLaunchFromStartUp,
  bool autoLaunchEnabled = true,
  bool isPostUpdateRelaunch = false,
  String? currentOsSessionId,
  String? lastPromptedOsSessionId,
}) {
  if (isPostUpdateRelaunch) return false;
  switch (normalizePromptCredsOnLoginMode(mode)) {
    case 'always':
      return true;
    case 'login':
      if (currentOsSessionId != null && currentOsSessionId.isNotEmpty) {
        return isLaunchFromStartUp ||
            currentOsSessionId != lastPromptedOsSessionId;
      }
      return isLaunchFromStartUp || !autoLaunchEnabled;
    default:
      return false;
  }
}

// ── Post-update relaunch immunity ────────────────────────────────────────────
// An in-app update installs a new build and relaunches Lux. That relaunch must
// not be mistaken for an OS login/restart, or the shared-computer flow would
// log the active user out mid-session right after they updated. The updater
// stamps a timestamp just before relaunching; the next launch consumes it once.

/// Records that an in-app update is about to relaunch the app, so the next
/// launch can recognise it and skip the credential prompt exactly once.
Future<void> writePostUpdateRelaunchAt({DateTime? now}) async {
  final prefs = await _readPrefs();
  prefs['postUpdateRelaunchAt'] = (now ?? DateTime.now()).toIso8601String();
  await _writePrefs(prefs);
}

/// Reads and clears the post-update relaunch marker. Returns true iff a marker
/// was present, parseable, not in the future (beyond a small clock skew), and
/// within [maxAge]. Always removes the key so it is consumed exactly once.
Future<bool> consumeRecentPostUpdateRelaunch({
  Duration maxAge = const Duration(minutes: 5),
  DateTime? now,
}) async {
  final prefs = await _readPrefs();
  final raw = prefs['postUpdateRelaunchAt'];
  final hadKey = prefs.containsKey('postUpdateRelaunchAt');
  if (hadKey) {
    prefs.remove('postUpdateRelaunchAt');
    await _writePrefs(prefs);
  }
  if (raw is! String || raw.isEmpty) return false;
  final stamped = DateTime.tryParse(raw);
  if (stamped == null) return false;
  final current = now ?? DateTime.now();
  const skew = Duration(minutes: 1);
  if (stamped.isAfter(current.add(skew))) return false;
  if (current.difference(stamped) > maxAge) return false;
  return true;
}

// ── Persisted pending credential-prompt proxy IDs ────────────────────────────
// When the shared-computer flow clears passwords and opens the prompt, it also
// persists the proxy IDs it is prompting for. If the user cancels (or the
// machine reboots) before re-entering credentials, the next launch re-reads
// these so the proxy is prompted again even though nothing was cleared that
// run and the username may already be blank. Each ID is removed once its
// credentials are saved.

Future<List<String>> readPromptCredsPendingIds() async {
  final prefs = await _readPrefs();
  final raw = prefs['promptCredsPendingIds'];
  if (raw is List) {
    return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  }
  return <String>[];
}

Future<void> writePromptCredsPendingIds(List<String> ids) async {
  final prefs = await _readPrefs();
  final cleaned = ids.where((s) => s.isNotEmpty).toSet().toList();
  if (cleaned.isEmpty) {
    prefs.remove('promptCredsPendingIds');
  } else {
    prefs['promptCredsPendingIds'] = cleaned;
  }
  await _writePrefs(prefs);
}

Future<void> removePromptCredsPendingId(String id) async {
  if (id.isEmpty) return;
  final prefs = await _readPrefs();
  final raw = prefs['promptCredsPendingIds'];
  if (raw is! List) return;
  final remaining =
      raw.map((e) => e.toString()).where((s) => s.isNotEmpty && s != id).toList();
  if (remaining.isEmpty) {
    prefs.remove('promptCredsPendingIds');
  } else {
    prefs['promptCredsPendingIds'] = remaining;
  }
  await _writePrefs(prefs);
}

/// A proxy's credential state at startup, as seen by the shared-computer flow
/// after it has attempted to clear saved passwords.
///
/// Pure value type with no core dependency so [selectStartupCredentialPromptIds]
/// can be unit-tested without a running core.
class StartupCredentialProxy {
  final String id;

  /// The proxy's type (`'http'`, `'socks5'`, `'shadowsocks'`, `'direct'`, …).
  /// Only credential-prompt types ([isCredentialPromptProxyType]) are ever
  /// eligible to prompt, so Shadowsocks keys and direct proxies are skipped.
  final String type;

  /// The proxy's username, if any. A non-empty username signals an auth proxy
  /// the user must sign in to.
  final String? username;

  /// Whether this proxy currently has an empty/absent password. On a shared
  /// computer this is true either because the password was just cleared, or
  /// because a prior user cancelled the sign-in prompt after an earlier clear.
  final bool hasEmptyPassword;

  /// Whether this launch's clear step just wiped a stored password for this
  /// proxy (i.e. [resetProxyPasswordSafe] succeeded for it this run).
  final bool clearedThisRun;

  /// Whether this proxy was left pending from a prior run (its ID was persisted
  /// in `promptCredsPendingIds` because an earlier launch cleared it but the
  /// user cancelled before re-entering credentials). Such a proxy qualifies on
  /// the next launch even though nothing was cleared and the username is blank.
  final bool pendingFromPriorRun;

  const StartupCredentialProxy({
    required this.id,
    this.type = 'http',
    required this.username,
    required this.hasEmptyPassword,
    required this.clearedThisRun,
    this.pendingFromPriorRun = false,
  });
}

/// Pure helper for the shared/community-computer launch flow: decides which
/// proxies to prompt the user to re-authenticate, and in what order.
///
/// Only proxies of a credential-prompt type ([isCredentialPromptProxyType])
/// are ever eligible; Shadowsocks keys, direct proxies, and other types are
/// skipped so their secrets are never wiped or prompted for.
///
/// Among eligible proxies, one qualifies for prompting when ANY of:
///   (a) its password was just cleared this run ([StartupCredentialProxy.clearedThisRun]),
///   (b) it already has an empty password AND a non-empty username, OR
///   (c) it was left pending from a prior run ([StartupCredentialProxy.pendingFromPriorRun]).
///
/// Cases (b)/(c) handle the shared-PC race where User B cancelled the prompt
/// after User A's password was wiped, leaving the proxy with an empty password
/// (and possibly a blank username after a reboot): User C must still be
/// prompted on the next launch even though nothing was cleared this run.
///
/// The returned list puts the currently selected proxy ([selectedId]) first
/// when it qualifies, followed by the remaining qualifying proxies in list
/// order, so the prompt opens on the proxy the user is about to use.
List<String> selectStartupCredentialPromptIds(
  List<StartupCredentialProxy> proxies, {
  required String? selectedId,
}) {
  bool qualifies(StartupCredentialProxy p) {
    if (!isCredentialPromptProxyType(p.type)) return false;
    if (p.clearedThisRun) return true;
    if (p.pendingFromPriorRun) return true;
    final hasUsername = p.username != null && p.username!.isNotEmpty;
    return p.hasEmptyPassword && hasUsername;
  }

  final qualifying = proxies.where(qualifies).toList();
  final selectedFirst = <String>[];
  final rest = <String>[];
  for (final p in qualifying) {
    if (selectedId != null && selectedId.isNotEmpty && p.id == selectedId) {
      selectedFirst.add(p.id);
    } else {
      rest.add(p.id);
    }
  }
  return [...selectedFirst, ...rest];
}

/// A proxy as seen by the shared-computer startup flow before any clearing.
class StartupProxyInfo {
  final String id;
  final String type;
  final String? username;

  /// Whether the list endpoint exposed an inline password for this proxy.
  final bool hasInlinePassword;

  const StartupProxyInfo({
    required this.id,
    required this.type,
    required this.username,
    this.hasInlinePassword = false,
  });
}

/// Result of [executeStartupCredentialPrompt]: whether a prompt was opened and
/// which proxy IDs it was opened for.
class StartupCredentialPromptResult {
  /// True when a credential prompt was opened (so the caller must skip
  /// auto-connect). False when no proxy qualified (caller falls through to the
  /// normal initClient / auto-connect path).
  final bool opened;
  final List<String> promptIds;

  const StartupCredentialPromptResult({
    required this.opened,
    required this.promptIds,
  });
}

/// Pure, injectable core of the shared/community-computer startup flow, so the
/// stop-before-clear ordering and the `isTransitioning` race can be unit-tested
/// without a running core or any Flutter widgets.
///
/// Order of operations, strictly:
///   1. Enumerate proxies ([getProxyList]).
///   2. Stop the tunnel FIRST: poll [getManagerStatus] while `isTransitioning`
///      (up to [maxTransitionWait]); if started or still transitioning, call
///      [manualStop]. Nothing flows under the previous user's credentials.
///   3. ONLY THEN clear passwords: for each credential-prompt-type proxy with a
///      stored password, call [resetProxyPassword]. Shadowsocks/direct/other
///      types are skipped so their secrets are never wiped.
///   4. Decide which IDs to prompt (selected-first), merging in any IDs left
///      [readPendingIds] from a cancelled prior run.
///   5. Persist the union via [writePendingIds] so a cancel/reboot re-prompts.
///   6. If any qualify, [openPrompt] with them and return opened=true; else
///      return opened=false so the caller auto-connects normally.
Future<StartupCredentialPromptResult> executeStartupCredentialPrompt({
  required Future<({bool isStarted, bool isTransitioning})> Function()
      getManagerStatus,
  required Future<void> Function() manualStop,
  required Future<({List<StartupProxyInfo> proxies, String? selectedId})>
          Function()
      getProxyList,
  required Future<bool> Function(String id) hasStoredPassword,
  required Future<bool> Function(String id) resetProxyPassword,
  required Future<List<String>> Function() readPendingIds,
  required Future<void> Function(List<String> ids) writePendingIds,
  required Future<void> Function(List<String> promptIds) openPrompt,
  Duration pollDelay = const Duration(milliseconds: 150),
  Duration maxTransitionWait = const Duration(seconds: 5),
  void Function(String message)? log,
}) async {
  void logLine(String m) => log?.call(m);

  // 1. Enumerate proxies.
  List<StartupProxyInfo> proxies = const [];
  String? selectedId;
  try {
    final listed = await getProxyList();
    proxies = listed.proxies;
    selectedId = listed.selectedId;
  } catch (e) {
    logLine('failed to enumerate proxies: $e');
  }

  // 2. Stop the tunnel FIRST, before clearing anything. Wait out any in-flight
  // transition so manualStop() acts on a settled state.
  try {
    var elapsed = Duration.zero;
    var status = await getManagerStatus();
    while (status.isTransitioning && elapsed < maxTransitionWait) {
      await Future.delayed(pollDelay);
      elapsed += pollDelay;
      status = await getManagerStatus();
    }
    if (status.isStarted || status.isTransitioning) {
      await manualStop();
      logLine('stopped tunnel before clearing credentials');
    }
  } catch (e) {
    logLine('failed to stop tunnel before clear: $e');
  }

  // 3. ONLY now clear passwords, and only for credential-prompt proxy types.
  final pendingPrior = <String>{...await readPendingIds().catchError((_) => <String>[])};
  final descriptors = <StartupCredentialProxy>[];
  for (final p in proxies) {
    final isPromptType = isCredentialPromptProxyType(p.type);
    final hasUsername = p.username != null && p.username!.isNotEmpty;
    var cleared = false;
    var hasEmptyPassword = !p.hasInlinePassword;
    if (isPromptType) {
      bool stored = p.hasInlinePassword || hasUsername;
      if (!stored) {
        try {
          stored = await hasStoredPassword(p.id);
        } catch (_) {}
      }
      if (stored) {
        try {
          cleared = await resetProxyPassword(p.id);
        } catch (e) {
          logLine('failed to clear password for ${p.id}: $e');
        }
      }
      hasEmptyPassword = cleared || !p.hasInlinePassword;
    }
    descriptors.add(StartupCredentialProxy(
      id: p.id,
      type: p.type,
      username: p.username,
      hasEmptyPassword: hasEmptyPassword,
      clearedThisRun: cleared,
      pendingFromPriorRun: pendingPrior.contains(p.id),
    ));
  }

  // 4. Decide which to prompt (selected-first), restricted to prompt types.
  final promptIds =
      selectStartupCredentialPromptIds(descriptors, selectedId: selectedId);

  // 5. Persist the union of pending IDs so a cancel/reboot re-prompts.
  if (promptIds.isNotEmpty) {
    final union = <String>{...pendingPrior, ...promptIds}.toList();
    try {
      await writePendingIds(union);
    } catch (e) {
      logLine('failed to persist pending prompt ids: $e');
    }
  }

  // 6. Open the prompt, or fall through to auto-connect when nothing qualifies.
  if (promptIds.isEmpty) {
    return StartupCredentialPromptResult(opened: false, promptIds: const []);
  }
  logLine('prompting for ${promptIds.length} proxy credential(s) on launch');
  await openPrompt(promptIds);
  return StartupCredentialPromptResult(opened: true, promptIds: promptIds);
}

// ── Hardware-adaptive visual effects preference ───────────────────────────────

Future<VisualEffectsMode> readVisualEffectsMode() async {
  final prefs = await _readPrefs();
  return parseVisualEffectsMode(prefs['visualEffectsMode'] as String?);
}

Future<void> writeVisualEffectsMode(VisualEffectsMode mode) async {
  final prefs = await _readPrefs();
  prefs['visualEffectsMode'] = mode.toWire();
  await _writePrefs(prefs);
}

/// Last proxy the user manually selected — used by auto-switch as fallback
/// when no internet and to restore the UI after auto-selection.
Future<String?> readLastUserProxyId() async {
  final prefs = await _readPrefs();
  final v = prefs['lastUserProxyId'];
  return v is String && v.isNotEmpty ? v : null;
}

Future<void> writeLastUserProxyId(String id) async {
  final prefs = await _readPrefs();
  prefs['lastUserProxyId'] = id;
  await _writePrefs(prefs);
}

// ── Recent usernames per proxy (for 1-click inline account swap) ────────────
// Stored locally in lux_prefs.json (usernames ONLY, never passwords) so people
// sharing a laptop can switch proxy usernames in 1 click without a modal.

const _maxRecentUsernames = 8;

Future<List<String>> readRecentUsernames(String proxyId) async {
  if (proxyId.isEmpty) return const [];
  final prefs = await _readPrefs();
  final rawMap = prefs['recentUsernamesByProxy'];
  if (rawMap is! Map) return const [];
  final rawList = rawMap[proxyId];
  if (rawList is! List) return const [];
  final out = <String>[];
  for (final entry in rawList) {
    if (entry is String) {
      final trimmed = entry.trim();
      if (trimmed.isNotEmpty && !out.contains(trimmed)) {
        out.add(trimmed);
      }
    }
  }
  return out;
}

Future<List<String>> recordRecentUsername(
    String proxyId, String username) async {
  final trimmed = username.trim();
  if (proxyId.isEmpty || trimmed.isEmpty) {
    return readRecentUsernames(proxyId);
  }
  final prefs = await _readPrefs();
  final existingMap = prefs['recentUsernamesByProxy'];
  final byProxy = existingMap is Map
      ? Map<String, dynamic>.from(existingMap)
      : <String, dynamic>{};
  final current = <String>[];
  final rawList = byProxy[proxyId];
  if (rawList is List) {
    for (final entry in rawList) {
      if (entry is String) {
        final s = entry.trim();
        if (s.isNotEmpty && s != trimmed && !current.contains(s)) {
          current.add(s);
        }
      }
    }
  }
  final updated = <String>[trimmed, ...current].take(_maxRecentUsernames).toList();
  byProxy[proxyId] = updated;
  prefs['recentUsernamesByProxy'] = byProxy;
  await _writePrefs(prefs);
  return updated;
}

/// Persists the latest available version when an update is found but not yet installed.
/// Cleared when the user installs the update or when "up to date" is confirmed.
/// This survives app restarts so the Settings tile always shows the badge.
Future<String?> readPendingUpdateVersion() async {
  final prefs = await _readPrefs();
  final v = prefs['pendingUpdateVersion'];
  return v is String && v.isNotEmpty ? v : null;
}

Future<void> writePendingUpdateVersion(String? version) async {
  final prefs = await _readPrefs();
  if (version == null || version.isEmpty) {
    prefs.remove('pendingUpdateVersion');
  } else {
    prefs['pendingUpdateVersion'] = version;
  }
  await _writePrefs(prefs);
}

/// Persists the version for which an OS/in-app update alert was already shown,
/// so periodic background checks notify at most once per released version.
Future<String?> readLastNotifiedUpdateVersion() async {
  final prefs = await _readPrefs();
  final v = prefs['lastNotifiedUpdateVersion'];
  return v is String && v.isNotEmpty ? v : null;
}

Future<void> writeLastNotifiedUpdateVersion(String? version) async {
  final prefs = await _readPrefs();
  if (version == null || version.isEmpty) {
    prefs.remove('lastNotifiedUpdateVersion');
  } else {
    prefs['lastNotifiedUpdateVersion'] = version;
  }
  await _writePrefs(prefs);
}

/// Whether the one-time first-install macOS notification permission prompt has
/// already been shown (or notifications were already enabled).
Future<bool> readMacNotificationPrompted() async {
  final prefs = await _readPrefs();
  return prefs['macNotificationPrompted'] == true;
}

Future<void> writeMacNotificationPrompted(bool prompted) async {
  final prefs = await _readPrefs();
  prefs['macNotificationPrompted'] = prompted;
  await _writePrefs(prefs);
}

/// Usage-reporting level: "off", "ops" (Basic) or "full". Absent defaults to
/// "ops" (app health, crashes, version, and core incidents — never domains);
/// users can switch to "off" at any time in Settings → Privacy.
Future<String> readTelemetryLevel() async {
  final prefs = await _readPrefs();
  final v = prefs['telemetryLevel'];
  return v is String && v.isNotEmpty ? v : 'ops';
}

Future<void> writeTelemetryLevel(String level) async {
  final prefs = await _readPrefs();
  prefs['telemetryLevel'] = level;
  await _writePrefs(prefs);
}

/// Reads an existing anonymous device id without creating one (used when
/// telemetry is still off so no identifier is generated before opt-in).
Future<String?> readTelemetryUuidIfExists() async {
  final prefs = await _readPrefs();
  final existing = prefs['telemetryUuid'];
  return existing is String && existing.isNotEmpty ? existing : null;
}

/// Watermark timestamp of the last blackbox.json incident forwarded to
/// telemetry, so restarts never replay old incidents.
Future<String?> readLastBlackboxTelemetryAt() async {
  final prefs = await _readPrefs();
  final v = prefs['lastBlackboxTelemetryAt'];
  return v is String && v.isNotEmpty ? v : null;
}

Future<void> writeLastBlackboxTelemetryAt(String isoTimestamp) async {
  final prefs = await _readPrefs();
  prefs['lastBlackboxTelemetryAt'] = isoTimestamp;
  await _writePrefs(prefs);
}

/// Stable anonymous device id, generated on first read.
///
/// Random and unrelated to any account; it exists so a user can quote it when
/// reporting a problem. Stored in lux_prefs.json so it survives app updates.
Future<String> readOrCreateTelemetryUuid() async {
  final prefs = await _readPrefs();
  final existing = prefs['telemetryUuid'];
  if (existing is String && existing.isNotEmpty) return existing;
  final generated = const Uuid().v4();
  prefs['telemetryUuid'] = generated;
  await _writePrefs(prefs);
  return generated;
}

/// Shared secret for the local core API, generated on first read.
///
/// Persisted rather than regenerated per launch so a CoreManager captured by
/// a widget keeps working after the core or the app restarts. A fresh secret
/// each time left held references pointing at a token the core had retired,
/// which surfaced as WebSocket upgrades failing with 401.
Future<String> readOrCreateApiSecret() async {
  final prefs = await _readPrefs();
  final existing = prefs['apiSecret'];
  if (existing is String && existing.isNotEmpty) return existing;
  final generated = const Uuid().v4();
  prefs['apiSecret'] = generated;
  await _writePrefs(prefs);
  return generated;
}

/// Selected UI language: "system", "en", or a language code such as "pt".
///
/// Stored in lux_prefs.json, but falls back to the `language` field in
/// config.json so an existing choice made through the web dashboard is honoured.
/// Writing goes only to prefs, because config.json belongs to lux_core and a
/// partial write there risks clobbering fields it owns.
Future<String> readLocale() async {
  final prefs = await _readPrefs();
  final v = prefs['language'];
  if (v is String && v.isNotEmpty) return v;
  return readLanguage();
}

Future<void> setLocale(String code) async {
  final prefs = await _readPrefs();
  prefs['language'] = code;
  await _writePrefs(prefs);
}

/// Persist the theme choice alongside the other Flutter-only preferences.
Future<void> writeTheme(ThemeMode mode) async {
  final prefs = await _readPrefs();
  prefs['theme'] = switch (mode) {
    ThemeMode.light => 'light',
    ThemeMode.dark => 'dark',
    ThemeMode.system => 'system',
  };
  await _writePrefs(prefs);
}

Future<bool> readAutoLaunchMigratedV2() async {
  final prefs = await _readPrefs();
  return prefs['autoLaunchMigratedV2'] == true;
}

Future<void> writeAutoLaunchMigratedV2(bool value) async {
  final prefs = await _readPrefs();
  prefs['autoLaunchMigratedV2'] = value;
  await _writePrefs(prefs);
}

Future<String> getAppVersionString() async {
  try {
    return (await PackageInfo.fromPlatform()).version;
  } catch (_) {
    return 'unknown';
  }
}

Future<Map<String, dynamic>> readConfig() async {
  try {
    var homeDir = await getHomeDir();
    var configPath = path.join(homeDir, 'config.json');
    return await readJsonFile(configPath);
  } catch (e) {
    return {};
  }
}

Future<Map<String, dynamic>> readSetting() async {
  try {
    final config = await readConfig();
    if (config.containsKey('setting') &&
        config['setting'] is Map<String, dynamic>) {
      return config['setting'] as Map<String, dynamic>;
    }
    return {};
  } catch (e) {
    return {};
  }
}

ThemeMode convertTheme(String theme) {
  switch (theme) {
    case 'dark':
      return ThemeMode.dark;
    case 'light':
      return ThemeMode.light;
    default:
      return ThemeMode.system;
  }
}

Future<ThemeMode> readTheme() async {
  var setting = await readSetting();
  if (setting.containsKey('theme') && setting['theme'] is String) {
    return convertTheme(setting['theme']);
  }
  return ThemeMode.system;
}

enum ClientMode {
  light,
  webview,
}

Future<ClientMode> readClientMode() async {
  var setting = await readSetting();
  if (setting.containsKey('lightClientMode') &&
      setting['lightClientMode'] is bool) {
    if (setting['lightClientMode']) {
      return ClientMode.light;
    }
  }
  return ClientMode.webview;
}

Future<bool> readAutoLaunch() async {
  var setting = await readSetting();
  if (setting.containsKey('autoLaunch') && setting['autoLaunch'] is bool) {
    return setting['autoLaunch'] as bool;
  }
  return false;
}

Future<bool> readAutoConnect() async {
  var setting = await readSetting();
  if (setting.containsKey('autoConnect') && setting['autoConnect'] is bool) {
    return setting['autoConnect'] as bool;
  }
  return false;
}

Future<String> readLanguage() async {
  var setting = await readSetting();
  if (setting.containsKey('language') && setting['language'] is String) {
    return setting['language'] as String;
  }
  return 'system';
}

enum ProxyMode { tun, system, mixed }

Future<ProxyMode> readProxyMode() async {
  var setting = await readSetting();
  if (setting.containsKey('mode') && setting['mode'] is String) {
    var mode = setting['mode'] as String;
    switch (mode) {
      case 'system':
        return ProxyMode.system;
      case 'tun':
        return ProxyMode.tun;
      case 'mixed':
        return ProxyMode.mixed;
    }
  }
  return ProxyMode.system;
}

/// Reads the local proxy server port configured in setting or prefs, falling back to 1090.
Future<int> readLocalServerPort() async {
  try {
    final prefs = await _readPrefs();
    final pPort = prefs['localServerPort'] ?? prefs['proxyPort'];
    if (pPort is int && pPort > 0) return pPort;
    if (pPort is String) {
      final parsed = int.tryParse(pPort);
      if (parsed != null && parsed > 0) return parsed;
    }
  } catch (_) {}
  try {
    final setting = await readSetting();
    final localServer = setting['localServer'];
    if (localServer is Map) {
      final port = localServer['port'];
      if (port is int && port > 0) return port;
      if (port is String) {
        final parsed = int.tryParse(port);
        if (parsed != null && parsed > 0) return parsed;
      }
    }
  } catch (_) {}
  return 1090;
}

Future<int> readProxyPort() => readLocalServerPort();

List<ProxyList> sortProxyList(
    List<ProxyList> groups, List<SubscriptionItem> subscriptions) {
  final sortedIds = <String>[localServersGroupKey];
  for (var i = subscriptions.length - 1; i >= 0; i--) {
    sortedIds.add(subscriptions[i].id);
  }
  final newGroups = <ProxyList>[];
  for (var sortedId in sortedIds) {
    var filteredGroups = groups.where((g) => g.id == sortedId);
    var group = filteredGroups.firstOrNull;
    if (group != null) {
      newGroups.add(group);
    }
  }
  return newGroups;
}

List<ProxyList> convertProxyListToGroup(
    List<ProxyItem> items, List<SubscriptionItem> subscriptions) {
  Map<String, List<ProxyItem>> groupMap = {};
  for (var item in items) {
    if (item.subscription is String) {
      var groupName = item.subscription as String;
      if (!groupMap.containsKey(groupName)) {
        groupMap[groupName] = [];
      }
      groupMap[groupName]!.add(item);
    } else {
      if (!groupMap.containsKey(localServersGroupKey)) {
        groupMap[localServersGroupKey] = [];
      }
      groupMap[localServersGroupKey]!.add(item);
    }
  }

  List<ProxyList> groups = [];
  groupMap.forEach((groupName, proxies) {
    groups.add(ProxyList(proxies, groupName));
  });

  return sortProxyList(groups, subscriptions);
}

class ProxyItem {
  final String id;
  final String name;
  final String type;
  final String? server;
  final int? port;
  final String? subscription;
  final String? username;
  final String? password;
  final bool passwordLocked;
  final String? passwordMode;
  final String? pacUrl;

  ProxyItem(
      this.id, this.name, this.server, this.port, this.subscription, this.type,
      {this.username,
      this.password,
      this.passwordLocked = false,
      this.passwordMode,
      this.pacUrl});

  ProxyItem.fromJson(Map<String, dynamic> json)
      : id = (json['id'] as String),
        name = (json['name'] as String),
        type = (json['type'] as String),
        server = (json['server'] is String ? json['server'] as String : null),
        subscription = (json['subscription'] is String
            ? json['subscription'] as String
            : null),
        port = (json['port'] is int ? json['port'] as int : null),
        username =
            (json['username'] is String ? json['username'] as String : null),
        password = (json['password'] is String ? json['password'] : null),
        passwordLocked = (json['passwordLocked'] is bool ? json['passwordLocked'] : false),
        passwordMode = (json['passwordMode'] is String ? json['passwordMode'] as String : null),
        pacUrl = (json['pacUrl'] is String ? json['pacUrl'] as String : null);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
      };
}

/// Detailed proxy configuration including sensitive fields like password.
class ProxyDetail {
  final String id;
  final String name;
  final String type;
  final String? server;
  final int? port;
  final String? password;
  final Map<String, dynamic> raw;

  ProxyDetail({
    required this.id,
    required this.name,
    required this.type,
    this.server,
    this.port,
    this.password,
    required this.raw,
  });

  factory ProxyDetail.fromJson(Map<String, dynamic> json) {
    return ProxyDetail(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      type: json['type'] as String? ?? '',
      server: json['server'] as String?,
      port: json['port'] as int?,
      password: json['password'] as String?,
      raw: json,
    );
  }
}

class ProxyList {
  final List<ProxyItem> proxies;
  final String id;

  ProxyList(this.proxies, this.id);

  ProxyList.fromJson(Map<String, dynamic> json)
      : proxies = json['proxies'] != null
            ? (json['proxies'] as List)
                .map((asset) =>
                    ProxyItem.fromJson(asset as Map<String, dynamic>))
                .toList()
            : <ProxyItem>[],
        id = (json['selectedId'] as String);

  Map<String, dynamic> toJson() =>
      {'proxies': proxies.map((asset) => asset.toJson()).toList(), id: id};
}

class SubscriptionItem {
  final String id;
  final String url;
  final String name;
  final String remark;

  SubscriptionItem(
    this.id,
    this.url,
    this.name,
    this.remark,
  );

  SubscriptionItem.fromJson(Map<String, dynamic> json)
      : id = (json['id'] as String),
        url = (json['url'] as String),
        name = (json['name'] as String),
        remark = (json['remark'] as String);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'url': url,
        'remark': remark,
      };
}

class SubscriptionList {
  late List<SubscriptionItem> value;

  SubscriptionList(this.value);

  SubscriptionList.fromJson(Map<String, dynamic> json) {
    value = json['subscriptions'] != null
        ? (json['subscriptions'] as List)
            .map((asset) =>
                SubscriptionItem.fromJson(asset as Map<String, dynamic>))
            .toList()
        : <SubscriptionItem>[];
  }

  Map<String, dynamic> toJson() => {'value': value};
}

class ProxyListGroup {
  final List<ProxyItem> allProxies;
  final List<SubscriptionItem> subscriptions;
  late String selectedId;

  late List<ProxyList> groups;

  ProxyListGroup(
      {required this.allProxies,
      required this.subscriptions,
      required this.selectedId})
      : groups = convertProxyListToGroup(allProxies, subscriptions);
}

class RuleList {
  final List<String> rules;
  String selectedId;

  RuleList(this.rules, this.selectedId);

  RuleList.fromJson(Map<String, dynamic> json)
      : rules = json['rules'] != null
            ? (json['rules'] as List).map((asset) => asset as String).toList()
            : <String>[],
        selectedId = (json['selectedId'] as String);

  Map<String, dynamic> toJson() => {'rules': rules};
}

/// A rule that can never match, because an earlier rule with a different policy
/// already covers everything it would.
///
/// Ordered first-match evaluation makes this the most common misrouting cause,
/// and it is invisible without tooling: the rule looks correct in the list.
class RuleShadow {
  final String ruleId;
  final String ruleSlug;
  final String shadowedById;
  final String shadowedBySlug;
  final String reason;

  const RuleShadow({
    required this.ruleId,
    required this.ruleSlug,
    required this.shadowedById,
    required this.shadowedBySlug,
    required this.reason,
  });

  factory RuleShadow.fromJson(Map<String, dynamic> json) => RuleShadow(
        ruleId: json['ruleId'] as String? ?? '',
        ruleSlug: json['ruleSlug'] as String? ?? '',
        shadowedById: json['shadowedById'] as String? ?? '',
        shadowedBySlug: json['shadowedBySlug'] as String? ?? '',
        reason: json['reason'] as String? ?? '',
      );
}

/// A rule that cannot be applied, typically because its target proxy is gone.
class RuleBroken {
  final String ruleId;
  final String ruleSlug;
  final String reason;

  const RuleBroken({
    required this.ruleId,
    required this.ruleSlug,
    required this.reason,
  });

  factory RuleBroken.fromJson(Map<String, dynamic> json) => RuleBroken(
        ruleId: json['ruleId'] as String? ?? '',
        ruleSlug: json['ruleSlug'] as String? ?? '',
        reason: json['reason'] as String? ?? '',
      );
}

class RuleDiagnostics {
  final List<RuleShadow> shadowed;
  final List<RuleBroken> broken;

  const RuleDiagnostics({required this.shadowed, required this.broken});

  factory RuleDiagnostics.fromJson(Map<String, dynamic> json) =>
      RuleDiagnostics(
        shadowed: ((json['shadowed'] as List?) ?? [])
            .map((e) => RuleShadow.fromJson(e as Map<String, dynamic>))
            .toList(),
        broken: ((json['broken'] as List?) ?? [])
            .map((e) => RuleBroken.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  /// Shadow keyed by the shadowed rule's id, for quick row lookup.
  Map<String, RuleShadow> get shadowById =>
      {for (final s in shadowed) s.ruleId: s};
}

/// A single rule parsed from a PAC script.
class PACRuleItem {
  final String ruleType; // DOMAIN, DOMAIN-SUFFIX, IP-CIDR
  final String payload;  // e.g. "example.com", "10.0.0.0/8"
  final String policy;   // DIRECT or PROXY
  final String? function; // dnsDomainIs, shExpMatch, isInNet

  const PACRuleItem({
    required this.ruleType,
    required this.payload,
    required this.policy,
    this.function,
  });

  factory PACRuleItem.fromJson(Map<String, dynamic> json) => PACRuleItem(
        ruleType: json['ruleType'] as String? ?? '',
        payload:  json['payload']  as String? ?? '',
        policy:   json['policy']   as String? ?? '',
        function: json['function'] as String?,
      );
}

/// Result of fetching and parsing a proxy's PAC URL.
class PACRulesResult {
  final String pacUrl;
  final String rawScript;
  final String upstream;
  final List<PACRuleItem> rules;
  final String? error;

  const PACRulesResult({
    required this.pacUrl,
    this.rawScript = '',
    this.upstream = '',
    required this.rules,
    this.error,
  });

  factory PACRulesResult.fromJson(Map<String, dynamic> json) => PACRulesResult(
        pacUrl: json['pacUrl'] as String? ?? '',
        rawScript: json['rawScript'] as String? ?? json['script'] as String? ?? '',
        upstream: json['upstream'] as String? ?? '',
        rules: ((json['rules'] as List?) ?? [])
            .map((e) => PACRuleItem.fromJson(e as Map<String, dynamic>))
            .toList(),
        error: json['error'] as String?,
      );
}

/// Result of evaluating a URL against a PAC script.
class PACTestResult {
  final String directive;
  final String action; // DIRECT or PROXY
  final String upstream;
  final String? error;

  const PACTestResult({
    required this.directive,
    required this.action,
    required this.upstream,
    this.error,
  });

  factory PACTestResult.fromJson(Map<String, dynamic> json) => PACTestResult(
        directive: json['directive'] as String? ?? '',
        action: json['action'] as String? ?? 'DIRECT',
        upstream: json['upstream'] as String? ?? '',
        error: json['error'] as String?,
      );
}

/// A display grouping for rules. Groups do not nest.
class RuleGroup {
  final String id;
  final String name;
  final bool enabled;
  final int order;

  const RuleGroup({
    required this.id,
    required this.name,
    required this.enabled,
    required this.order,
  });

  factory RuleGroup.fromJson(Map<String, dynamic> json) => RuleGroup(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        enabled: json['enabled'] as bool? ?? true,
        order: json['order'] as int? ?? 0,
      );
}

class CustomizedRuleItem {
  /// Stable, opaque, assigned once by the core. Every mutation targets this.
  ///
  /// Rules used to be addressed by their raw string, which also encoded
  /// enabled state, so toggling a rule changed its identity and operations
  /// keyed on it acted on the wrong rule or none at all.
  final String id;

  /// Readable label derived from the rule's content, regenerated whenever the
  /// content changes. For display and logs only; never an identity.
  final String slug;

  /// Empty for rules in the implicit default group.
  final String groupId;

  final String ruleType;
  final String payload;
  final String policy;
  final bool disabled;
  final String raw;

  /// "tcp", "udp", or empty for both.
  final String network;

  /// Set when the rule cannot be applied, typically because the proxy it
  /// targets was deleted. Such a rule is kept and shown rather than dropped.
  final String broken;

  final int order;

  const CustomizedRuleItem({
    required this.id,
    required this.slug,
    required this.groupId,
    required this.ruleType,
    required this.payload,
    required this.policy,
    required this.disabled,
    required this.raw,
    this.network = '',
    this.broken = '',
    this.order = 0,
  });

  bool get isBroken => broken.isNotEmpty;

  factory CustomizedRuleItem.fromJson(Map<String, dynamic> json) =>
      CustomizedRuleItem(
        id: json['id'] as String? ?? '',
        slug: json['slug'] as String? ?? '',
        groupId: json['groupId'] as String? ?? '',
        ruleType: json['ruleType'] as String? ?? '',
        payload: json['payload'] as String? ?? '',
        policy: json['policy'] as String? ?? '',
        disabled: json['disabled'] as bool? ?? false,
        raw: json['raw'] as String? ?? '',
        network: json['network'] as String? ?? '',
        broken: json['broken'] as String? ?? '',
        order: json['order'] as int? ?? 0,
      );

  CustomizedRuleItem copyWith({
    String? id,
    String? slug,
    String? groupId,
    String? ruleType,
    String? payload,
    String? policy,
    bool? disabled,
    String? raw,
    String? network,
    String? broken,
    int? order,
  }) =>
      CustomizedRuleItem(
        id: id ?? this.id,
        slug: slug ?? this.slug,
        groupId: groupId ?? this.groupId,
        ruleType: ruleType ?? this.ruleType,
        payload: payload ?? this.payload,
        policy: policy ?? this.policy,
        disabled: disabled ?? this.disabled,
        raw: raw ?? this.raw,
        network: network ?? this.network,
        broken: broken ?? this.broken,
        order: order ?? this.order,
      );

  String toRawString() => network.isEmpty
      ? '$ruleType,$payload,$policy'
      : '$ruleType,$payload,$policy,$network';

  /// Identity is the id, so a list can key rows on it and survive edits.
  @override
  bool operator ==(Object other) =>
      other is CustomizedRuleItem && other.id == id && id.isNotEmpty;

  @override
  int get hashCode => id.hashCode;
}

// Define the data classes
class Speed {
  final Proxy proxy;
  final Direct direct;

  Speed({required this.proxy, required this.direct});

  factory Speed.fromJson(Map<String, dynamic> json) {
    return Speed(
      proxy: Proxy.fromJson(json['proxy']),
      direct: Direct.fromJson(json['direct']),
    );
  }
}

class Total {
  final Proxy proxy;
  final Direct direct;

  Total({required this.proxy, required this.direct});

  factory Total.fromJson(Map<String, dynamic> json) {
    return Total(
      proxy: Proxy.fromJson(json['proxy']),
      direct: Direct.fromJson(json['direct']),
    );
  }
}

class Proxy {
  final int upload;
  final int download;

  Proxy({required this.upload, required this.download});

  factory Proxy.fromJson(Map<String, dynamic> json) {
    return Proxy(
      upload: json['upload'],
      download: json['download'],
    );
  }
}

class Direct {
  final int upload;
  final int download;

  Direct({required this.upload, required this.download});

  factory Direct.fromJson(Map<String, dynamic> json) {
    return Direct(
      upload: json['upload'],
      download: json['download'],
    );
  }
}

class TrafficData {
  final Speed speed;
  final Total total;

  TrafficData({required this.speed, required this.total});

  factory TrafficData.fromJson(Map<String, dynamic> json) {
    return TrafficData(
      speed: Speed.fromJson(json['speed']),
      total: Total.fromJson(json['total']),
    );
  }
}

class RuntimeStatus {
  final String addr;
  final String name;
  final bool isStarted;

  RuntimeStatus(
      {required this.addr, required this.name, required this.isStarted});

  factory RuntimeStatus.fromJson(Map<String, dynamic> json) {
    return RuntimeStatus(
      addr: json['addr'] is String ? json['addr'] : '',
      name: json['name'] is String ? json['name'] : '',
      isStarted: json['isStarted'] is bool ? json['isStarted'] : false,
    );
  }
}

class Setting {
  final ProxyMode mode;
  final bool autoLaunch;
  final bool autoConnect;
  final String defaultInterface;
  final int localServerPort;
  final bool allowLan;
  final bool? blockQuic;
  final bool? shouldFindProcess;
  final bool? fakeIp;
  final bool? disableDnsCache;
  final bool hijackDns;
  final bool autoModeEnabled;
  final String autoModeType;
  final String autoModeUrl;
  final bool? sensitiveInfoMode;
  final List<String> bypassCidrs;
  final bool sendAppIdentity;
  final String appIdentitySecret;

  /// Shared-computer prompt-for-credentials mode mirrored into core config.json
  /// (`'off'`, `'login'`, or `'always'`). Mirrored here so the Go core's
  /// `AutoStartOnBoot` and the Windows `LuxCoreService` can honour it.
  final String promptCredsOnLogin;

  const Setting({
    this.mode = ProxyMode.mixed,
    this.autoLaunch = false,
    this.autoConnect = true,
    this.defaultInterface = '',
    this.localServerPort = 1090,
    this.allowLan = false,
    this.blockQuic,
    this.shouldFindProcess,
    this.fakeIp,
    this.disableDnsCache,
    this.hijackDns = false,
    this.autoModeEnabled = false,
    this.autoModeType = 'fallback',
    this.autoModeUrl = 'https://google.com',
    this.sensitiveInfoMode,
    this.bypassCidrs = const [],
    this.sendAppIdentity = true,
    this.appIdentitySecret = '',
    this.promptCredsOnLogin = 'off',
  });

  Setting.fromJson(Map<String, dynamic> json)
      : mode = _parseMode(json['mode'] as String? ?? 'mixed'),
        autoLaunch = json['autoLaunch'] as bool? ?? false,
        autoConnect = json['autoConnect'] as bool? ?? true,
        defaultInterface = json['defaultInterface'] as String? ?? '',
        localServerPort = (json['localServer'] as Map?)?['port'] as int? ?? 1090,
        allowLan = (json['localServer'] as Map?)?['allowLan'] as bool? ?? false,
        blockQuic = json['blockQuic'] as bool?,
        shouldFindProcess = json['shouldFindProcess'] as bool?,
        fakeIp = (json['dns'] as Map?)?['fakeIp'] as bool?,
        disableDnsCache = (json['dns'] as Map?)?['disableCache'] as bool?,
        hijackDns = (json['hijackDns'] as Map?)?['enabled'] as bool? ?? false,
        autoModeEnabled = (json['autoMode'] as Map?)?['enabled'] as bool? ?? false,
        autoModeType = (json['autoMode'] as Map?)?['type'] as String? ?? 'fallback',
        autoModeUrl = (json['autoMode'] as Map?)?['url'] as String? ?? 'https://google.com',
        sensitiveInfoMode = json['sensitiveInfoMode'] as bool?,
        bypassCidrs = (json['bypassCidrs'] as List?)
                ?.map((e) => e.toString().trim())
                .where((s) => s.isNotEmpty)
                .toList() ??
            const [],
        sendAppIdentity = json['sendAppIdentity'] as bool? ?? true,
        appIdentitySecret = json['appIdentitySecret'] as String? ?? '',
        promptCredsOnLogin =
            normalizePromptCredsOnLoginMode(json['promptCredsOnLogin'] as String?);

  Map<String, dynamic> toJson() => {
        'mode': mode == ProxyMode.tun ? 'tun' : mode == ProxyMode.system ? 'system' : 'mixed',
        'autoLaunch': autoLaunch,
        'autoConnect': autoConnect,
        'defaultInterface': defaultInterface,
        'localServer': {'port': localServerPort, 'allowLan': allowLan},
        if (blockQuic != null) 'blockQuic': blockQuic,
        if (shouldFindProcess != null) 'shouldFindProcess': shouldFindProcess,
        if (fakeIp != null || disableDnsCache != null)
          'dns': {
            if (fakeIp != null) 'fakeIp': fakeIp,
            if (disableDnsCache != null) 'disableCache': disableDnsCache,
          },
        'hijackDns': {'enabled': hijackDns},
        'autoMode': {
          'enabled': autoModeEnabled,
          'type': autoModeType,
          'url': autoModeUrl,
        },
        if (sensitiveInfoMode != null) 'sensitiveInfoMode': sensitiveInfoMode,
        'bypassCidrs': bypassCidrs,
        'sendAppIdentity': sendAppIdentity,
        'appIdentitySecret': appIdentitySecret,
        'promptCredsOnLogin': normalizePromptCredsOnLoginMode(promptCredsOnLogin),
      };

  Setting copyWith({
    ProxyMode? mode,
    bool? autoLaunch,
    bool? autoConnect,
    String? defaultInterface,
    int? localServerPort,
    bool? allowLan,
    bool? blockQuic,
    bool? shouldFindProcess,
    bool? fakeIp,
    bool? disableDnsCache,
    bool? hijackDns,
    bool? autoModeEnabled,
    String? autoModeType,
    String? autoModeUrl,
    bool? sensitiveInfoMode,
    List<String>? bypassCidrs,
    bool? sendAppIdentity,
    String? appIdentitySecret,
    String? promptCredsOnLogin,
  }) =>
      Setting(
        mode: mode ?? this.mode,
        autoLaunch: autoLaunch ?? this.autoLaunch,
        autoConnect: autoConnect ?? this.autoConnect,
        defaultInterface: defaultInterface ?? this.defaultInterface,
        localServerPort: localServerPort ?? this.localServerPort,
        allowLan: allowLan ?? this.allowLan,
        blockQuic: blockQuic ?? this.blockQuic,
        shouldFindProcess: shouldFindProcess ?? this.shouldFindProcess,
        fakeIp: fakeIp ?? this.fakeIp,
        disableDnsCache: disableDnsCache ?? this.disableDnsCache,
        hijackDns: hijackDns ?? this.hijackDns,
        autoModeEnabled: autoModeEnabled ?? this.autoModeEnabled,
        autoModeType: autoModeType ?? this.autoModeType,
        autoModeUrl: autoModeUrl ?? this.autoModeUrl,
        sensitiveInfoMode: sensitiveInfoMode ?? this.sensitiveInfoMode,
        bypassCidrs: bypassCidrs ?? this.bypassCidrs,
        sendAppIdentity: sendAppIdentity ?? this.sendAppIdentity,
        appIdentitySecret: appIdentitySecret ?? this.appIdentitySecret,
        promptCredsOnLogin: promptCredsOnLogin == null
            ? this.promptCredsOnLogin
            : normalizePromptCredsOnLoginMode(promptCredsOnLogin),
      );

  static ProxyMode _parseMode(String s) {
    if (s == 'tun') return ProxyMode.tun;
    if (s == 'system') return ProxyMode.system;
    return ProxyMode.mixed;
  }
}


/// One valid PAC script URL discovered during auto-detection.
/// [isDynamic] is true when the host is a DNS hostname (e.g. `http://wpad/wpad.dat`)
/// that resolves dynamically across a multi-site fleet, rather than a static IP
/// (e.g. `http://10.60.0.1:80/wpad.dat`).
class DetectedPacOption {
  final String url;
  final String source;
  final bool isDynamic;

  const DetectedPacOption({
    required this.url,
    this.source = '',
    this.isDynamic = false,
  });

  static bool isIpHostUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return false;
    final h = uri.host;
    return RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(h) || h.contains(':');
  }

  factory DetectedPacOption.fromJson(Map<String, dynamic> json) {
    final url = (json['url'] as String? ?? '').trim();
    return DetectedPacOption(
      url: url,
      source: (json['source'] as String? ?? '').trim(),
      isDynamic: json['isDynamic'] as bool? ?? !isIpHostUrl(url),
    );
  }
}

/// Result from POST /proxies/detect — discovered proxy entries and/or PAC script.
class DetectProxyResult {
  final String pacUrl;
  final List<DetectedPacOption> pacUrls;
  final int pacRuleCount;
  final String source;
  final List<DetectedProxy> proxies;
  final String message;

  const DetectProxyResult({
    required this.pacUrl,
    this.pacUrls = const [],
    this.pacRuleCount = 0,
    this.source = '',
    required this.proxies,
    required this.message,
  });

  bool get hasPac => pacUrl.trim().isNotEmpty || pacUrls.isNotEmpty;

  /// Effective list of discovered PAC URLs, always falling back to [pacUrl]
  /// when communicating with an older core that only returns a single `pacUrl`.
  List<DetectedPacOption> get effectivePacUrls {
    if (pacUrls.isNotEmpty) return pacUrls;
    final u = pacUrl.trim();
    if (u.isEmpty) return const [];
    return [
      DetectedPacOption(
        url: u,
        source: source,
        isDynamic: !DetectedPacOption.isIpHostUrl(u),
      ),
    ];
  }

  factory DetectProxyResult.fromJson(Map<String, dynamic> json) {
    final pacUrl = (json['pacUrl'] as String? ?? '').trim();
    final source = (json['source'] as String? ?? '').trim();
    final parsedPacUrls = ((json['pacUrls'] as List?) ?? [])
        .map((e) => DetectedPacOption.fromJson(e as Map<String, dynamic>))
        .where((e) => e.url.isNotEmpty)
        .toList();
    return DetectProxyResult(
      pacUrl: pacUrl.isNotEmpty
          ? pacUrl
          : (parsedPacUrls.isNotEmpty ? parsedPacUrls.first.url : ''),
      pacUrls: parsedPacUrls,
      pacRuleCount: (json['pacRuleCount'] as num?)?.toInt() ?? 0,
      source: source,
      proxies: ((json['proxies'] as List?) ?? [])
          .map((e) => DetectedProxy.fromJson(e as Map<String, dynamic>))
          .toList(),
      message: json['message'] as String? ?? '',
    );
  }
}

class DetectedProxy {
  final String host;
  final String port;
  final String type; // 'http' or 'socks5'
  final String pacUrl;
  final bool pacOnly;

  const DetectedProxy({
    required this.host,
    required this.port,
    this.type = 'http',
    required this.pacUrl,
    this.pacOnly = false,
  });

  bool get isPacOnly => pacOnly || host.trim().isEmpty;

  factory DetectedProxy.fromJson(Map<String, dynamic> json) {
    final host = (json['host'] as String? ?? '').trim();
    final pacOnly = json['pacOnly'] as bool? ?? host.isEmpty;
    final rawType = (json['type'] as String? ?? 'http').trim().toLowerCase();
    final type = (rawType == 'socks5' || rawType == 'socks') ? 'socks5' : 'http';
    return DetectedProxy(
      host: host,
      port: (json['port'] as String? ?? (pacOnly ? '' : '8080')).trim(),
      type: type,
      pacUrl: (json['pacUrl'] as String? ?? '').trim(),
      pacOnly: pacOnly,
    );
  }

  String get displayName {
    if (isPacOnly) {
      if (pacUrl.isNotEmpty) {
        final uri = Uri.tryParse(pacUrl);
        if (uri != null && uri.host.isNotEmpty) {
          return 'PAC (${uri.host})';
        }
        return pacUrl;
      }
      return 'PAC';
    }
    return port.isNotEmpty ? '$host:$port' : host;
  }
}


/// A pending "trust this proxy's certificate?" question raised on connect.
class CertPromptRequest {
  final String proxyId;
  final String proxyName;
  final String server;
  final int port;
  final String username;
  final String password;
  final CertCheckResult cert;

  const CertPromptRequest({
    required this.proxyId,
    required this.proxyName,
    required this.server,
    required this.port,
    required this.username,
    required this.password,
    required this.cert,
  });
}

/// Result from POST /proxies/check-cert — reports whether SSL interception is present.
/// [intercepted] is true ONLY when an untrusted MITM CA needs a trust prompt.
/// [bumpDetected] is true whenever SSL bump is present (untrusted OR already
/// trusted in the OS root store), so [issuer] can still be used to auto-name
/// the proxy cleanly.
class CertCheckResult {
  final bool intercepted;
  final bool bumpDetected;
  final bool systemTrusted;
  final bool nodeBundleTrusted;
  final bool runtimeEnvReady;
  final List<String> missingEnvVars;
  final String runtimeTrustIssue;
  final String issuer;
  final String subject;
  final String notBefore;
  final String notAfter;
  final String sha256;
  final String pem;
  final String error;

  const CertCheckResult({
    this.intercepted = false,
    this.bumpDetected = false,
    this.systemTrusted = true,
    this.nodeBundleTrusted = true,
    this.runtimeEnvReady = true,
    this.missingEnvVars = const [],
    this.runtimeTrustIssue = '',
    this.issuer = '',
    this.subject = '',
    this.notBefore = '',
    this.notAfter = '',
    this.sha256 = '',
    this.pem = '',
    this.error = '',
  });

  bool get hasBumpCert => intercepted || bumpDetected;

  bool get needsRuntimeRepair =>
      bumpDetected && !intercepted && (!nodeBundleTrusted || !runtimeEnvReady);

  factory CertCheckResult.fromJson(Map<String, dynamic> json) {
    final intercepted = json['intercepted'] as bool? ?? false;
    final rawMissing = json['missingEnvVars'] as List? ?? const [];
    return CertCheckResult(
      intercepted: intercepted,
      bumpDetected: json['bumpDetected'] as bool? ?? false,
      systemTrusted: json['systemTrusted'] as bool? ?? !intercepted,
      nodeBundleTrusted: json['nodeBundleTrusted'] as bool? ?? true,
      runtimeEnvReady: json['runtimeEnvReady'] as bool? ?? true,
      missingEnvVars: rawMissing.map((e) => e.toString()).toList(),
      runtimeTrustIssue: json['runtimeTrustIssue'] as String? ?? '',
      issuer: json['issuer'] as String? ?? '',
      subject: json['subject'] as String? ?? '',
      notBefore: json['notBefore'] as String? ?? '',
      notAfter: json['notAfter'] as String? ?? '',
      sha256: json['sha256'] as String? ?? '',
      pem: json['pem'] as String? ?? '',
      error: json['error'] as String? ?? '',
    );
  }
}

/// Snapshot of Lux's opt-in local HTTPS Inspection (MITM) engine from GET /mitm/status.
class MitmStatus {
  final bool enabled;
  final bool active;
  final String scope; // 'targeted' | 'broad'
  final bool autoSplice;
  final bool protectRejectRules;
  final bool redactUrlQuery;
  final List<String> bypassDomains;
  final bool caExists;
  final bool caTrusted;
  final String caSubject;
  final String caFingerprint;
  final String caNotAfter;
  final List<String> targetedHosts;
  final List<String> protectedRejectHosts;
  final bool hasUnanchoredRules;
  final int activeAutoSpliceCount;

  const MitmStatus({
    this.enabled = false,
    this.active = false,
    this.scope = 'targeted',
    this.autoSplice = true,
    this.protectRejectRules = true,
    this.redactUrlQuery = true,
    this.bypassDomains = const [],
    this.caExists = false,
    this.caTrusted = false,
    this.caSubject = '',
    this.caFingerprint = '',
    this.caNotAfter = '',
    this.targetedHosts = const [],
    this.protectedRejectHosts = const [],
    this.hasUnanchoredRules = false,
    this.activeAutoSpliceCount = 0,
  });

  factory MitmStatus.fromJson(Map<String, dynamic> json) => MitmStatus(
        enabled: json['enabled'] as bool? ?? false,
        active: json['active'] as bool? ?? false,
        scope: (json['scope'] as String?) == 'broad' ? 'broad' : 'targeted',
        autoSplice: json['autoSplice'] as bool? ?? true,
        protectRejectRules: json['protectRejectRules'] as bool? ?? true,
        redactUrlQuery: json['redactUrlQuery'] as bool? ?? true,
        bypassDomains: ((json['bypassDomains'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        caExists: json['caExists'] as bool? ?? false,
        caTrusted: json['caTrusted'] as bool? ?? false,
        caSubject: json['caSubject'] as String? ?? '',
        caFingerprint: json['caFingerprint'] as String? ?? '',
        caNotAfter: json['caNotAfter'] as String? ?? '',
        targetedHosts: ((json['targetedHosts'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        protectedRejectHosts:
            ((json['protectedRejectHosts'] as List?) ?? const [])
                .map((e) => e.toString())
                .toList(),
        hasUnanchoredRules: json['hasUnanchoredRules'] as bool? ?? false,
        activeAutoSpliceCount:
            (json['activeAutoSpliceCount'] as num?)?.toInt() ?? 0,
      );
}

class MitmActiveAutoSplice {
  final String host;
  final String sni;
  final String process;
  final int fails;
  final int spliceHits;
  final int ttlRemainingSeconds;
  final String lastError;
  final String activatedAt;
  final String expiresAt;

  const MitmActiveAutoSplice({
    required this.host,
    this.sni = '',
    this.process = '',
    this.fails = 0,
    this.spliceHits = 0,
    this.ttlRemainingSeconds = 0,
    this.lastError = '',
    this.activatedAt = '',
    this.expiresAt = '',
  });

  factory MitmActiveAutoSplice.fromJson(Map<String, dynamic> json) =>
      MitmActiveAutoSplice(
        host: json['host'] as String? ?? '',
        sni: json['sni'] as String? ?? '',
        process: json['process'] as String? ?? '',
        fails: (json['fails'] as num?)?.toInt() ?? 0,
        spliceHits: (json['spliceHits'] as num?)?.toInt() ?? 0,
        ttlRemainingSeconds:
            (json['ttlRemainingSeconds'] as num?)?.toInt() ?? 0,
        lastError: json['lastError'] as String? ?? '',
        activatedAt: json['activatedAt'] as String? ?? '',
        expiresAt: json['expiresAt'] as String? ?? '',
      );
}

class MitmTelemetry {
  final bool enabled;
  final int threshold;
  final int windowSeconds;
  final int ttlSeconds;
  final int protectedCount;
  final List<MitmActiveAutoSplice> activeAutoSplices;

  const MitmTelemetry({
    this.enabled = true,
    this.threshold = 2,
    this.windowSeconds = 60,
    this.ttlSeconds = 7200,
    this.protectedCount = 0,
    this.activeAutoSplices = const [],
  });

  factory MitmTelemetry.fromJson(Map<String, dynamic> json) => MitmTelemetry(
        enabled: json['enabled'] as bool? ?? true,
        threshold: (json['threshold'] as num?)?.toInt() ?? 2,
        windowSeconds: (json['windowSeconds'] as num?)?.toInt() ?? 60,
        ttlSeconds: (json['ttlSeconds'] as num?)?.toInt() ?? 7200,
        protectedCount: (json['protectedCount'] as num?)?.toInt() ?? 0,
        activeAutoSplices: ((json['activeAutoSplices'] as List?) ?? const [])
            .map((e) =>
                MitmActiveAutoSplice.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}
