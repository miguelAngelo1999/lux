import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:lux/util/proxy_env.dart';

/// Injectable process runner for testing offline OS recovery commands without
/// spawning real system tools.
typedef RecoveryCommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

Future<ProcessResult> _defaultCommandRunner(
  String executable,
  List<String> arguments,
) =>
    Process.run(executable, arguments);

class RecoveryStepResult {
  final String name;
  final bool ok;
  final String detail;

  const RecoveryStepResult({
    required this.name,
    required this.ok,
    this.detail = '',
  });

  factory RecoveryStepResult.fromJson(Map<String, dynamic> json) =>
      RecoveryStepResult(
        name: json['name'] as String? ?? '',
        ok: json['ok'] as bool? ?? false,
        detail: json['detail'] as String? ?? '',
      );
}

class RecoveryActionResult {
  final bool ok;
  final String summary;
  final bool stoppedProxy;
  final List<RecoveryStepResult> steps;

  const RecoveryActionResult({
    required this.ok,
    required this.summary,
    this.stoppedProxy = false,
    this.steps = const [],
  });

  factory RecoveryActionResult.fromJson(Map<String, dynamic> json) {
    final rawSteps = json['steps'];
    final steps = rawSteps is List
        ? rawSteps
            .whereType<Map>()
            .map((e) =>
                RecoveryStepResult.fromJson(Map<String, dynamic>.from(e)))
            .toList()
        : const <RecoveryStepResult>[];
    return RecoveryActionResult(
      ok: json['ok'] as bool? ?? false,
      summary: json['summary'] as String? ?? '',
      stoppedProxy: json['stoppedCore'] as bool? ?? false,
      steps: steps,
    );
  }
}

/// Parses `networksetup -listallnetworkservices` output, returning only enabled
/// service names (skipping the header line and `*`-prefixed disabled entries).
@visibleForTesting
List<String> parseMacNetworkServices(String output) {
  final lines = output.split('\n');
  final services = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (i == 0 &&
        lines[i].toLowerCase().contains('asterisk')) {
      continue;
    }
    final line = lines[i].trim();
    if (line.isEmpty || line.startsWith('*')) {
      continue;
    }
    services.add(line);
  }
  return services;
}

/// Returns true when any trimmed line in `networksetup -getdnsservers` output
/// equals [hijackedIp] (Lux's DNS hijack address `10.255.0.2`).
@visibleForTesting
bool containsHijackedDns(String output, {String hijackedIp = '10.255.0.2'}) {
  final target = hijackedIp.trim();
  if (target.isEmpty) return false;
  for (final rawLine in output.split('\n')) {
    if (rawLine.trim() == target) return true;
  }
  return false;
}

/// Builds a PowerShell snippet that disables the WinINET proxy toggle and
/// removes `ProxyServer` only if it points to loopback (`127.0.0.1`/`localhost`).
@visibleForTesting
String buildWindowsResetProxyScript() {
  return r'''$ErrorActionPreference = 'SilentlyContinue';
$path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
Set-ItemProperty -Path $path -Name ProxyEnable -Value 0 -Type DWord;
$srv = (Get-ItemProperty -Path $path -Name ProxyServer).ProxyServer;
if ($srv -and $srv.ToString().ToLower() -match '(127\.0\.0\.1|localhost)') {
  Remove-ItemProperty -Path $path -Name ProxyServer;
}''';
}

/// Flushes OS DNS cache directly from the UI process when `lux_core` is
/// unavailable or running an older API version.
Future<RecoveryActionResult> flushDnsOfflineFallback({
  RecoveryCommandRunner? runner,
  bool? isWindowsOverride,
  bool? isMacOSOverride,
}) async {
  final run = runner ?? _defaultCommandRunner;
  final isWin = isWindowsOverride ?? Platform.isWindows;
  final isMac = isMacOSOverride ?? Platform.isMacOS;

  if (isWin) {
    final res = await run('ipconfig', ['/flushdns']);
    if (res.exitCode == 0) {
      return const RecoveryActionResult(
        ok: true,
        summary: 'DNS cache flushed',
        steps: [
          RecoveryStepResult(
            name: 'Windows DNS cache',
            ok: true,
            detail: 'Flushed Windows DNS Resolver Cache',
          ),
        ],
      );
    }
    final err = '${res.stderr}'.trim().isNotEmpty
        ? '${res.stderr}'.trim()
        : '${res.stdout}'.trim();
    return RecoveryActionResult(
      ok: false,
      summary: err.isEmpty ? 'DNS flush failed (exit ${res.exitCode})' : err,
      steps: [
        RecoveryStepResult(
          name: 'Windows DNS cache',
          ok: false,
          detail: err,
        ),
      ],
    );
  }

  if (isMac) {
    final res = await run('/usr/bin/dscacheutil', ['-flushcache']);
    if (res.exitCode == 0) {
      return const RecoveryActionResult(
        ok: true,
        summary: 'DNS cache flushed',
        steps: [
          RecoveryStepResult(
            name: 'macOS DNS cache',
            ok: true,
            detail: 'Flushed directory cache',
          ),
        ],
      );
    }
    final err = '${res.stderr}'.trim().isNotEmpty
        ? '${res.stderr}'.trim()
        : '${res.stdout}'.trim();
    return RecoveryActionResult(
      ok: false,
      summary: err.isEmpty ? 'DNS flush failed (exit ${res.exitCode})' : err,
      steps: [
        RecoveryStepResult(
          name: 'macOS DNS cache',
          ok: false,
          detail: err,
        ),
      ],
    );
  }

  return const RecoveryActionResult(
    ok: true,
    summary: 'DNS cache flushed',
    steps: [
      RecoveryStepResult(
        name: 'OS DNS cache',
        ok: true,
        detail: 'Not applicable on this platform',
      ),
    ],
  );
}

/// Resets OS proxy settings and stuck Lux DNS directly when `lux_core` is
/// unavailable or unreachable. Preserves valid CA env vars.
Future<RecoveryActionResult> resetProxyOfflineFallback({
  RecoveryCommandRunner? runner,
  Future<void> Function()? clearEnv,
  bool? isWindowsOverride,
  bool? isMacOSOverride,
}) async {
  final run = runner ?? _defaultCommandRunner;
  final isWin = isWindowsOverride ?? Platform.isWindows;
  final isMac = isMacOSOverride ?? Platform.isMacOS;
  final steps = <RecoveryStepResult>[];

  try {
    await (clearEnv ?? clearProxyEnv)();
    steps.add(const RecoveryStepResult(
      name: 'Environment variables',
      ok: true,
      detail: 'Cleared proxy routing environment variables',
    ));
  } catch (e) {
    steps.add(RecoveryStepResult(
      name: 'Environment variables',
      ok: false,
      detail: e.toString(),
    ));
  }

  if (isWin) {
    final res = await run('powershell.exe', [
      '-noprofile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-command',
      buildWindowsResetProxyScript(),
    ]);
    notifyWindowsWinInetProxyChanged();
    if (res.exitCode == 0) {
      steps.add(const RecoveryStepResult(
        name: 'Windows system proxy',
        ok: true,
        detail: 'Disabled WinINET proxy',
      ));
    } else {
      steps.add(RecoveryStepResult(
        name: 'Windows system proxy',
        ok: false,
        detail: '${res.stderr}'.trim(),
      ));
    }
  } else if (isMac) {
    final listRes =
        await run('/usr/sbin/networksetup', ['-listallnetworkservices']);
    final services = listRes.exitCode == 0
        ? parseMacNetworkServices('${listRes.stdout}')
        : const <String>[];
    if (services.isEmpty) {
      steps.add(RecoveryStepResult(
        name: 'macOS system proxy',
        ok: false,
        detail: listRes.exitCode == 0
            ? 'No active network services found'
            : '${listRes.stderr}'.trim(),
      ));
    } else {
      var clearedCount = 0;
      var restoredDnsCount = 0;
      for (final svc in services) {
        final w = await run(
            '/usr/sbin/networksetup', ['-setwebproxystate', svc, 'off']);
        final s = await run(
            '/usr/sbin/networksetup', ['-setsecurewebproxystate', svc, 'off']);
        await run(
            '/usr/sbin/networksetup', ['-setsocksfirewallproxystate', svc, 'off']);
        if (w.exitCode == 0 || s.exitCode == 0) {
          clearedCount++;
        }
        final dnsRes =
            await run('/usr/sbin/networksetup', ['-getdnsservers', svc]);
        if (dnsRes.exitCode == 0 &&
            containsHijackedDns('${dnsRes.stdout}')) {
          final r = await run(
              '/usr/sbin/networksetup', ['-setdnsservers', svc, 'empty']);
          if (r.exitCode == 0) restoredDnsCount++;
        }
      }
      steps.add(RecoveryStepResult(
        name: 'macOS system proxy',
        ok: clearedCount > 0,
        detail: clearedCount > 0
            ? 'Disabled system proxy on $clearedCount service(s)'
            : 'Requires Lux core service or admin permission to change system proxy',
      ));
      if (restoredDnsCount > 0) {
        steps.add(RecoveryStepResult(
          name: 'Hijacked DNS',
          ok: true,
          detail: 'Restored DHCP DNS on $restoredDnsCount service(s)',
        ));
      }
    }
  }

  final ok = steps.every((s) => s.ok);
  return RecoveryActionResult(
    ok: ok,
    summary: ok
        ? 'System proxy and DNS restored'
        : 'Proxy reset completed with warnings',
    steps: steps,
  );
}
