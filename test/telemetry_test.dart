import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/util/telemetry.dart';
import 'package:lux/util/utils.dart';

void main() {
  setUp(() {
    resetTelemetryForTest();
  });

  tearDown(() {
    resetTelemetryForTest();
  });

  test('off mode sends nothing and switching to off drops buffered events',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'test', error: null);
    };

    await initTelemetry(
      uuid: '',
      level: TelemetryLevel.off,
      versionOverride: '1.50.133',
      osVersionOverride: 'macos 27.2',
    );
    telemetryOp('connect', 'should not queue');
    telemetryError('crash', 'should not queue');
    await flushTelemetry();
    expect(payloads, isEmpty);

    // Enable -> enqueue -> switch back to off -> buffered events must be cleared
    await setTelemetryLevel(TelemetryLevel.full, uuid: 'u-1');
    telemetryOp('connect', 'queued before off');
    telemetryConn('api.github.com:443', 'DOMAIN-SUFFIX,github.com', 'CorpProxy');
    await setTelemetryLevel(TelemetryLevel.off);
    await flushTelemetry();
    expect(payloads, isEmpty);
  });

  test('runtime opt-in populates uuid, version, and os immediately', () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: '',
      level: TelemetryLevel.off,
      versionOverride: '1.50.133',
      osVersionOverride: 'macos 27.2',
    );
    await setTelemetryLevel(TelemetryLevel.ops, uuid: 'abc-123');
    final res = await sendTestTelemetry();

    expect(res.ok, isTrue);
    expect(res.statusCode, 302);
    expect(payloads, hasLength(1));
    final body = payloads.single;
    expect(body['uuid'], 'abc-123');
    expect(body['version'], '1.50.133');
    expect(body['os'], 'macos 27.2');
    final events = body['events'] as List;
    expect(events.any((e) => e['cat'] == 'TEST'), isTrue);
    expect(telemetryStatsNotifier.value.sentCount, events.length);
    expect(telemetryStatsNotifier.value.lastRoute, 'proxy');
    expect(telemetryStatsNotifier.value.lastError, isNull);
  });

  test('telemetryCrash redacts credentials and deduplicates identical bursts',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'direct', error: null);
    };

    await initTelemetry(
      uuid: 'u-crash',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.133',
      osVersionOverride: 'windows 11',
    );

    final stack = StackTrace.fromString(
      '#0 Widget.build (package:lux/pages/proxies_page.dart:42:5)\n'
      '#1 ComponentElement.performRebuild (package:flutter/widgets.dart:10:2)',
    );
    final err = StateError(
      'failed http://alice:supersecret@10.8.0.1:8082?token=abc123&password=xyz',
    );
    telemetryCrash('flutter-error', err, stack);
    telemetryCrash('flutter-error', err, stack); // duplicate within 5m
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(payloads, hasLength(1));
    final ev = (payloads.single['events'] as List).single as Map;
    expect(ev['event'], 'error');
    expect(ev['cat'], 'flutter-error');
    final msg = ev['msg'] as String;
    expect(msg, isNot(contains('supersecret')));
    expect(msg, isNot(contains('abc123')));
    expect(msg, isNot(contains('xyz')));
    expect(msg, contains('[redacted]'));
  });

  test('full-mode telemetryConn sanitizes destinations, strips proxy names, and deduplicates hits',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-full',
      level: TelemetryLevel.full,
      versionOverride: '1.50.133',
      osVersionOverride: 'macos 27.2',
    );

    // Private/internal addresses must be dropped completely.
    telemetryConn('10.8.0.1:8082', 'IP-CIDR,10.0.0.0/8', 'DIRECT');
    telemetryConn('192.168.1.5:443', 'MATCH', 'DIRECT');
    telemetryConn('127.0.0.1:8000', 'MATCH', 'DIRECT');
    telemetryConn('100.64.1.2:443', 'MATCH', 'DIRECT');
    telemetryConn('[::1]:443', 'MATCH', 'DIRECT');
    telemetryConn('printer.local:631', 'MATCH', 'DIRECT');
    telemetryConn('intranet.corp:443', 'MATCH', 'DIRECT');

    // Public destinations must reduce to registered domain / masked IP, strip
    // corporate proxy names, and roll up duplicate hits.
    telemetryConn('api.sub.github.com:443', 'DOMAIN-SUFFIX,github.com', 'Arautos Proxy');
    telemetryConn('raw.github.com:443', 'DOMAIN-SUFFIX,github.com', 'Arautos Proxy');
    telemetryConn('sub.portal.example.com.br:443', 'DOMAIN-SUFFIX,sub.portal.example.com.br', 'DIRECT');
    telemetryConn('1.1.1.1:443', 'FINAL', 'REJECT');

    await flushTelemetry();
    expect(payloads, hasLength(1));
    final events = (payloads.single['events'] as List).cast<Map<String, dynamic>>();
    expect(events, hasLength(3));

    final github = events.firstWhere((e) => (e['msg'] as String).startsWith('github.com:443'));
    expect(github['msg'], 'github.com:443 -> PROXY');
    expect((github['extra'] as Map)['hits'], 2);

    final br = events.firstWhere((e) => (e['msg'] as String).startsWith('example.com.br:443'));
    expect(br['msg'], 'example.com.br:443 -> DIRECT');

    final pubIp = events.firstWhere((e) => (e['msg'] as String).startsWith('x.x.x.x:443'));
    expect(pubIp['msg'], 'x.x.x.x:443 -> REJECT');

    // Same domain within the 10-minute dedupe window should not re-emit immediately.
    telemetryConn('api.github.com:443', 'DOMAIN-SUFFIX,github.com', 'Arautos Proxy');
    await flushTelemetry();
    expect(payloads, hasLength(1));
  });

  test('forwardBlackboxIncidents never resends within a session when the watermark cannot be persisted',
      () async {
    // Regression (device e827c2bf, v1.50.168): the persisted watermark never
    // stuck, so every 2-minute scan resent every incident in the 6h lookback
    // window — up to 180 copies of each row in the Sheet.
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };
    await initTelemetry(
      uuid: 'u-bb-lost',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.170',
      osVersionOverride: 'macos 27.0',
    );
    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_bb_lost_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final bbFile = File('${tmpDir.path}/blackbox.json');
    final t1 = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
    await bbFile.writeAsString(jsonEncode([
      {'time': t1.toIso8601String(), 'type': 'connectivity-lost', 'message': 'probe failed'},
    ]));

    // Persistence always fails: read returns null, write is dropped.
    Future<String?> readLost() async => null;
    Future<void> writeLost(String _) async {}

    final first = await forwardBlackboxIncidents(tmpDir.path,
        readWatermark: readLost,
        writeWatermark: writeLost,
        initialLookback: const Duration(hours: 6));
    expect(first, 1);
    for (var i = 0; i < 5; i++) {
      final again = await forwardBlackboxIncidents(tmpDir.path,
          readWatermark: readLost,
          writeWatermark: writeLost,
          initialLookback: const Duration(hours: 6));
      expect(again, 0, reason: 'scan #${i + 2} must not resend');
    }

    // A genuinely new incident is still forwarded exactly once.
    final t2 = DateTime.now().toUtc().subtract(const Duration(minutes: 1));
    await bbFile.writeAsString(jsonEncode([
      {'time': t1.toIso8601String(), 'type': 'connectivity-lost', 'message': 'probe failed'},
      {'time': t2.toIso8601String(), 'type': 'connectivity-restored', 'message': 'back'},
    ]));
    expect(
        await forwardBlackboxIncidents(tmpDir.path,
            readWatermark: readLost,
            writeWatermark: writeLost,
            initialLookback: const Duration(hours: 6)),
        1);
    expect(
        await forwardBlackboxIncidents(tmpDir.path,
            readWatermark: readLost,
            writeWatermark: writeLost,
            initialLookback: const Duration(hours: 6)),
        0);
  });

  test('forwardBlackboxIncidents seeds watermark on first run then forwards only new incidents',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-bb',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.133',
      osVersionOverride: 'macos 27.2',
    );

    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_bb_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final bbFile = File('${tmpDir.path}/blackbox.json');
    await bbFile.writeAsString(jsonEncode([
      {
        'time': '2026-11-27T10:00:00Z',
        'type': 'connectivity-lost',
        'message': 'old incident should not replay',
      },
      {
        'time': '2026-11-27T10:05:00Z',
        'type': 'manager-started',
        'message': 'proxy manager started',
      },
    ]));

    String? watermark;
    final firstCount = await forwardBlackboxIncidents(
      tmpDir.path,
      readWatermark: () async => watermark,
      writeWatermark: (v) async => watermark = v,
    );
    expect(firstCount, 0);
    expect(watermark, '2026-11-27T10:05:00Z');
    expect(payloads, isEmpty);

    // Append one routine entry (ignored) and one real incident (forwarded).
    await bbFile.writeAsString(jsonEncode([
      {
        'time': '2026-11-27T10:05:00Z',
        'type': 'manager-started',
        'message': 'proxy manager started',
      },
      {
        'time': '2026-11-27T10:10:00Z',
        'type': 'manager-stopped',
        'message': 'clean shutdown',
      },
      {
        'time': '2026-11-27T10:12:00Z',
        'type': 'proxy-auth-rejected',
        'message': 'HTTP 407 from upstream',
      },
    ]));

    final secondCount = await forwardBlackboxIncidents(
      tmpDir.path,
      readWatermark: () async => watermark,
      writeWatermark: (v) async => watermark = v,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(secondCount, 1);
    expect(watermark, '2026-11-27T10:12:00Z');
    expect(payloads, hasLength(1));
    final ev = (payloads.single['events'] as List).single as Map;
    expect(ev['event'], 'blackbox');
    expect(ev['cat'], 'proxy-auth-rejected');
  });

  test('single transient flush failure re-queues once and succeeds on retry',
      () async {
    var attempts = 0;
    telemetryPostOverride = (_) async {
      attempts++;
      if (attempts == 1) {
        return (
          ok: false,
          statusCode: null,
          route: 'proxy+direct',
          error: 'SocketException: offline',
        );
      }
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-retry',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.133',
      osVersionOverride: 'macos 27.2',
    );
    telemetryOp('connect', 'tunnel started');

    await flushTelemetry();
    expect(telemetryStatsNotifier.value.failedCount, 1);
    expect(telemetryStatsNotifier.value.sentCount, 0);
    expect(telemetryStatsNotifier.value.bufferedCount, 1);

    await flushTelemetry();
    expect(telemetryStatsNotifier.value.sentCount, 1);
    expect(telemetryStatsNotifier.value.bufferedCount, 0);
    expect(telemetryStatsNotifier.value.lastError, isNull);
  });

  test('offline failures retain events across multiple retries and populate macos/os column',
      () async {
    var attempts = 0;
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      attempts++;
      if (attempts <= 3) {
        return (
          ok: false,
          statusCode: null,
          route: 'proxy+direct',
          error: 'SocketException: offline',
        );
      }
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-persist',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.146',
      osVersionOverride: 'windows 11',
    );
    telemetryOp('connect', 'buffered during outage');

    for (var i = 0; i < 3; i++) {
      await flushTelemetry();
      expect(telemetryStatsNotifier.value.bufferedCount, 1);
      expect(telemetryStatsNotifier.value.sentCount, 0);
    }

    await flushTelemetry();
    expect(telemetryStatsNotifier.value.sentCount, 1);
    expect(telemetryStatsNotifier.value.bufferedCount, 0);
    expect(payloads, hasLength(1));
    expect(payloads.single['os'], 'windows 11');
    expect(payloads.single['macos'], 'windows 11');
  });

  test('forwardBlackboxIncidents with initialLookback forwards recent incidents on opt-in',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-optin',
      level: TelemetryLevel.full,
      versionOverride: '1.50.146',
      osVersionOverride: 'windows 11',
    );

    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_optin_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final recentTs =
        DateTime.now().toUtc().subtract(const Duration(minutes: 5)).toIso8601String();
    await File('${tmpDir.path}/blackbox.json').writeAsString(jsonEncode([
      {
        'time': recentTs,
        'type': 'pac-eval-timeout',
        'message': 'PAC eval timed out for proxy p1',
      },
    ]));

    String? watermark;
    final count = await forwardBlackboxIncidents(
      tmpDir.path,
      readWatermark: () async => watermark,
      writeWatermark: (v) async => watermark = v,
      initialLookback: const Duration(hours: 6),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(count, 1);
    expect(watermark, recentTs);
    expect(payloads, hasLength(1));
    final ev = (payloads.single['events'] as List).single as Map;
    expect(ev['cat'], 'pac-eval-timeout');
  });

  test('forwardRecentDiagnosticLogs forwards redacted core/app errors and deduplicates',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-diag',
      level: TelemetryLevel.full,
      versionOverride: '1.50.146',
      osVersionOverride: 'windows 11',
    );

    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_diag_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final logsDir = Directory('${tmpDir.path}/logs');
    await logsDir.create(recursive: true);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    await File('${logsDir.path}/flutter_app.log').writeAsString(
      '$nowIso [WATCHDOG] core unreachable (SocketException: refused token=mysecret)\n'
      '$nowIso [TELEM] flush failed (should be skipped)\n',
    );
    await File('${logsDir.path}/core.log').writeAsString(
      '${jsonEncode({'level': 'warning', 'msg': '[pac] eval timeout for lh3.googleusercontent.com', 'time': nowIso})}\n'
      '${jsonEncode({'level': 'info', 'msg': 'normal info ignored', 'time': nowIso})}\n',
    );

    final first = await forwardRecentDiagnosticLogs(tmpDir.path);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(first, 2);
    expect(payloads, hasLength(1));
    final events = (payloads.single['events'] as List).cast<Map<String, dynamic>>();
    expect(events.map((e) => e['cat']), containsAll(['app-log', 'core-log']));
    final appEv = events.firstWhere((e) => e['cat'] == 'app-log');
    expect(appEv['msg'], isNot(contains('mysecret')));

    // Second scan must not re-send identical lines.
    final second = await forwardRecentDiagnosticLogs(tmpDir.path);
    expect(second, 0);

    // Simulated app restart (in-memory state cleared) must still not re-send
    // lines already covered by the persisted watermark file.
    resetTelemetryForTest();
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };
    await initTelemetry(
      uuid: 'u-diag',
      level: TelemetryLevel.full,
      versionOverride: '1.50.168',
      osVersionOverride: 'windows 11',
    );
    final afterRestart = await forwardRecentDiagnosticLogs(tmpDir.path);
    expect(afterRestart, 0);

    // A newer line written after the watermark must still be forwarded.
    final newerIso =
        DateTime.now().toUtc().add(const Duration(seconds: 2)).toIso8601String();
    await File('${logsDir.path}/flutter_app.log').writeAsString(
      '$newerIso [WATCHDOG] core stopped unexpectedly\n',
      mode: FileMode.append,
    );
    final newerCount = await forwardRecentDiagnosticLogs(tmpDir.path);
    expect(newerCount, 1);
  });

  test('forwardRecentDiagnosticLogs deduplicates multi-line continuations and skips UPDATE appcast dumps',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-multiline',
      level: TelemetryLevel.full,
      versionOverride: '1.50.148',
      osVersionOverride: 'macos 27.2',
    );

    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_multi_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final logsDir = Directory('${tmpDir.path}/logs');
    await logsDir.create(recursive: true);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    await File('${logsDir.path}/flutter_app.log').writeAsString(
      '$nowIso [UPDATE] appcast fetched status=200 body={\n'
      '  "notes": "fix: DioException toast suppression and error handling"\n'
      '}\n'
      '$nowIso [WATCHDOG] offline ([ConnectivityResult.none]) — skipping restart\n'
      '$nowIso [NET] disconnect handler error: DioException [connection error]\n'
      'Error: SocketException: Connection refused (errno = 61), address = 127.0.0.1, port = 49344\n',
    );
    await File('${logsDir.path}/core.log').writeAsString(
      '${jsonEncode({'level': 'warning', 'msg': '[TCP], [DENY] [RULE_REJECT] www.google-analytics.com:443 matched DOMAIN-SUFFIX:google-analytics.com → REJECT', 'time': nowIso})}\n',
    );

    final first = await forwardRecentDiagnosticLogs(tmpDir.path);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // Only the [NET] parent + its SocketException continuation (NOT appcast notes,
    // NOT [WATCHDOG] offline, and NOT intentional [RULE_REJECT] blocks!).
    expect(first, 2);
    final events = (payloads.single['events'] as List).cast<Map<String, dynamic>>();
    expect(events.every((e) => !e['msg'].toString().contains('toast suppression')), isTrue);
    expect(events.every((e) => !e['msg'].toString().contains('RULE_REJECT')), isTrue);
    expect(events.every((e) => !e['msg'].toString().contains('[WATCHDOG] offline')), isTrue);

    // Second scan MUST send 0 events (continuation line keeps parent timestamp, not DateTime.now()).
    final second = await forwardRecentDiagnosticLogs(tmpDir.path);
    expect(second, 0);
  });

  test('telemetryLevelFromString defaults to Basic (ops) and respects explicit off', () {
    expect(telemetryLevelFromString(null), TelemetryLevel.ops);
    expect(telemetryLevelFromString(''), TelemetryLevel.ops);
    expect(telemetryLevelFromString('ops'), TelemetryLevel.ops);
    expect(telemetryLevelFromString('full'), TelemetryLevel.full);
    expect(telemetryLevelFromString('off'), TelemetryLevel.off);
  });

  test('extractErrorMessage formats localhost DioException connectionError cleanly', () {
    final err = DioException.connectionError(
      requestOptions: RequestOptions(path: 'http://127.0.0.1:8001/proxies/cur-proxy'),
      reason: 'SocketException: O computador remoto recusou a conexão de rede',
    );
    final msg = extractErrorMessage(err);
    expect(msg, isNot(contains('DioException')));
    expect(msg, isNot(contains('SocketException')));
    expect(msg, contains('reconnecting'));
  });

  test('setTelemetryLevel records ops -> full transition and flushes cleanly', () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-level-flush',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.155',
      osVersionOverride: 'windows 10',
    );
    await setTelemetryLevel(TelemetryLevel.full, uuid: 'u-level-flush');
    await flushTelemetry();

    expect(payloads, hasLength(1));
    final events = (payloads.single['events'] as List).cast<Map<String, dynamic>>();
    expect(
      events.any((e) => e['cat'] == 'telemetry-level' && e['msg'].toString().contains('ops -> full')),
      isTrue,
    );
  });

  test('sendTestTelemetry waits for in-flight flush instead of failing busy', () async {
    var calls = 0;
    telemetryPostOverride = (_) async {
      calls++;
      if (calls == 1) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-busy-wait',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.155',
      osVersionOverride: 'windows 10',
    );
    telemetryOp('app-start', 'started');
    final firstFlush = flushTelemetry();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final testResult = await sendTestTelemetry();
    await firstFlush;

    expect(testResult.ok, isTrue);
    expect(testResult.route, isNot('busy'));
    expect(calls, 2);
  });

  test('forwardRecentDiagnosticLogs filters routine TCP reset, dial, 403, and DNS warning floods',
      () async {
    final payloads = <Map<String, dynamic>>[];
    telemetryPostOverride = (raw) async {
      payloads.add(jsonDecode(raw) as Map<String, dynamic>);
      return (ok: true, statusCode: 302, route: 'proxy', error: null);
    };

    await initTelemetry(
      uuid: 'u-noise-filter',
      level: TelemetryLevel.ops,
      versionOverride: '1.50.156',
      osVersionOverride: 'windows 10',
    );

    final tmpDir = await Directory.systemTemp.createTemp('lux_telem_noise_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final logsDir = Directory('${tmpDir.path}/logs');
    await logsDir.create(recursive: true);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    await File('${logsDir.path}/core.log').writeAsString([
      jsonEncode({'level': 'warning', 'msg': '[TCP], fail to input: read tcp4 192.168.1.2:5000->10.8.0.1:8082: wsarecv: reset', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[TCP], fail to output: read tcp 127.0.0.1:1090->127.0.0.1:5001: wsarecv: reset', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[TCP], relay ended: download: write tcp: wsasend: aborted', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[TCP], [DIAL_FAIL] web.whatsapp.com:443 via PROXY — i/o timeout', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[TCP], [DENY] [PROXY_DENIED] [HTTP 403] HEAD http://dl.google.com/foo', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[DNS], fail to handle dns message: err: all DNS requests failed', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[pac-registry] failed to compile PAC for proxy p1 from http://wpad.wpad.dat', 'time': nowIso}),
      jsonEncode({'level': 'warning', 'msg': '[TCP], [DENY] [PROXY_DENIED] [HTTP 407] api.example.com:443', 'time': nowIso}),
      jsonEncode({'level': 'error', 'msg': '[EXECUTOR], wintun setup failed: access denied', 'time': nowIso}),
    ].join('\n'));

    final count = await forwardRecentDiagnosticLogs(tmpDir.path);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(count, 3);
    final events = (payloads.single['events'] as List).cast<Map<String, dynamic>>();
    expect(events.any((e) => e['msg'].toString().contains('[pac-registry]')), isTrue);
    expect(events.any((e) => e['msg'].toString().contains('407')), isTrue);
    expect(events.any((e) => e['msg'].toString().contains('wintun setup failed')), isTrue);
  });

  test('CoreManager.parseAppIdentityStatus reads core payload and falls back cleanly', () {
    final full = CoreManager.parseAppIdentityStatus({
      'setting': {'sendAppIdentity': true},
      'appIdentityStatus': {
        'enabled': true,
        'findTcpProcess': true,
        'luxTokenLoaded': true,
      },
    });
    expect(full.enabled, isTrue);
    expect(full.findTcpProcess, isTrue);
    expect(full.luxTokenLoaded, isTrue);

    final fallback = CoreManager.parseAppIdentityStatus({
      'setting': {'sendAppIdentity': false, 'shouldFindProcess': false},
    });
    expect(fallback.enabled, isFalse);
    expect(fallback.findTcpProcess, isFalse);
    expect(fallback.luxTokenLoaded, isFalse);
  });
}
