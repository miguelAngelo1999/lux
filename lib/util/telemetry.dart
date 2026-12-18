/// Anonymous usage reporting, Basic ("ops") by default unless the user opts out.
///
/// Three levels, stored in lux_prefs.json:
///
///   off   nothing is sent, and no device id is generated
///   ops   app health, crashes, connection lifecycle, mode/proxy switches,
///         core incidents, and update outcomes — never any websites or domains
///   full  everything in ops, plus deduplicated registered domains (e.g.
///         "github.com:443 -> DIRECT") to help diagnose routing issues
///
/// Events are buffered and flushed periodically rather than sent per event, so a
/// slow or unreachable endpoint never blocks the app. Flushes route through
/// Lux's local HTTP proxy first (for corporate networks where direct internet
/// access is blocked) and fall back to DIRECT automatically.
///
/// The device id is a random UUID with no link to any account or identity. It
/// exists so a user can quote it when reporting a problem.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'app_log.dart';

/// Endpoint receiving batches. Empty disables sending entirely, which is the
/// default for a build that has not been configured.
const _telemetryUrl =
    'https://script.google.com/macros/s/AKfycbwWUZPchIiZgKExLuPOS9LVucUrMSa_PDq2TNpe-FtGpSy4oJz7hWZUTWizxJQVx0C3nQ/exec';

const _flushIntervalSec = 60;
const _maxBuffer = 40;

/// Cap on retained events. Without this a long offline period would grow the
/// buffer without bound.
const _hardCap = 300;

/// Maximum unique domain aggregations emitted per flush in `full` mode so heavy
/// browsing produces crisp summaries rather than flooding the Sheet.
const _maxConnEntriesPerFlush = 30;

/// Deduplication window for identical crash signatures and domain rollups.
const _crashDedupeWindow = Duration(minutes: 5);
const _connDedupeWindow = Duration(minutes: 10);

/// Routine blackbox entries that are high-volume and already covered by
/// Flutter's own `connect`/`disconnect` telemetry events.
const _routineBlackboxTypes = {
  'manager-started',
  'manager-stopped',
};

enum TelemetryLevel { off, ops, full }

TelemetryLevel telemetryLevelFromString(String? s) {
  switch (s) {
    case 'off':
      return TelemetryLevel.off;
    case 'full':
      return TelemetryLevel.full;
    case 'ops':
    default:
      // Default to Basic (ops & errors — never websites or domains).
      // Users who explicitly choose "off" are always respected.
      return TelemetryLevel.ops;
  }
}

String telemetryLevelToString(TelemetryLevel l) {
  switch (l) {
    case TelemetryLevel.ops:
      return 'ops';
    case TelemetryLevel.full:
      return 'full';
    case TelemetryLevel.off:
      return 'off';
  }
}

String telemetryLevelLabel(TelemetryLevel l) {
  switch (l) {
    case TelemetryLevel.off:
      return 'Off';
    case TelemetryLevel.ops:
      return 'Basic (Ops & Errors)';
    case TelemetryLevel.full:
      return 'Full (incl. Domains)';
  }
}

String telemetryLevelDescription(TelemetryLevel l) {
  switch (l) {
    case TelemetryLevel.off:
      return 'Nothing is sent. No device id, no events.';
    case TelemetryLevel.ops:
      return 'App health, crashes, connection lifecycle, mode switches, and core incidents — never any websites or domains.';
    case TelemetryLevel.full:
      return 'Everything in Basic, plus deduplicated registered domains (e.g. github.com) and routing outcomes to diagnose rule issues.';
  }
}

/// Live in-memory telemetry delivery metrics shown in Settings → Privacy.
@immutable
class TelemetryStats {
  final int sentCount;
  final int failedCount;
  final int bufferedCount;
  final DateTime? lastFlushAt;
  final int? lastStatusCode;
  final String? lastRoute;
  final String? lastError;

  const TelemetryStats({
    this.sentCount = 0,
    this.failedCount = 0,
    this.bufferedCount = 0,
    this.lastFlushAt,
    this.lastStatusCode,
    this.lastRoute,
    this.lastError,
  });

  TelemetryStats copyWith({
    int? sentCount,
    int? failedCount,
    int? bufferedCount,
    DateTime? lastFlushAt,
    int? lastStatusCode,
    String? lastRoute,
    String? lastError,
    bool clearLastError = false,
  }) {
    return TelemetryStats(
      sentCount: sentCount ?? this.sentCount,
      failedCount: failedCount ?? this.failedCount,
      bufferedCount: bufferedCount ?? this.bufferedCount,
      lastFlushAt: lastFlushAt ?? this.lastFlushAt,
      lastStatusCode: lastStatusCode ?? this.lastStatusCode,
      lastRoute: lastRoute ?? this.lastRoute,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }
}

final ValueNotifier<TelemetryStats> telemetryStatsNotifier =
    ValueNotifier<TelemetryStats>(const TelemetryStats());

/// Result of a single batch HTTP delivery attempt.
typedef TelemetryPostResult = ({
  bool ok,
  int? statusCode,
  String route,
  String? error,
});

/// Optional test hook to intercept HTTP POST delivery without hitting the web.
@visibleForTesting
Future<TelemetryPostResult> Function(String payload)? telemetryPostOverride;

class _ConnAgg {
  final String dest;
  final String rule;
  final String outcome;
  int hits;
  int? lastMs;
  DateTime firstSeen;

  _ConnAgg({
    required this.dest,
    required this.rule,
    required this.outcome,
    required this.hits,
    required this.firstSeen,
    this.lastMs,
  });
}

TelemetryLevel _level = TelemetryLevel.off;
String _uuid = '';
String _version = '';
String _osVersion = '';
int _proxyPort = 1090;
bool _initialised = false;
bool _flushing = false;
Future<TelemetryPostResult>? _activeFlushFuture;
int _consecutiveFailures = 0;
Timer? _flushTimer;
Timer? _retryTimer;

final _buffer = <Map<String, dynamic>>[];
final _crashSeen = <String, DateTime>{};
final _connAggs = <String, _ConnAgg>{};
final _connReportedAt = <String, DateTime>{};
final _diagLogSeen = <String>{};
DateTime? _blackboxSessionWatermark;
DateTime? _diagLogSessionWatermark;
bool _diagLogWatermarkLoaded = false;
DateTime? _diagLogLastWrittenWatermark;

/// Whether an endpoint is configured. Without one the UI should say so rather
/// than implying data is being sent.
bool get telemetryConfigured => _telemetryUrl.isNotEmpty;

String get telemetryUuid => _uuid;
TelemetryLevel get telemetryLevel => _level;

/// Sync the local Lux HTTP proxy port (default 1090) used by telemetry flushes.
void setTelemetryProxyPort(int port) {
  if (port > 0 && port <= 65535) {
    _proxyPort = port;
  }
}

Future<void> _ensureMetadata() async {
  if (_version.isEmpty) {
    try {
      _version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
  }
  if (_osVersion.isEmpty) {
    _osVersion = '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';
  }
}

void _publishBufferedCount() {
  final cur = telemetryStatsNotifier.value;
  final total = _buffer.length + _connAggs.length;
  if (cur.bufferedCount != total) {
    telemetryStatsNotifier.value = cur.copyWith(bufferedCount: total);
  }
}

Future<void> initTelemetry({
  required String uuid,
  required TelemetryLevel level,
  String? versionOverride,
  String? osVersionOverride,
}) async {
  _uuid = uuid;
  _level = level;
  if (versionOverride != null) _version = versionOverride;
  if (osVersionOverride != null) _osVersion = osVersionOverride;

  if (_level == TelemetryLevel.off || !telemetryConfigured) {
    _initialised = false;
    _flushTimer?.cancel();
    return;
  }

  await _ensureMetadata();
  _initialised = true;
  _startTimer();
}

void _startTimer() {
  _flushTimer?.cancel();
  _flushTimer = Timer.periodic(
    const Duration(seconds: _flushIntervalSec),
    (_) => _flush(),
  );
}

/// Change the level at runtime.
///
/// Switching to `off` drops anything buffered (including domain aggregations),
/// so disabling reporting cannot leak events recorded while it was on.
/// Switching from `off` to `ops` or `full` populates version/OS/UUID metadata
/// immediately so batches never carry blank headers until the next restart.
Future<void> setTelemetryLevel(
  TelemetryLevel level, {
  String? uuid,
}) async {
  final prev = _level;
  _level = level;
  if (uuid != null && uuid.isNotEmpty) {
    _uuid = uuid;
  }

  if (level == TelemetryLevel.off) {
    _buffer.clear();
    _connAggs.clear();
    _connReportedAt.clear();
    _diagLogSeen.clear();
    _flushTimer?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;
    _initialised = false;
    _publishBufferedCount();
    return;
  }

  if (level != TelemetryLevel.full) {
    _connAggs.clear();
    _connReportedAt.clear();
  }

  if (telemetryConfigured) {
    await _ensureMetadata();
    if (!_initialised) {
      _initialised = true;
      _startTimer();
    }
    if (prev != level) {
      telemetryOp(
        'telemetry-level',
        'changed ${telemetryLevelToString(prev)} -> ${telemetryLevelToString(level)}',
      );
    }
  }
  _publishBufferedCount();
}

/// Record an operational event. Sent at both `ops` and `full`.
void telemetryOp(String category, String message,
    {Map<String, dynamic>? extra}) {
  if (_level == TelemetryLevel.off) return;
  _enqueue(event: 'op', cat: category, msg: message, extra: extra);
}

/// Record a deduplicated routing decision. Sent only at `full`, and only after
/// the destination has been reduced to a registered domain (or masked public IP)
/// and private proxy names have been stripped.
void telemetryConn(String destination, String rule, String proxy,
    {int? resultMs}) {
  if (_level != TelemetryLevel.full || !_initialised) return;
  final sanitized = _sanitizeDest(destination);
  if (sanitized == null) return;
  final safeRule = _sanitizeRule(rule);
  final outcome = _sanitizeOutcome(proxy);
  final key = '$sanitized|$safeRule|$outcome';

  final now = DateTime.now();
  final lastSent = _connReportedAt[key];
  if (lastSent != null && now.difference(lastSent) < _connDedupeWindow) {
    return;
  }

  final existing = _connAggs[key];
  if (existing != null) {
    existing.hits++;
    if (resultMs != null) existing.lastMs = resultMs;
  } else if (_connAggs.length < _maxConnEntriesPerFlush * 3) {
    _connAggs[key] = _ConnAgg(
      dest: sanitized,
      rule: safeRule,
      outcome: outcome,
      hits: 1,
      firstSeen: now,
      lastMs: resultMs,
    );
  }
  _publishBufferedCount();
}

/// Report an error/incident. Always sent (at any level except `off`) so crashes
/// and broken states are visible even at Basic telemetry.
void telemetryError(String category, String message,
    {Map<String, dynamic>? extra}) {
  if (_level == TelemetryLevel.off) return;
  _enqueue(event: 'error', cat: category, msg: message, extra: extra);
  // Flush immediately — errors should not sit in a buffer for 60s.
  unawaited(_flush());
}

/// Report an uncaught Dart/Flutter exception with deduplication so render or
/// stream error loops cannot spam the telemetry Sheet.
void telemetryCrash(String source, Object error, StackTrace? stack) {
  if (_level == TelemetryLevel.off || !_initialised) return;

  final frames = _compactStack(stack);
  final firstFrame = frames.isNotEmpty ? frames.first : '';
  final sig = '$source|${error.runtimeType}|$firstFrame';
  final now = DateTime.now();
  final prev = _crashSeen[sig];
  if (prev != null && now.difference(prev) < _crashDedupeWindow) {
    return;
  }
  _crashSeen[sig] = now;
  if (_crashSeen.length > 64) {
    _crashSeen.removeWhere((_, t) => now.difference(t) >= _crashDedupeWindow);
  }

  telemetryError(
    source,
    '${error.runtimeType}: $error',
    extra: frames.isEmpty ? null : {'stack': frames.join(' | ')},
  );
}

/// Forward a blackbox event to telemetry.
void telemetryBlackboxEvent(String type, String message,
    {Map<String, dynamic>? data, String? timestamp}) {
  if (_level == TelemetryLevel.off) return;
  _enqueue(
    event: 'blackbox',
    cat: type,
    msg: message,
    extra: data,
    timestamp: timestamp,
  );
}

/// Scan `<homeDir>/blackbox.json` for new incident entries since the stored
/// watermark and enqueue them via [telemetryBlackboxEvent].
///
/// On the very first run (no watermark persisted yet), if [initialLookback] is
/// [Duration.zero] (default), sets the watermark to the latest timestamp without
/// replaying historical incidents. When [initialLookback] > 0 (e.g. runtime opt-in
/// right after hitting a bug), forwards recent incidents within that window.
Future<int> forwardBlackboxIncidents(
  String homeDir, {
  required Future<String?> Function() readWatermark,
  required Future<void> Function(String) writeWatermark,
  Duration initialLookback = Duration.zero,
}) async {
  if (_level == TelemetryLevel.off || !_initialised || homeDir.isEmpty) {
    return 0;
  }

  try {
    final file = File('$homeDir${Platform.pathSeparator}blackbox.json');
    if (!await file.exists()) return 0;
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) return 0;
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.isEmpty) return 0;

    DateTime? latestTime;
    String? latestRawTime;
    for (final item in decoded) {
      if (item is! Map) continue;
      final tStr = item['time']?.toString();
      if (tStr == null || tStr.isEmpty) continue;
      final parsed = DateTime.tryParse(tStr);
      if (parsed != null &&
          (latestTime == null || parsed.isAfter(latestTime))) {
        latestTime = parsed;
        latestRawTime = tStr;
      }
    }

    final storedWatermarkStr = await readWatermark();
    DateTime? watermark;
    if (storedWatermarkStr == null || storedWatermarkStr.isEmpty) {
      if (_blackboxSessionWatermark != null) {
        // Persisted watermark lost mid-session: continue from memory.
        watermark = _blackboxSessionWatermark!;
      } else if (initialLookback <= Duration.zero) {
        // Seed watermark without replaying months of past blackbox history.
        await writeWatermark(
          latestRawTime ?? DateTime.now().toUtc().toIso8601String(),
        );
        _blackboxSessionWatermark = latestTime ?? DateTime.now().toUtc();
        return 0;
      } else {
        watermark = DateTime.now().toUtc().subtract(initialLookback);
      }
    } else {
      watermark = DateTime.tryParse(storedWatermarkStr);
      if (watermark == null) {
        await writeWatermark(
          latestRawTime ?? DateTime.now().toUtc().toIso8601String(),
        );
        _blackboxSessionWatermark = latestTime ?? DateTime.now().toUtc();
        return 0;
      }
    }
    // Never go back before what this session already forwarded, even if the
    // persisted watermark was lost (prefs write failed / raced). Without this a
    // device resent every incident in the 6h lookback on each 2-minute scan
    // (~180 copies per incident in the Sheet).
    final sessionWm = _blackboxSessionWatermark;
    if (sessionWm != null && sessionWm.isAfter(watermark)) {
      watermark = sessionWm;
    }

    final incidents = <Map<String, dynamic>>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      final type = item['type']?.toString() ?? '';
      if (type.isEmpty || _routineBlackboxTypes.contains(type)) continue;
      final tStr = item['time']?.toString() ?? '';
      final parsed = DateTime.tryParse(tStr);
      if (parsed == null || !parsed.isAfter(watermark)) continue;
      incidents.add({
        'time': parsed.toUtc().toIso8601String(),
        'type': type,
        'message': item['message']?.toString() ?? '',
      });
    }

    if (latestRawTime != null &&
        latestTime != null &&
        latestTime.isAfter(watermark)) {
      await writeWatermark(latestRawTime);
    } else if (storedWatermarkStr == null || storedWatermarkStr.isEmpty) {
      await writeWatermark(
        latestRawTime ?? DateTime.now().toUtc().toIso8601String(),
      );
    }
    if (latestTime != null &&
        (_blackboxSessionWatermark == null ||
            latestTime.isAfter(_blackboxSessionWatermark!))) {
      _blackboxSessionWatermark = latestTime;
    }

    if (incidents.isEmpty) return 0;

    // Cap to the 25 most recent incidents so a burst never floods a single batch.
    final toSend = incidents.length > 25
        ? incidents.sublist(incidents.length - 25)
        : incidents;
    for (final inc in toSend) {
      telemetryBlackboxEvent(
        inc['type'] as String,
        inc['message'] as String,
        timestamp: inc['time'] as String,
      );
    }
    unawaited(_flush());
    return toSend.length;
  } catch (e) {
    appLog('TELEM', 'blackbox scan skipped: $e');
    return 0;
  }
}

/// Tail `flutter_app.log` and `logs/core.log` for recent error/warning lines
/// (e.g. watchdog restarts, core connection refusals, PAC timeouts, 403/407)
/// and enqueue deduplicated, redacted diagnostic events so bugs reported right
/// after enabling telemetry are immediately visible.
Future<int> forwardRecentDiagnosticLogs(
  String homeDir, {
  Duration lookback = const Duration(minutes: 45),
  int maxLines = 15,
}) async {
  if (_level == TelemetryLevel.off || !_initialised || homeDir.isEmpty) {
    return 0;
  }

  final sep = Platform.pathSeparator;
  final cutoff = DateTime.now().toUtc().subtract(lookback);
  final watermarkFile = File('$homeDir$sep.telemetry_diag_watermark');
  if (!_diagLogWatermarkLoaded) {
    _diagLogWatermarkLoaded = true;
    try {
      if (await watermarkFile.exists()) {
        final raw = (await watermarkFile.readAsString()).trim();
        final parsed = DateTime.tryParse(raw);
        if (parsed != null) {
          _diagLogSessionWatermark = parsed.toUtc();
          _diagLogLastWrittenWatermark = _diagLogSessionWatermark;
        }
      }
    } catch (_) {}
  }
  final candidates = <(String cat, String path, bool isCoreJson)>[
    ('app-log', '$homeDir${sep}logs${sep}flutter_app.log', false),
    ('app-log', '$homeDir${sep}flutter_app.log', false),
    ('core-log', '$homeDir${sep}logs${sep}core.log', true),
  ];

  final collected = <({String cat, String ts, DateTime dt, String msg})>[];

  for (final entry in candidates) {
    final file = File(entry.$2);
    if (!await file.exists()) continue;
    try {
      final len = await file.length();
      if (len <= 0) continue;
      // Read at most the trailing 64 KiB so huge logs never allocate much RAM.
      final start = len > 65536 ? len - 65536 : 0;
      final raf = await file.open();
      List<int> bytes;
      try {
        await raf.setPosition(start);
        bytes = await raf.read(len - start);
      } finally {
        await raf.close();
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = text.split('\n');
      DateTime? lastAppLogTs;
      bool lastAppLogSkipBlock = false;
      for (final rawLine in lines) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;

        String? tsIso;
        String? msg;
        if (entry.$3) {
          // core.log is JSON-lines: {"level":"warning","msg":"...","time":"..."}
          if (!line.startsWith('{')) continue;
          try {
            final obj = jsonDecode(line);
            if (obj is! Map) continue;
            final lvl = (obj['level'] ?? '').toString().toLowerCase();
            final m = (obj['msg'] ?? '').toString();
            // Intentional user REJECT rules (ad/tracker blocks), routine remote
            // TCP resets/aborts, transient per-connection dial/DNS warnings, and
            // corporate proxy 403 policy blocks are high-volume normal traffic,
            // not core bugs — skip them from telemetry so real incidents stand out.
            if (m.contains('[RULE_REJECT]') ||
                m.contains('fail to input:') ||
                m.contains('fail to output:') ||
                m.contains('relay ended:') ||
                m.contains('[DIAL_FAIL]') ||
                m.contains('[PROXY_DENIED] [HTTP 403]') ||
                m.contains('fail to handle dns message')) {
              continue;
            }
            final isDiag = lvl == 'error' ||
                lvl == 'fatal' ||
                lvl == 'panic' ||
                (lvl == 'warning' &&
                    (m.contains('[pac') ||
                        m.contains('PAC') ||
                        m.contains('WFP') ||
                        m.contains('407') ||
                        m.contains('PROXY_RESET') ||
                        m.contains('wintun') ||
                        m.contains('utun') ||
                        m.contains('cert') ||
                        m.contains('elevation')));
            if (!isDiag || m.isEmpty) continue;
            final parsed = DateTime.tryParse((obj['time'] ?? '').toString());
            if (parsed == null) continue;
            final parsedUtc = parsed.toUtc();
            if (parsedUtc.isBefore(cutoff)) continue;
            if (_diagLogSessionWatermark != null &&
                !parsedUtc.isAfter(_diagLogSessionWatermark!)) {
              continue;
            }
            tsIso = parsedUtc.toIso8601String();
            msg = '[$lvl] $m';
          } catch (_) {
            continue;
          }
        } else {
          // flutter_app.log: "2026-11-29T15:26:20.203027 [TELEM] ..."
          // Multi-line entries (e.g. SocketException stack lines or appcast JSON
          // release notes) have no timestamp on continuation lines. Carry forward
          // the parent entry's timestamp instead of substituting DateTime.now()
          // so continuation lines never bypass cutoff or deduplication!
          final spaceIdx = line.indexOf(' ');
          final parsed = spaceIdx > 0
              ? DateTime.tryParse(line.substring(0, spaceIdx))
              : null;
          final String body;
          if (parsed != null) {
            lastAppLogTs = parsed;
            body = line.substring(spaceIdx + 1).trim();
            // Skip telemetry's own logs and appcast body dumps (release notes often
            // contain words like "DioException" or "error").
            lastAppLogSkipBlock =
                body.startsWith('[TELEM]') || body.startsWith('[UPDATE] appcast');
          } else {
            // Continuation line without timestamp: inherit parent timestamp/skip.
            if (lastAppLogTs == null || lastAppLogSkipBlock) continue;
            body = line;
          }
          if (lastAppLogSkipBlock) continue;
          final entryTs = (parsed ?? lastAppLogTs).toUtc();
          if (entryTs.isBefore(cutoff)) continue;
          if (_diagLogSessionWatermark != null &&
              !entryTs.isAfter(_diagLogSessionWatermark!)) {
            continue;
          }

          final lower = body.toLowerCase();
          // Routine offline watchdog skips are expected when Wi-Fi is off.
          if (lower.startsWith('[watchdog] offline')) continue;
          final isDiag = lower.contains('failed') ||
              lower.contains('error') ||
              lower.contains('unreachable') ||
              lower.contains('refused') ||
              lower.contains('recusou') ||
              lower.contains('dioexception') ||
              lower.contains('stopped unexpectedly') ||
              lower.contains('gave-up') ||
              lower.contains('watchdog');
          if (!isDiag) continue;
          tsIso = entryTs.toUtc().toIso8601String();
          msg = body;
        }

        final sig = '${entry.$1}|$tsIso|$msg';
        if (_diagLogSeen.contains(sig)) continue;
        _diagLogSeen.add(sig);
        if (_diagLogSeen.length > 512) {
          _diagLogSeen.remove(_diagLogSeen.first);
        }
        final dt = DateTime.parse(tsIso);
        collected.add((cat: entry.$1, ts: tsIso, dt: dt, msg: msg));
      }
    } catch (_) {}
  }

  if (collected.isEmpty) return 0;
  final toSend = collected.length > maxLines
      ? collected.sublist(collected.length - maxLines)
      : collected;
  DateTime? newestSent;
  for (final item in toSend) {
    if (newestSent == null || item.dt.isAfter(newestSent)) {
      newestSent = item.dt;
    }
    _enqueue(
      event: 'diag',
      cat: item.cat,
      msg: item.msg,
      timestamp: item.ts,
    );
  }
  if (newestSent != null &&
      (_diagLogLastWrittenWatermark == null ||
          newestSent.isAfter(_diagLogLastWrittenWatermark!))) {
    _diagLogLastWrittenWatermark = newestSent;
    try {
      await watermarkFile.writeAsString(newestSent.toUtc().toIso8601String());
    } catch (_) {}
  }
  unawaited(_flush());
  return toSend.length;
}

/// Immediately send a single test event to verify end-to-end delivery from
/// Settings → Privacy.
Future<TelemetryPostResult> sendTestTelemetry() async {
  if (!telemetryConfigured) {
    return (
      ok: false,
      statusCode: null,
      route: 'none',
      error: 'No telemetry endpoint configured',
    );
  }
  if (_level == TelemetryLevel.off) {
    return (
      ok: false,
      statusCode: null,
      route: 'none',
      error: 'Telemetry is turned off',
    );
  }
  await _ensureMetadata();
  if (!_initialised) {
    _initialised = true;
    _startTimer();
  }
  _enqueue(
    event: 'op',
    cat: 'TEST',
    msg: 'manual test from Settings (level=${telemetryLevelToString(_level)})',
  );
  return _flush(forceReturnResult: true, waitIfBusy: true);
}

/// Flush pending events immediately (e.g. before app exit or update restart).
Future<void> flushTelemetry({bool stopTimer = false}) async {
  if (stopTimer) {
    _flushTimer?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;
  }
  await _flush(waitIfBusy: true);
}

void _drainConnAggsIntoBuffer() {
  if (_connAggs.isEmpty || _level != TelemetryLevel.full) {
    _connAggs.clear();
    return;
  }
  final now = DateTime.now();
  // Prune expired dedupe keys periodically.
  _connReportedAt.removeWhere((_, t) => now.difference(t) >= _connDedupeWindow);

  // Pick top N by hit count so the most active domains surface first.
  final entries = _connAggs.entries.toList()
    ..sort((a, b) => b.value.hits.compareTo(a.value.hits));
  final take = entries.take(_maxConnEntriesPerFlush).toList();
  for (final e in take) {
    final agg = e.value;
    _connReportedAt[e.key] = now;
    _buffer.add({
      'ts': agg.firstSeen.toUtc().toIso8601String(),
      'event': 'conn',
      'cat': 'CONN',
      'msg': '${agg.dest} -> ${agg.outcome}',
      'extra': {
        'rule': agg.rule,
        'hits': agg.hits,
        if (agg.lastMs != null) 'ms': agg.lastMs,
      },
    });
  }
  _connAggs.clear();
  if (_buffer.length > _hardCap) {
    _buffer.removeRange(0, _buffer.length - _hardCap);
  }
}

void _enqueue({
  required String event,
  required String cat,
  required String msg,
  Map<String, dynamic>? extra,
  String? timestamp,
}) {
  if (!_initialised) return;
  _buffer.add({
    'ts': timestamp ?? DateTime.now().toUtc().toIso8601String(),
    'event': event,
    'cat': cat,
    'msg': _redact(msg),
    if (extra != null) 'extra': _redactExtra(extra),
  });
  if (_buffer.length > _hardCap) {
    _buffer.removeRange(0, _buffer.length - _hardCap);
  }
  _publishBufferedCount();
  if (_buffer.length >= _maxBuffer) {
    unawaited(_flush());
  }
}

void _scheduleFastRetry() {
  if (_level == TelemetryLevel.off || !_initialised) return;
  if (_retryTimer?.isActive ?? false) return;
  // Back off 10s -> 20s -> 40s so telemetry recovers promptly after a transient
  // core restart without waiting the full 60s periodic interval.
  final delaySec = _consecutiveFailures <= 1
      ? 10
      : _consecutiveFailures == 2
          ? 20
          : 40;
  _retryTimer = Timer(Duration(seconds: delaySec), () {
    _retryTimer = null;
    if (_buffer.isNotEmpty || _connAggs.isNotEmpty) {
      unawaited(_flush());
    }
  });
}

Future<TelemetryPostResult> _flush({
  bool forceReturnResult = false,
  bool waitIfBusy = false,
}) async {
  if (!telemetryConfigured) {
    return (
      ok: false,
      statusCode: null,
      route: 'none',
      error: 'Endpoint not configured',
    );
  }
  if (_flushing) {
    if (waitIfBusy && _activeFlushFuture != null) {
      try {
        await _activeFlushFuture!.timeout(const Duration(seconds: 22));
      } catch (_) {}
    }
    if (_flushing) {
      return (
        ok: false,
        statusCode: null,
        route: 'busy',
        error: 'Flush already in progress',
      );
    }
  }

  _drainConnAggsIntoBuffer();
  if (_buffer.isEmpty) {
    _publishBufferedCount();
    return (ok: true, statusCode: 200, route: 'empty', error: null);
  }

  _flushing = true;
  final batch = List<Map<String, dynamic>>.from(_buffer);
  _buffer.clear();
  _publishBufferedCount();

  Future<TelemetryPostResult> runFlush() async {
    try {
      await _ensureMetadata();
      final payload = jsonEncode({
        'uuid': _uuid,
        'version': _version,
        'os': _osVersion,
        'macos': _osVersion,
        'events': batch,
      });

      final delivery = telemetryPostOverride != null
          ? (
              result: await telemetryPostOverride!(payload),
              timedOutAfterSend: false,
            )
          : await _deliverPayload(payload);
      final result = delivery.result;

      final cur = telemetryStatsNotifier.value;
      if (result.ok) {
        _consecutiveFailures = 0;
        _retryTimer?.cancel();
        _retryTimer = null;
        telemetryStatsNotifier.value = cur.copyWith(
          sentCount: cur.sentCount + batch.length,
          bufferedCount: _buffer.length + _connAggs.length,
          lastFlushAt: DateTime.now(),
          lastStatusCode: result.statusCode,
          lastRoute: result.route,
          clearLastError: true,
        );
        appLog(
          'TELEM',
          'flushed ${batch.length} event(s) via ${result.route} (status=${result.statusCode})',
        );
        return result;
      }

      if (delivery.timedOutAfterSend) {
        // The POST body was already transmitted and Apps Script is slow to
        // return its 302 redirect (large Sheet append). Do NOT re-queue the
        // batch — retrying would append duplicate rows into the Sheet.
        telemetryStatsNotifier.value = cur.copyWith(
          sentCount: cur.sentCount + batch.length,
          bufferedCount: _buffer.length + _connAggs.length,
          lastFlushAt: DateTime.now(),
          lastRoute: '${result.route}-timeout-assumed',
          lastError: result.error,
        );
        appLog(
          'TELEM',
          'flush response timed out after POST body sent (${batch.length} event(s) via ${result.route}) — not retrying to avoid duplicate Sheet rows',
        );
        return result;
      }

      _consecutiveFailures++;
      // Always retain failed batches up to _hardCap (keeping newest events) so
      // crashes/errors recorded while lux_core or the network is offline are
      // delivered as soon as connectivity returns instead of being dropped.
      if (_level != TelemetryLevel.off) {
        _buffer.insertAll(0, batch);
        if (_buffer.length > _hardCap) {
          _buffer.removeRange(0, _buffer.length - _hardCap);
        }
        _scheduleFastRetry();
      }
      telemetryStatsNotifier.value = cur.copyWith(
        failedCount: cur.failedCount + 1,
        bufferedCount: _buffer.length + _connAggs.length,
        lastStatusCode: result.statusCode,
        lastRoute: result.route,
        lastError: result.error ?? 'HTTP ${result.statusCode}',
      );
      appLog(
        'TELEM',
        'flush failed (${batch.length} event(s), retry=$_consecutiveFailures): '
            '${result.error ?? "HTTP ${result.statusCode}"}',
      );
      return result;
    } finally {
      _flushing = false;
      _activeFlushFuture = null;
      _publishBufferedCount();
    }
  }

  final future = runFlush();
  _activeFlushFuture = future;
  return future;
}

/// Returns true if [envProxy] points to Lux's own local proxy (`127.0.0.1:$port`
/// or `localhost:$port`) so we don't try the exact same broken proxy twice.
bool _isSameLocalProxy(String envProxy, int port) {
  final upper = envProxy.trim().toUpperCase();
  return upper.contains('127.0.0.1:$port') || upper.contains('LOCALHOST:$port');
}

/// Delivers [payload] via Lux's local HTTP proxy first (so corporate networks
/// where direct internet is blocked still deliver), then falls back to any
/// distinct OS/environment proxy, and finally `DIRECT`.
Future<({TelemetryPostResult result, bool timedOutAfterSend})> _deliverPayload(
  String payload,
) async {
  final proxyAttempt = await _postOnce(
    payload,
    findProxy: (_) => 'PROXY 127.0.0.1:$_proxyPort; DIRECT',
    routeLabel: 'proxy',
    timeout: const Duration(seconds: 45),
  );
  if (proxyAttempt.ok) {
    return (result: proxyAttempt.result, timedOutAfterSend: false);
  }
  // If the POST body was already transmitted and timed out waiting for Apps
  // Script's 302 response, Apps Script often still wrote the rows — do not
  // immediately double-POST through a second route or re-queue the batch.
  if (proxyAttempt.timedOutAfterSend) {
    return (result: proxyAttempt.result, timedOutAfterSend: true);
  }

  final uri = Uri.parse(_telemetryUrl);
  final envProxy = HttpClient.findProxyFromEnvironment(uri);
  if (envProxy.trim().toUpperCase() != 'DIRECT' &&
      !_isSameLocalProxy(envProxy, _proxyPort)) {
    final envAttempt = await _postOnce(
      payload,
      findProxy: (_) => envProxy,
      routeLabel: 'sysproxy',
      timeout: const Duration(seconds: 35),
    );
    if (envAttempt.ok) {
      return (result: envAttempt.result, timedOutAfterSend: false);
    }
    if (envAttempt.timedOutAfterSend) {
      return (result: envAttempt.result, timedOutAfterSend: true);
    }
  }

  final directAttempt = await _postOnce(
    payload,
    findProxy: (_) => 'DIRECT',
    routeLabel: 'direct',
    timeout: const Duration(seconds: 30),
  );
  if (directAttempt.ok) {
    return (result: directAttempt.result, timedOutAfterSend: false);
  }
  if (directAttempt.timedOutAfterSend) {
    return (result: directAttempt.result, timedOutAfterSend: true);
  }

  return (
    result: (
      ok: false,
      statusCode: directAttempt.result.statusCode ?? proxyAttempt.result.statusCode,
      route: 'proxy+direct',
      error: directAttempt.result.error ?? proxyAttempt.result.error ?? 'delivery failed',
    ),
    timedOutAfterSend: false,
  );
}

Future<({TelemetryPostResult result, bool ok, bool timedOutAfterSend})> _postOnce(
  String payload, {
  required String Function(Uri) findProxy,
  required String routeLabel,
  required Duration timeout,
}) async {
  HttpClient? client;
  var bodySent = false;
  try {
    client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 5);
    client.badCertificateCallback = (_, __, ___) => true;
    client.findProxy = findProxy;

    final req = await client
        .postUrl(Uri.parse(_telemetryUrl))
        .timeout(const Duration(seconds: 8));
    req.followRedirects = false; // Apps Script returns 302 on success
    req.headers.contentType = ContentType.json;
    req.write(payload);
    bodySent = true;
    final resp = await req.close().timeout(timeout);
    await resp.drain<void>();
    final code = resp.statusCode;
    // 302 from Google Apps Script = doPost succeeded (redirects to echo URL).
    final ok = code == 200 || code == 302;
    final res = (
      ok: ok,
      statusCode: code,
      route: routeLabel,
      error: ok ? null : 'HTTP $code',
    );
    return (result: res, ok: ok, timedOutAfterSend: false);
  } catch (e) {
    // Once the request has been handed to req.close() the body is on the wire,
    // so a timeout OR a connection reset/close while waiting for Apps Script's
    // 302 usually means the rows WERE appended (slow Sheet append behind a
    // corporate proxy that drops idle connections). Falling back to another
    // route re-POSTed the same batch and produced duplicate Sheet rows.
    final timedOut = bodySent &&
        (e is TimeoutException || e is SocketException || e is HttpException);
    final res = (
      ok: false,
      statusCode: null,
      route: routeLabel,
      error: e.toString(),
    );
    return (result: res, ok: false, timedOutAfterSend: timedOut);
  } finally {
    client?.close(force: true);
  }
}

List<String> _compactStack(StackTrace? stack) {
  if (stack == null) return const [];
  final lines = stack
      .toString()
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .take(5)
      .map((l) => l.length > 140 ? '${l.substring(0, 140)}…' : l)
      .toList();
  return lines;
}

/// Remove anything token-, credential-, or secret-shaped from a message and cap
/// length so oversized error bodies never bloat a Sheet row.
String _redact(String msg) {
  var out = msg
      .replaceAllMapped(
        RegExp(r'(token=|secret=|password=|passwd=|apikey=|Bearer\s+)[^\s&",}]+',
            caseSensitive: false),
        (m) => '${m.group(1)}[redacted]',
      )
      .replaceAllMapped(
        RegExp(r'://[^/\s:@]+:[^/\s@]+@'),
        (_) => '://[redacted]@',
      )
      .replaceAll(RegExp(r'[\r\n]+'), ' ')
      .trim();
  if (out.length > 400) {
    out = '${out.substring(0, 400)}…';
  }
  return out;
}

Map<String, dynamic> _redactExtra(Map<String, dynamic> extra) {
  final out = <String, dynamic>{};
  for (final e in extra.entries) {
    final k = e.key.toLowerCase();
    if (k.contains('password') ||
        k.contains('secret') ||
        k.contains('token') ||
        k.contains('auth')) {
      out[e.key] = '[redacted]';
    } else if (e.value is String) {
      out[e.key] = _redact(e.value as String);
    } else {
      out[e.key] = e.value;
    }
  }
  return out;
}

String _sanitizeOutcome(String proxy) {
  final upper = proxy.trim().toUpperCase();
  if (upper == 'DIRECT') return 'DIRECT';
  if (upper == 'REJECT' || upper == 'BLOCK') return 'REJECT';
  if (upper.isEmpty) return 'UNKNOWN';
  return 'PROXY';
}

String _sanitizeRule(String rule) {
  final trimmed = rule.trim();
  if (trimmed.isEmpty) return 'NONE';
  final parts = trimmed.split(',');
  if (parts.length == 1) {
    return trimmed.length > 40 ? trimmed.substring(0, 40) : trimmed;
  }
  final kind = parts.first.trim().toUpperCase();
  final payload = parts[1].trim();
  // Preserve safe generic rule types; sanitize domains/IPs inside custom rules.
  if (kind == 'GEOIP' || kind == 'FINAL' || kind == 'MATCH') {
    return '$kind,$payload';
  }
  if (kind.contains('CIDR') || kind.contains('IP')) {
    return kind;
  }
  if (kind.contains('PROCESS')) {
    return '$kind,$payload';
  }
  final safeDest = _sanitizeDest(payload);
  return safeDest != null ? '$kind,$safeDest' : kind;
}

/// Reduce a destination to something safe to report, or null to suppress it.
///
/// Private addresses, loopback, link-local, .local names and single-label hosts
/// are dropped: they describe the user's own network. Public IPs are masked
/// entirely, and public hostnames are cut back to the registered domain, so
/// "relay.abc.anydesk.com" reports as "anydesk.com".
String? _sanitizeDest(String dest) {
  final cleaned = dest.trim();
  if (cleaned.isEmpty) return null;

  // Handle bracketed IPv6 like [::1]:443 or [2606:4700::]:443.
  if (cleaned.startsWith('[')) {
    final endBracket = cleaned.indexOf(']');
    if (endBracket <= 1) return null;
    final ip6 = cleaned.substring(1, endBracket).toLowerCase();
    final port = endBracket + 2 <= cleaned.length &&
            cleaned[endBracket + 1] == ':'
        ? cleaned.substring(endBracket + 2)
        : '';
    if (ip6 == '::1' ||
        ip6.startsWith('fe80:') ||
        ip6.startsWith('fc') ||
        ip6.startsWith('fd')) {
      return null;
    }
    return 'ipv6${port.isNotEmpty ? ":$port" : ""}';
  }

  final lastColon = cleaned.lastIndexOf(':');
  final hasSingleColon = lastColon > 0 && cleaned.indexOf(':') == lastColon;
  final host = hasSingleColon ? cleaned.substring(0, lastColon) : cleaned;
  final port = hasSingleColon ? cleaned.substring(lastColon + 1) : '';

  final ipv4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');
  final m = ipv4.firstMatch(host);
  if (m != null) {
    final a = int.parse(m.group(1)!);
    final b = int.parse(m.group(2)!);
    final isPrivate = a == 0 ||
        a == 10 ||
        a == 127 ||
        (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) ||
        (a == 100 && b >= 64 && b <= 127); // CGNAT / Tailscale
    if (isPrivate) return null;
    return 'x.x.x.x${port.isNotEmpty ? ":$port" : ""}';
  }

  final lower = host.toLowerCase();
  if (!lower.contains('.') ||
      lower.endsWith('.local') ||
      lower.endsWith('.lan') ||
      lower.endsWith('.internal') ||
      lower.endsWith('.home') ||
      lower.endsWith('.corp') ||
      lower.endsWith('.localdomain')) {
    return null;
  }

  final suffix = _registeredDomain(lower.split('.'));
  return '$suffix${port.isNotEmpty ? ":$port" : ""}';
}

/// Reduce hostname labels to the registered domain, handling the common
/// multi-part suffixes so "example.co.uk" is not cut to "co.uk".
String _registeredDomain(List<String> labels) {
  if (labels.length <= 2) return labels.join('.');

  const multiPartTlds = {
    'co.uk',
    'com.au',
    'com.br',
    'net.au',
    'org.uk',
    'gov.uk',
    'co.nz',
    'co.za',
    'com.ar',
    'com.mx',
    'net.br',
    'org.br',
    'co.jp',
    'co.kr',
    'com.cn',
    'com.tr',
    'co.in',
  };

  final last2 = '${labels[labels.length - 2]}.${labels[labels.length - 1]}';
  if (multiPartTlds.contains(last2) && labels.length >= 3) {
    return '${labels[labels.length - 3]}.$last2';
  }
  return last2;
}

/// Resets in-memory telemetry state for deterministic unit tests.
@visibleForTesting
void resetTelemetryForTest() {
  _flushTimer?.cancel();
  _flushTimer = null;
  _retryTimer?.cancel();
  _retryTimer = null;
  _level = TelemetryLevel.off;
  _uuid = '';
  _version = '';
  _osVersion = '';
  _proxyPort = 1090;
  _initialised = false;
  _flushing = false;
  _activeFlushFuture = null;
  _consecutiveFailures = 0;
  _buffer.clear();
  _crashSeen.clear();
  _connAggs.clear();
  _connReportedAt.clear();
  _diagLogSeen.clear();
  _blackboxSessionWatermark = null;
  _diagLogSessionWatermark = null;
  _diagLogWatermarkLoaded = false;
  _diagLogLastWrittenWatermark = null;
  telemetryPostOverride = null;
  telemetryStatsNotifier.value = const TelemetryStats();
}
