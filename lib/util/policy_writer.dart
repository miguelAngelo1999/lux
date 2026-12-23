import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:lux/core/policy_config.dart';
import 'package:lux/util/app_log.dart';
import 'package:lux/util/elevate.dart';
import 'package:lux/util/windows_service.dart';

const String macOsAllUsersLaunchAgentPath =
    '/Library/LaunchAgents/com.github.igoogolx.lux.login.plist';
const String _windowsRunKeyPath =
    r'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run';
const int _windowsErrorCancelledExitCode = 1223;

/// Result of an OS-authenticated admin policy apply or remove operation.
@immutable
class PolicyWriteResult {
  final bool ok;
  final bool cancelled;
  final String error;

  const PolicyWriteResult({
    required this.ok,
    this.cancelled = false,
    this.error = '',
  });
}

String _shSingleQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

String _psSingleQuote(String value) => "'${value.replaceAll("'", "''")}'";

/// Builds the system-wide macOS LaunchAgent plist that launches Lux for every
/// desktop user signing into an Aqua GUI session.
@visibleForTesting
String buildMacOsLaunchAgentPlist({
  String executablePath = '/Applications/Lux.app/Contents/MacOS/Lux',
}) {
  return '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.github.igoogolx.lux.login</string>
  <key>ProgramArguments</key>
  <array>
    <string>$executablePath</string>
    <string>launch_from_startup</string>
  </array>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
''';
}

/// Builds the elevated PowerShell inner script for writing `policy.json`,
/// `seed_config.json`, strict `C:\ProgramData\Lux` ACLs, and optional
/// `HKLM\...\Run\Lux` autostart.
@visibleForTesting
String buildWindowsPolicyApplyInnerScript({
  required String stagedPolicyPath,
  required String stagedSeedPath,
  required bool enableAllUsersAutostart,
  required String executablePath,
}) {
  final policyDir = _psSingleQuote(windowsPolicyDir);
  final srcPolicy = _psSingleQuote(stagedPolicyPath);
  final srcSeed = _psSingleQuote(stagedSeedPath);
  final runKey = _psSingleQuote(_windowsRunKeyPath);
  final runValue = _psSingleQuote('"$executablePath" launch_from_startup');

  final autostartSnippet = enableAllUsersAutostart
      ? "Set-ItemProperty -Path $runKey -Name 'Lux' -Value $runValue -Type String; "
      : "Remove-ItemProperty -Path $runKey -Name 'Lux' -ErrorAction SilentlyContinue; ";

  return r"$ErrorActionPreference = 'Stop'; "
      r"$ProgressPreference = 'SilentlyContinue'; "
      "\$policyDir = $policyDir; "
      r"New-Item -ItemType Directory -Path $policyDir -Force | Out-Null; "
      r"& icacls.exe $policyDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' /grant:r '*S-1-5-32-544:(OI)(CI)F' /grant:r '*S-1-5-32-545:(OI)(CI)RX' | Out-Null; "
      r'if ($LASTEXITCODE -ne 0) { throw "icacls failed with exit code $LASTEXITCODE" }; '
      "Copy-Item -Path $srcPolicy -Destination (Join-Path \$policyDir 'policy.json') -Force; "
      "Copy-Item -Path $srcSeed -Destination (Join-Path \$policyDir 'seed_config.json') -Force; "
      "$autostartSnippet";
}

/// Builds the elevated PowerShell inner script for removing machine policy,
/// seed config, and the global `HKLM\...\Run\Lux` autostart entry.
@visibleForTesting
String buildWindowsPolicyRemoveInnerScript() {
  final policyDir = _psSingleQuote(windowsPolicyDir);
  final runKey = _psSingleQuote(_windowsRunKeyPath);
  return r"$ErrorActionPreference = 'Stop'; "
      r"$ProgressPreference = 'SilentlyContinue'; "
      "\$policyDir = $policyDir; "
      r"Remove-Item -Path (Join-Path $policyDir 'policy.json') -Force -ErrorAction SilentlyContinue; "
      r"Remove-Item -Path (Join-Path $policyDir 'seed_config.json') -Force -ErrorAction SilentlyContinue; "
      "Remove-ItemProperty -Path $runKey -Name 'Lux' -ErrorAction SilentlyContinue; ";
}

Future<PolicyWriteResult> _runElevatedPowerShell(String innerScript) async {
  final innerEncoded = WindowsServiceClient.encodePowerShellCommand(innerScript);
  final outerScript = r"$ProgressPreference = 'SilentlyContinue'; "
      'try { '
      "\$p = Start-Process -FilePath 'powershell.exe' "
      "-ArgumentList '-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $innerEncoded' "
      '-Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop; '
      r'exit $p.ExitCode '
      '} catch { '
      r'$ex = $_.Exception; '
      r'while ($ex -ne $null) { '
      'if (\$ex -is [System.ComponentModel.Win32Exception] -and \$ex.NativeErrorCode -eq $_windowsErrorCancelledExitCode) { exit $_windowsErrorCancelledExitCode } '
      r'$ex = $ex.InnerException '
      r'}; '
      'if (\$_.Exception.Message -match "cancel") { exit $_windowsErrorCancelledExitCode }; '
      r'[Console]::Error.WriteLine($_.Exception.Message); '
      r'exit 1 '
      '}';
  final res = await Process.run(
    'powershell.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-EncodedCommand',
      WindowsServiceClient.encodePowerShellCommand(outerScript),
    ],
    runInShell: false,
  );
  if (res.exitCode == _windowsErrorCancelledExitCode) {
    return const PolicyWriteResult(
      ok: false,
      cancelled: true,
      error: 'Administrator prompt cancelled.',
    );
  }
  if (res.exitCode != 0) {
    final err = (res.stderr?.toString() ?? '').trim();
    return PolicyWriteResult(
      ok: false,
      error: err.isNotEmpty
          ? err
          : 'Failed to apply machine policy (exit code ${res.exitCode})',
    );
  }
  return const PolicyWriteResult(ok: true);
}

Future<PolicyWriteResult> _runElevatedMacOsScript(
  String scriptPath,
  String prompt,
) async {
  final shellQuoted = _shSingleQuote(scriptPath);
  final escapedCmd = 'bash $shellQuoted'
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"');
  final escapedPrompt =
      prompt.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  final appleScript =
      'do shell script "$escapedCmd" with prompt "$escapedPrompt" with administrator privileges';
  final res = await Process.run(
    sudoCommandPath,
    ['-e', appleScript],
    runInShell: false,
  );
  if (res.exitCode == 0) {
    return const PolicyWriteResult(ok: true);
  }
  final err = (res.stderr?.toString() ?? '').trim();
  final cancelled = isUserCancelled(res.exitCode, err);
  return PolicyWriteResult(
    ok: false,
    cancelled: cancelled,
    error: cancelled
        ? 'Administrator authentication cancelled.'
        : (err.isNotEmpty
            ? err
            : 'Failed to apply machine policy (exit code ${res.exitCode})'),
  );
}

/// Defense-in-depth verification ensuring no `http`/`socks5` proxy entry in
/// [seedMap] (under either Go's `"proxy"` key or `"proxies"`) still holds a
/// non-empty `username`, `password`, `passwd`, or `auth_str` before writing
/// `seed_config.json`.
@visibleForTesting
void assertNoHttpSocksCredentialsInSeedMap(Map<String, dynamic> seedMap) {
  for (final key in const ['proxy', 'proxies']) {
    final seedProxies = seedMap[key];
    if (seedProxies is List) {
      for (final entry in seedProxies) {
        if (entry is Map) {
          final type = (entry['type'] as String? ?? '').trim().toLowerCase();
          if (type == 'http' || type == 'socks5') {
            for (final forbidden in const [
              'password',
              'passwd',
              'auth_str',
              'username',
            ]) {
              final value = entry[forbidden];
              if (value != null && value.toString().isNotEmpty) {
                throw StateError(
                  'Refusing to write seed_config.json: non-empty "$forbidden" remained on $type proxy entry under "$key".',
                );
              }
            }
          }
        }
      }
    }
  }
}

/// Applies the machine-wide Community / Shared PC policy and credential-free
/// `seed_config.json` via an OS-authenticated administrator prompt.
///
/// - Never writes through `LuxCoreService`.
/// - Strips `password`, `passwd`, `auth_str`, and `username` from all `http`
///   and `socks5` proxy entries before staging `seed_config.json`.
Future<PolicyWriteResult> applyMachinePolicyAsAdmin({
  required MachinePolicy policy,
  required Map<String, dynamic> rawConfig,
  required bool enableAllUsersAutostart,
  String? corePath,
}) async {
  final seedMap = stripCredentialsFromConfigMap(
    rawConfig,
    defaultMode: policy.defaultMode,
  );
  // Defense-in-depth: guarantee no http/socks5 credentials leak into seed_config.json.
  assertNoHttpSocksCredentialsInSeedMap(seedMap);

  final policyJson = const JsonEncoder.withIndent('  ').convert(policy.toJson());
  final seedJson = const JsonEncoder.withIndent('  ').convert(seedMap);
  final tempDir = Directory.systemTemp.createTempSync('lux_policy_');

  try {
    final stagedPolicy = File('${tempDir.path}/policy.json');
    final stagedSeed = File('${tempDir.path}/seed_config.json');
    await stagedPolicy.writeAsString(policyJson, flush: true);
    await stagedSeed.writeAsString(seedJson, flush: true);

    if (Platform.isMacOS) {
      final stagedPlist = File('${tempDir.path}/com.github.igoogolx.lux.login.plist');
      if (enableAllUsersAutostart) {
        await stagedPlist.writeAsString(buildMacOsLaunchAgentPlist(), flush: true);
      }

      const policyDir = '/Library/Application Support/Lux';
      final sudoersSetup = (corePath != null && corePath.trim().isNotEmpty)
          ? '''
BIN=${_shSingleQuote(corePath.trim())}
REAL="\${BIN}_real"
if [ -f "\$BIN" ] || [ -f "\$REAL" ]; then
  if [ ! -f "\$REAL" ] && [ -f "\$BIN" ]; then
    mv "\$BIN" "\$REAL"
    printf '#!/bin/bash\\nexec sudo "%s" "\\\$@"\\n' "\$REAL" > "\$BIN"
  elif [ -f "\$BIN" ] && ! grep -q "exec sudo" "\$BIN" 2>/dev/null; then
    rm -f "\$REAL"
    mv "\$BIN" "\$REAL"
    printf '#!/bin/bash\\nexec sudo "%s" "\\\$@"\\n' "\$REAL" > "\$BIN"
  fi
  if [ -f "\$BIN" ]; then
    chown root:wheel "\$BIN"
    chmod 755 "\$BIN"
  fi
  if [ -f "\$REAL" ]; then
    chown root:wheel "\$REAL"
    chmod 4755 "\$REAL"
  fi
  cat > /etc/sudoers.d/lux_core << 'SUDOERS'
${buildSudoersContent(canonicalRealCorePath).trimRight()}
SUDOERS
  chown root:wheel /etc/sudoers.d/lux_core
  chmod 0440 /etc/sudoers.d/lux_core
  if ! visudo -c -f /etc/sudoers.d/lux_core >/dev/null 2>&1; then
    rm -f /etc/sudoers.d/lux_core
    echo "sudoers validation failed; entry removed" >&2
    exit 1
  fi
fi
'''
          : '';

      final autostartBlock = enableAllUsersAutostart
          ? '''
mkdir -p /Library/LaunchAgents
install -o root -g wheel -m 644 ${_shSingleQuote(stagedPlist.path)} ${_shSingleQuote(macOsAllUsersLaunchAgentPath)}
'''
          : '''
rm -f ${_shSingleQuote(macOsAllUsersLaunchAgentPath)}
''';

      final scriptFile = File('${tempDir.path}/apply_policy.sh');
      final script = '''#!/bin/bash
set -e
mkdir -p ${_shSingleQuote(policyDir)}
chown root:wheel ${_shSingleQuote(policyDir)}
chmod 755 ${_shSingleQuote(policyDir)}
install -o root -g wheel -m 644 ${_shSingleQuote(stagedPolicy.path)} ${_shSingleQuote('$policyDir/policy.json')}
install -o root -g wheel -m 644 ${_shSingleQuote(stagedSeed.path)} ${_shSingleQuote('$policyDir/seed_config.json')}
$autostartBlock
$sudoersSetup
''';
      await scriptFile.writeAsString(script, flush: true);
      await Process.run('chmod', ['+x', scriptFile.path]);
      final res = await _runElevatedMacOsScript(
        scriptFile.path,
        'Lux needs administrator privileges to save shared PC policy for all users.',
      );
      appLog('POLICY', 'macOS apply policy ok=${res.ok} cancelled=${res.cancelled}');
      return res;
    }

    if (Platform.isWindows) {
      final inner = buildWindowsPolicyApplyInnerScript(
        stagedPolicyPath: stagedPolicy.path,
        stagedSeedPath: stagedSeed.path,
        enableAllUsersAutostart: enableAllUsersAutostart,
        executablePath: Platform.resolvedExecutable,
      );
      final res = await _runElevatedPowerShell(inner);
      appLog('POLICY', 'Windows apply policy ok=${res.ok} cancelled=${res.cancelled}');
      return res;
    }

    return const PolicyWriteResult(
      ok: false,
      error: 'Machine policy writer is only supported on macOS and Windows.',
    );
  } catch (e) {
    return PolicyWriteResult(ok: false, error: e.toString());
  } finally {
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

/// Removes the machine-wide `policy.json`, `seed_config.json`, and global
/// all-users autostart entry via an OS-authenticated administrator prompt.
Future<PolicyWriteResult> removeMachinePolicyAsAdmin() async {
  final tempDir = Directory.systemTemp.createTempSync('lux_policy_rm_');
  try {
    if (Platform.isMacOS) {
      final scriptFile = File('${tempDir.path}/remove_policy.sh');
      final script = '''#!/bin/bash
set -e
rm -f ${_shSingleQuote(machinePolicyPath(isWindows: false, isMacOS: true))}
rm -f ${_shSingleQuote(machineSeedConfigPath(isWindows: false, isMacOS: true))}
rm -f ${_shSingleQuote(macOsAllUsersLaunchAgentPath)}
''';
      await scriptFile.writeAsString(script, flush: true);
      await Process.run('chmod', ['+x', scriptFile.path]);
      final res = await _runElevatedMacOsScript(
        scriptFile.path,
        'Lux needs administrator privileges to remove the shared PC policy.',
      );
      appLog('POLICY', 'macOS remove policy ok=${res.ok} cancelled=${res.cancelled}');
      return res;
    }

    if (Platform.isWindows) {
      final res = await _runElevatedPowerShell(buildWindowsPolicyRemoveInnerScript());
      appLog('POLICY', 'Windows remove policy ok=${res.ok} cancelled=${res.cancelled}');
      return res;
    }

    return const PolicyWriteResult(
      ok: false,
      error: 'Machine policy writer is only supported on macOS and Windows.',
    );
  } catch (e) {
    return PolicyWriteResult(ok: false, error: e.toString());
  } finally {
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}
