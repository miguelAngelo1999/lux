import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:lux/util/utils.dart';

/// Sets/clears the proxy environment variables that Node.js / Electron tools
/// (Antigravity, VS Code, Slack, npm, yarn, …) need in order to route through
/// lux and trust its proxy CA. These tools have their own network stack and
/// ignore the OS/WinINET system proxy, so they require HTTP_PROXY/HTTPS_PROXY
/// to be set explicitly, plus NODE_EXTRA_CA_CERTS for cert trust.
///
/// IMPORTANT: this must be invoked from EVERY path that starts/stops the core
/// (manual toggle, tray, auto-connect, watchdog restart, wake reconnect). That
/// is why it lives in CoreManager.start()/stop() and not in a single UI widget
/// — an earlier version only set these on the header toggle, so users who
/// auto-connected or used the tray never got them and Antigravity could not
/// connect.

const _proxyUrl = 'http://127.0.0.1:1090';
const _noProxy = 'localhost,127.0.0.1,::1,10.255.0.1,*.local';

const requiredCaEnvKeys = [
  'NODE_EXTRA_CA_CERTS',
  'SSL_CERT_FILE',
  'REQUESTS_CA_BUNDLE',
  'CURL_CA_BUNDLE',
];

const allCaEnvKeys = [
  ...requiredCaEnvKeys,
  'DENO_CERT',
  'AWS_CA_BUNDLE',
];

const _proxyRoutingEnvKeys = [
  'HTTP_PROXY',
  'HTTPS_PROXY',
  'ALL_PROXY',
  'http_proxy',
  'https_proxy',
  'all_proxy',
  'NO_PROXY',
  'no_proxy',
];

/// Apply proxy routing + CA env vars for the current platform. Safe to call repeatedly.
Future<void> applyProxyEnv() async {
  if (Platform.isMacOS) {
    await _applyMacOS();
  } else if (Platform.isWindows) {
    await _applyWindows();
  }
}

/// Apply ONLY CA trust env vars (without proxy routing vars) so tools trust the
/// CA bundle immediately after certificate installation, even before connecting.
Future<void> applyCaEnv() async {
  final ca = await _caBundlePath();
  if (ca == null) return;
  try {
    if (Platform.isMacOS) {
      await Future.wait([
        for (final key in allCaEnvKeys)
          Process.run('/bin/launchctl', ['setenv', key, ca]),
      ]);
    } else if (Platform.isWindows) {
      final vars = <String, String?>{for (final k in allCaEnvKeys) k: ca};
      await _runWindowsEnvScript(buildWindowsSetEnvScript(vars));
    }
  } catch (_) {}
}

/// Verifies whether `proxy_ca_bundle.pem` exists and all [requiredCaEnvKeys]
/// in the interactive user session point to it.
Future<({bool bundleExists, bool envReady, List<String> missingVars, String? bundlePath})>
    verifyCaEnvInUserSession() async {
  final ca = await _caBundlePath();
  if (ca == null) {
    return (
      bundleExists: false,
      envReady: false,
      missingVars: List<String>.from(requiredCaEnvKeys),
      bundlePath: null,
    );
  }
  final expectedNorm = _normalizePath(ca);
  final missing = <String>[];

  if (Platform.isMacOS) {
    final checks = await Future.wait([
      for (final key in requiredCaEnvKeys)
        Process.run('/bin/launchctl', ['getenv', key]).then(
          (res) {
            final actual = (res.stdout as String? ?? '').trim();
            final ok = res.exitCode == 0 &&
                actual.isNotEmpty &&
                _normalizePath(actual) == expectedNorm;
            return (key: key, ok: ok);
          },
          onError: (_) => (key: key, ok: false),
        ),
    ]);
    for (final c in checks) {
      if (!c.ok) missing.add(c.key);
    }
  } else if (Platform.isWindows) {
    try {
      final script = buildWindowsGetEnvScript(requiredCaEnvKeys);
      final res = await Process.run('powershell.exe', [
        '-noprofile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-command',
        script,
      ]);
      final map = <String, String>{};
      for (final rawLine in (res.stdout as String? ?? '').split('\n')) {
        final line = rawLine.trimRight();
        final idx = line.indexOf('=');
        if (idx > 0) {
          map[line.substring(0, idx).trim()] = line.substring(idx + 1).trim();
        }
      }
      for (final key in requiredCaEnvKeys) {
        final actual = map[key] ?? '';
        if (actual.isEmpty ||
            _normalizePath(actual).toLowerCase() != expectedNorm.toLowerCase()) {
          missing.add(key);
        }
      }
    } catch (_) {
      missing.addAll(requiredCaEnvKeys);
    }
  }

  return (
    bundleExists: true,
    envReady: missing.isEmpty,
    missingVars: missing,
    bundlePath: ca,
  );
}

String _normalizePath(String p) {
  var s = p.trim();
  while (s.length > 1 && (s.endsWith('/') || s.endsWith('\\'))) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// Clear the proxy routing env vars for the current platform while preserving
/// valid CA trust env vars when `proxy_ca_bundle.pem` exists.
Future<void> clearProxyEnv() async {
  if (Platform.isMacOS) {
    await _clearMacOS();
  } else if (Platform.isWindows) {
    await _clearWindows();
  }
}

/// SHA-256 of the CA bundle that Node/Electron/Go apps read, or null when the
/// file does not exist. Compared before and after the core (re)builds it on
/// connect: apps only read the bundle at launch, so a changed bundle means
/// already-running apps need a restart to trust the new certificates.
Future<String?> caBundleChecksum() async {
  final p = await _caBundlePath();
  if (p == null) return null;
  try {
    return sha256.convert(await File(p).readAsBytes()).toString();
  } catch (_) {
    return null;
  }
}

Future<String?> _caBundlePath() async {
  final homeDir = await getHomeDir();
  final sep = Platform.isWindows ? '\\' : '/';
  final p = '$homeDir${sep}proxy_ca_bundle.pem';
  final f = File(p);
  try {
    if (await f.exists() && await f.length() > 0) {
      return p;
    }
  } catch (_) {}
  return null;
}

// ── macOS: launchctl setenv (GUI-session scope) ──────────────────────────────

Future<void> _applyMacOS() async {
  final ca = await _caBundlePath();
  final vars = <String, String>{
    'HTTP_PROXY': _proxyUrl,
    'HTTPS_PROXY': _proxyUrl,
    'http_proxy': _proxyUrl,
    'https_proxy': _proxyUrl,
    'NO_PROXY': _noProxy,
    'no_proxy': _noProxy,
    // Point Node/Electron, OpenSSL/Go, Python requests, and curl at the
    // exported OS root bundle (system roots + user-trusted CAs + proxy/MITM CA).
    if (ca != null)
      for (final key in allCaEnvKeys) key: ca,
  };
  try {
    await Future.wait([
      for (final e in vars.entries)
        Process.run('/bin/launchctl', ['setenv', e.key, e.value]),
    ]);
  } catch (_) {}
}

Future<void> _clearMacOS() async {
  final ca = await _caBundlePath();
  final keys = <String>[
    ..._proxyRoutingEnvKeys,
    'NODE_TLS_REJECT_UNAUTHORIZED',
    'NODE_OPTIONS',
    if (ca == null) ...allCaEnvKeys,
  ];
  try {
    await Future.wait([
      for (final k in keys) Process.run('/bin/launchctl', ['unsetenv', k]),
    ]);
  } catch (_) {}
}

// ── Windows: persistent User-scope environment variables & WinINET refresh ───

typedef _InternetSetOptionNative = Int32 Function(
  Pointer<Void> hInternet,
  Uint32 dwOption,
  Pointer<Void> lpBuffer,
  Uint32 dwBufferLength,
);
typedef _InternetSetOptionDart = int Function(
  Pointer<Void> hInternet,
  int dwOption,
  Pointer<Void> lpBuffer,
  int dwBufferLength,
);

/// Notifies WinINET in the interactive user session (Session 1) that registry
/// proxy settings changed. Necessary when `lux_core.exe` runs inside Session 0
/// (`LuxCoreService` / LocalSystem) and writes to `HKEY_USERS\<SID>`, since
/// Session 0's `InternetSetOptionW` broadcast does not reach Session 1 browsers.
void notifyWindowsWinInetProxyChanged() {
  if (!Platform.isWindows) return;
  try {
    final wininet = DynamicLibrary.open('wininet.dll');
    final setOption = wininet.lookupFunction<_InternetSetOptionNative,
        _InternetSetOptionDart>('InternetSetOptionW');
    const internetOptionSettingsChanged = 39;
    const internetOptionRefresh = 37;
    setOption(nullptr, internetOptionSettingsChanged, nullptr, 0);
    setOption(nullptr, internetOptionRefresh, nullptr, 0);
  } catch (_) {}
}

String _psQuote(String value) => "'${value.replaceAll("'", "''")}'";

@visibleForTesting
String buildWindowsSetEnvScript(Map<String, String?> vars) {
  final buf = StringBuffer("\$ErrorActionPreference = 'Stop';\n");
  for (final e in vars.entries) {
    final valExpr = e.value == null ? r'$null' : _psQuote(e.value!);
    buf.writeln('[Environment]::SetEnvironmentVariable(${_psQuote(e.key)},$valExpr,"User");');
  }
  return buf.toString();
}

@visibleForTesting
String buildWindowsGetEnvScript(List<String> keys) {
  final buf = StringBuffer("\$ErrorActionPreference = 'SilentlyContinue';\n");
  for (final k in keys) {
    final qk = _psQuote(k);
    buf.writeln(
      '\$v=[Environment]::GetEnvironmentVariable($qk,"User"); '
      'if([string]::IsNullOrWhiteSpace(\$v)){ \$v=[Environment]::GetEnvironmentVariable($qk,"Machine") }; '
      'Write-Output "$k=\$v";',
    );
  }
  return buf.toString();
}

Future<void> _runWindowsEnvScript(String script) async {
  try {
    await Process.run('powershell.exe', [
      '-noprofile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-command',
      script,
    ]);
  } catch (_) {}
}

Future<void> _applyWindows() async {
  notifyWindowsWinInetProxyChanged();
  final ca = await _caBundlePath();
  final vars = <String, String?>{
    'HTTP_PROXY': _proxyUrl,
    'HTTPS_PROXY': _proxyUrl,
    'http_proxy': _proxyUrl,
    'https_proxy': _proxyUrl,
    'NO_PROXY': _noProxy,
    'no_proxy': _noProxy,
    if (ca != null)
      for (final key in allCaEnvKeys) key: ca,
  };
  await _runWindowsEnvScript(buildWindowsSetEnvScript(vars));
}

Future<void> _clearWindows() async {
  notifyWindowsWinInetProxyChanged();
  final ca = await _caBundlePath();
  final vars = <String, String?>{
    for (final k in _proxyRoutingEnvKeys) k: null,
    'NODE_TLS_REJECT_UNAUTHORIZED': null,
    'NODE_OPTIONS': null,
    if (ca == null)
      for (final k in allCaEnvKeys) k: null,
  };
  await _runWindowsEnvScript(buildWindowsSetEnvScript(vars));
}
