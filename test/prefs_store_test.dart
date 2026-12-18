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
    prefsFile = File('${await getHomeDir()}${Platform.pathSeparator}lux_prefs.json');
  });

  setUp(() {
    if (prefsFile.existsSync()) prefsFile.deleteSync();
    resetPrefsCacheForTest();
  });

  test('concurrent read-modify-write helpers never drop each other\'s keys',
      () async {
    // Previously each helper decoded its own copy, so whichever wrote last
    // silently erased the other's key (lost update).
    for (var i = 0; i < 20; i++) {
      await Future.wait([
        writeLastBlackboxTelemetryAt('2026-12-18T10:00:${i.toString().padLeft(2, '0')}Z'),
        writeCustomAppcastUrl('https://example.invalid/appcast-$i.json'),
        writeBetaUpdatesEnabled(i.isEven),
        readOrCreateTelemetryUuid(),
      ]);
    }
    final onDisk = jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
    expect(onDisk['lastBlackboxTelemetryAt'], '2026-12-18T10:00:19Z');
    expect(onDisk['customAppcastUrl'], 'https://example.invalid/appcast-19.json');
    expect(onDisk['betaUpdatesEnabled'], isFalse);
    expect(onDisk['telemetryUuid'], isA<String>());
    expect(await readLastBlackboxTelemetryAt(), '2026-12-18T10:00:19Z');
  });

  test('a corrupt/half-written prefs file does not wipe known settings on next write',
      () async {
    await writeCustomAppcastUrl('https://example.invalid/keep.json');
    final uuid = await readOrCreateTelemetryUuid();

    // Simulate a truncated file observed mid-write (old non-atomic writer).
    prefsFile.writeAsStringSync('{"customAppcastUrl": "https://exa');
    await writeLastBlackboxTelemetryAt('2026-12-18T11:00:00Z');

    final onDisk = jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
    expect(onDisk['customAppcastUrl'], 'https://example.invalid/keep.json');
    expect(onDisk['telemetryUuid'], uuid);
    expect(onDisk['lastBlackboxTelemetryAt'], '2026-12-18T11:00:00Z');
  });

  test('external edits to lux_prefs.json are picked up', () async {
    await writeCustomAppcastUrl('https://example.invalid/a.json');
    expect(await readCustomAppcastUrl(), 'https://example.invalid/a.json');

    await Future<void>.delayed(const Duration(milliseconds: 20));
    prefsFile.writeAsStringSync(jsonEncode({
      'customAppcastUrl': 'https://example.invalid/edited-by-hand.json',
    }));
    expect(await readCustomAppcastUrl(), 'https://example.invalid/edited-by-hand.json');
  });

  test('writes are atomic: no leftover temp file', () async {
    await writeBetaUpdatesEnabled(true);
    expect(File('${prefsFile.path}.tmp').existsSync(), isFalse);
    expect(await readBetaUpdatesEnabled(), isTrue);
  });
}
