// Guards the core-binary checksum gate.
//
// verifyCoreBinary() runs unconditionally on Windows and throws when the constant
// does not match the shipped exe, so the core never starts. On macOS it is skipped
// above macOS 15, which means a stale constant produces no symptom while
// developing on a Mac and a hard launch failure on Windows. Rebuilding the core
// without rerunning scripts/build_core_windows.sh is the whole failure mode, and
// this is what turns that into a failing test instead of a bug report.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/checksum.dart';

Future<String> sha256OfFile(File f) async =>
    (await sha256.bind(f.openRead()).first).toString();

void main() {
  test('windowsAmd64Checksum matches the bundled lux_core.exe', () async {
    final exe = File('assets/bin/lux_core.exe');
    if (!exe.existsSync() || windowsAmd64Checksum.isEmpty) {
      markTestSkipped(
        'assets/bin/lux_core.exe is absent or checksum validation is disabled',
      );
      return;
    }

    final actual = await sha256OfFile(exe);
    expect(
      actual,
      windowsAmd64Checksum,
      reason: 'lib/core/checksum.dart is stale against assets/bin/lux_core.exe. '
          'Windows enforces this on every launch and refuses to start the core. '
          'Run: bash scripts/build_core_windows.sh',
    );
  });

  // Lux ships one universal macOS core binary (arm64 + x86_64, minos 11.0),
  // and release_all.sh writes its SHA-256 into darwinAmd64Checksum and
  // darwinArm64Checksum so macOS 11–15 verifyCoreBinary() always passes.
  test('darwin checksum matches the bundled universal lux_core binary',
      () async {
    final bin = File('assets/bin/lux_core');
    if (!bin.existsSync()) {
      markTestSkipped('assets/bin/lux_core is absent');
      return;
    }

    final actual = await sha256OfFile(bin);
    expect(
      [darwinAmd64Checksum, darwinArm64Checksum].contains(actual),
      isTrue,
      reason: 'lib/core/checksum.dart is stale against assets/bin/lux_core '
          '(expected one of darwinAmd64Checksum/darwinArm64Checksum to equal $actual).',
    );
  });
}
