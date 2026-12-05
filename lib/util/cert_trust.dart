import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

class CertTrustException implements Exception {
  final String message;
  CertTrustException(this.message);
  @override
  String toString() => message;
}

final _pemCertRegex = RegExp(
  r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----',
);

/// Splits a PEM string (single cert or multi-cert bundle) into individual
/// canonical PEM certificate blocks.
List<String> splitPemCertificates(String pem) {
  final matches = _pemCertRegex.allMatches(pem);
  final out = <String>[];
  for (final m in matches) {
    final body = (m.group(1) ?? '').replaceAll(RegExp(r'\s+'), '');
    if (body.isEmpty) continue;
    final chunked =
        RegExp(r'.{1,64}').allMatches(body).map((c) => c.group(0)!).join('\n');
    out.add('-----BEGIN CERTIFICATE-----\n$chunked\n-----END CERTIFICATE-----\n');
  }
  return out;
}

/// Decodes every certificate in a PEM string (single or bundle) into raw DER
/// byte arrays. Invalid blocks are skipped.
List<List<int>> decodePemCertificatesDer(String pem) {
  final out = <List<int>>[];
  final matches = _pemCertRegex.allMatches(pem);
  for (final m in matches) {
    final body = (m.group(1) ?? '').replaceAll(RegExp(r'\s+'), '');
    if (body.isEmpty) continue;
    try {
      out.add(base64Decode(body));
    } catch (_) {}
  }
  if (out.isEmpty) {
    // Fallback for raw base64 without PEM headers
    try {
      final raw = pem
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && !l.startsWith('-----'))
          .join('');
      if (raw.isNotEmpty) {
        out.add(base64Decode(raw));
      }
    } catch (_) {}
  }
  return out;
}

/// Extracts uppercase hexadecimal SHA-1 thumbprints for every X.509 certificate
/// present in [pem] (handles both single certificates and multi-cert bundles).
List<String> extractAllCertThumbprintsSha1(String pem) {
  return decodePemCertificatesDer(pem)
      .map((bytes) => sha1.convert(bytes).toString().toUpperCase())
      .toList();
}

/// Extracts the 40-character uppercase hexadecimal SHA-1 thumbprint of an X.509
/// certificate from its PEM representation. For multi-certificate bundles
/// (e.g. intermediate + root), returns the last certificate's thumbprint
/// (typically the root CA).
String? extractCertThumbprintSha1(String pem) {
  final all = extractAllCertThumbprintsSha1(pem);
  if (all.isEmpty) return null;
  return all.last;
}

/// Directly fetches the CA certificate from the upstream proxy via plain HTTP,
/// explicitly disabling any HTTP proxy to avoid chicken-and-egg interception.
/// Primary: `http://<proxy_host>/root-ca`
/// Fallback: `http://<proxy_host>:9876/download/cas`
Future<String?> fetchRootCaPem(String proxyHost) async {
  var host = proxyHost.trim();
  if (host.contains(':')) {
    host = host.split(':').first;
  }
  if (host.isEmpty) return null;

  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..findProxy = (uri) => "DIRECT"; // Explicitly disable HTTP proxy

  final urls = [
    'http://$host/root-ca',
    'http://$host:9876/download/cas',
  ];

  for (final url in urls) {
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200) {
        final bytes = await resp.fold<List<int>>([], (p, e) => p..addAll(e));
        if (bytes.isNotEmpty) {
          final str = utf8.decode(bytes, allowMalformed: true);
          if (str.contains('-----BEGIN CERTIFICATE-----')) {
            client.close(force: true);
            return str;
          }
          // Raw DER bytes — encode as PEM
          final b64 = base64Encode(bytes);
          final chunked = RegExp(r'.{1,64}').allMatches(b64).map((m) => m.group(0)).join('\n');
          client.close(force: true);
          return '-----BEGIN CERTIFICATE-----\n$chunked\n-----END CERTIFICATE-----\n';
        }
      }
    } catch (e) {
      debugPrint('[CertTrust] Fetch from $url failed: $e');
    }
  }
  client.close(force: true);
  return null;
}

Future<bool> _isMacOSCertSslTrusted(String singleCertPem) async {
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final tmpFile = File('${Directory.systemTemp.path}/lux_verify_ca_$stamp.pem');
  File? rootTmpFile;
  try {
    await tmpFile.writeAsString(singleCertPem, flush: true);
    final sslRes = await Process.run('/usr/bin/security', [
      'verify-cert',
      '-c',
      tmpFile.path,
      '-p',
      'ssl',
      '-L',
    ]);
    if (sslRes.exitCode == 0) {
      return true;
    }

    // Non-self-signed intermediate CAs can fail -p ssl due to Apple's
    // 825-day leaf validity cap (OtherTrustValidityPeriod) even when
    // anchored to an SSL-trusted root.
    final basicRes = await Process.run('/usr/bin/security', [
      'verify-cert',
      '-c',
      tmpFile.path,
      '-p',
      'basic',
      '-P',
      '-L',
    ]);
    if (basicRes.exitCode != 0) {
      return false;
    }

    final chain = splitPemCertificates(basicRes.stdout as String? ?? '');
    if (chain.length >= 2) {
      final candidateThumb = extractCertThumbprintSha1(singleCertPem);
      final anchorThumb = extractCertThumbprintSha1(chain.last);
      if (anchorThumb == null || anchorThumb == candidateThumb) {
        return false;
      }
      rootTmpFile =
          File('${Directory.systemTemp.path}/lux_verify_root_$stamp.pem');
      await rootTmpFile.writeAsString(chain.last, flush: true);
      final anchorRes = await Process.run('/usr/bin/security', [
        'verify-cert',
        '-c',
        rootTmpFile.path,
        '-p',
        'ssl',
        '-L',
      ]);
      return anchorRes.exitCode == 0;
    }

    if (chain.length == 1) {
      final verboseRes = await Process.run('/usr/bin/security', [
        'verify-cert',
        '-v',
        '-c',
        tmpFile.path,
        '-p',
        'ssl',
        '-L',
      ]);
      final combined =
          '${verboseRes.stdout ?? ''}\n${verboseRes.stderr ?? ''}';
      return combined.contains('OtherTrustValidityPeriod') &&
          !combined.contains('CSSMERR_TP_NOT_TRUSTED');
    }

    return false;
  } finally {
    for (final f in [tmpFile, rootTmpFile]) {
      if (f == null) continue;
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}

Future<bool> _isMacOSDerCertSelfSigned(String cerPath) async {
  try {
    final res = await Process.run('/usr/bin/openssl', [
      'x509',
      '-inform',
      'DER',
      '-in',
      cerPath,
      '-noout',
      '-subject_hash',
      '-issuer_hash',
    ]);
    if (res.exitCode != 0) return true;
    final lines = (res.stdout as String? ?? '')
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.length >= 2) {
      return lines[0].toLowerCase() == lines[1].toLowerCase();
    }
  } catch (_) {}
  return true;
}

/// Clears any conflicting per-user Trust Settings overrides on macOS for certs
/// in [pem] that actually appear in the current user's exported trust list.
Future<void> clearMacOSUserCertOverrides(String pem) async {
  if (!Platform.isMacOS || pem.trim().isEmpty) return;
  final derCerts = decodePemCertificatesDer(pem);
  if (derCerts.isEmpty) return;

  final stamp = DateTime.now().microsecondsSinceEpoch;
  final plistFile =
      File('${Directory.systemTemp.path}/lux_user_trust_$stamp.plist');
  final tempFiles = <File>[plistFile];
  try {
    final exp = await Process.run('/usr/bin/security', [
      'trust-settings-export',
      plistFile.path,
    ]);
    if (exp.exitCode != 0 || !await plistFile.exists()) {
      return;
    }
    final xml = (await plistFile.readAsString()).toUpperCase();
    for (int i = 0; i < derCerts.length; i++) {
      final sha1Hex = sha1.convert(derCerts[i]).toString().toUpperCase();
      if (!xml.contains(sha1Hex)) continue;
      final cerFile =
          File('${Directory.systemTemp.path}/lux_clear_override_${stamp}_$i.cer');
      tempFiles.add(cerFile);
      await cerFile.writeAsBytes(derCerts[i], flush: true);
      await Process.run('/usr/bin/security', [
        'remove-trusted-cert',
        cerFile.path,
      ]);
    }
  } catch (e) {
    debugPrint('[CertTrust] clearMacOSUserCertOverrides note: $e');
  } finally {
    for (final f in tempFiles) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}

/// Checks whether the certificate (or all certificates of a PEM bundle) is
/// already installed and trusted in the system root store:
/// - Windows: Cert:\LocalMachine\Root
/// - macOS: /Library/Keychains/System.keychain (presence + SSL SecTrust verification)
Future<bool> isCertInSystemStore({String? pem, String? thumbprint}) async {
  final candidates = <String>[];
  if (thumbprint != null && thumbprint.isNotEmpty) {
    candidates.add(thumbprint.toUpperCase());
  } else if (pem != null && pem.isNotEmpty) {
    // Check in reverse order so the root CA (last in standard chain order) is checked first.
    candidates.addAll(extractAllCertThumbprintsSha1(pem).reversed);
  }
  if (candidates.isEmpty) return false;

  try {
    if (Platform.isWindows) {
      for (final sha1Hex in candidates) {
        // Try certutil.exe first — works identically on Windows 7 (PowerShell 2.0)
        // through Windows 11 and is much faster than spawning PowerShell.
        final cuRes = await Process.run('certutil.exe', [
          '-verifystore',
          'Root',
          sha1Hex,
        ]);
        if (cuRes.exitCode == 0) {
          return true;
        }
        final res = await Process.run('powershell.exe', [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          '@(Get-ChildItem Cert:\\LocalMachine\\Root | Where-Object { \$_.Thumbprint -eq "$sha1Hex" }).Count',
        ]);
        if (res.exitCode == 0) {
          final count = int.tryParse((res.stdout as String).trim()) ?? 0;
          if (count > 0) return true;
        }
      }
    } else if (Platform.isMacOS) {
      final res = await Process.run('/usr/bin/security', [
        'find-certificate',
        '-a',
        '-Z',
        '/Library/Keychains/System.keychain',
      ]);
      if (res.exitCode != 0) return false;
      final out = (res.stdout as String).toUpperCase();

      if (pem != null && pem.isNotEmpty && thumbprint == null) {
        final pemBlocks = splitPemCertificates(pem);
        final sha1List = extractAllCertThumbprintsSha1(pem);
        if (pemBlocks.isEmpty || sha1List.isEmpty) return false;
        for (final sha1Hex in sha1List) {
          if (!out.contains(sha1Hex)) return false;
        }
        for (final block in pemBlocks) {
          if (!await _isMacOSCertSslTrusted(block)) {
            return false;
          }
        }
        return true;
      }

      for (final sha1Hex in candidates) {
        if (out.contains(sha1Hex)) return true;
      }
    }
  } catch (e) {
    debugPrint('[CertTrust] Pre-check store error: $e');
  }
  return false;
}

/// Implements the elevated CLI installer method to trust one or more CA
/// certificates (including multi-cert PEM bundles) on Windows and macOS.
Future<void> trustProxyCertificate({
  required String proxyHost,
  String? pem,
}) async {
  var host = proxyHost.trim();
  if (host.contains(':')) {
    host = host.split(':').first;
  }

  // 1. Obtain CA PEM if not provided
  String? certPem = pem;
  if (certPem == null || certPem.trim().isEmpty) {
    certPem = await fetchRootCaPem(host);
  }
  if (certPem == null || certPem.trim().isEmpty) {
    throw CertTrustException(
      'Could not reach the proxy certificate endpoint at http://$host/root-ca. Verify your local network connection.',
    );
  }

  final derCerts = decodePemCertificatesDer(certPem);
  if (derCerts.isEmpty) {
    throw CertTrustException('Proxy returned invalid certificate data.');
  }
  final thumbprints = derCerts
      .map((b) => sha1.convert(b).toString().toUpperCase())
      .toList();

  // 2. Pre-check: if already installed in system root store, nothing to do
  if (await isCertInSystemStore(pem: certPem)) {
    debugPrint('[CertTrust] Pre-check: certificate ${thumbprints.last} already in system store');
    return;
  }

  // 3. Platform-specific trust installation
  final stamp = DateTime.now().millisecondsSinceEpoch;
  if (Platform.isWindows) {
    // Write each certificate individually as raw DER (.cer) so certutil.exe and
    // Import-Certificate reliably install every cert in a multi-cert CA bundle
    // on Windows 7 through Windows 11.
    final tempDir = Directory.systemTemp.path;
    final certFiles = <File>[];
    final scriptFile = File('$tempDir\\lux_trust_ca_$stamp.ps1');

    try {
      final psLines = <String>[
        '\$ErrorActionPreference = "Stop"',
      ];
      for (int i = 0; i < derCerts.length; i++) {
        final cerFile = File('$tempDir\\lux_upstream_ca_${stamp}_$i.cer');
        await cerFile.writeAsBytes(derCerts[i], flush: true);
        certFiles.add(cerFile);
        final escapedPath = cerFile.path.replaceAll("'", "''");
        psLines.add('''
& certutil.exe -addstore -f "Root" '$escapedPath' | Out-Null
if (\$LASTEXITCODE -ne 0) {
    Import-Certificate -FilePath '$escapedPath' -CertStoreLocation "Cert:\\LocalMachine\\Root" -ErrorAction Stop | Out-Null
}''');
      }
      await scriptFile.writeAsString(psLines.join('\n'), flush: true);

      final escapedScriptPath = scriptFile.path.replaceAll("'", "''");
      final res = await Process.run('powershell.exe', [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        "Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File','$escapedScriptPath') -Wait",
      ]);

      final stdout = (res.stdout as String? ?? '').toLowerCase();
      final stderr = (res.stderr as String? ?? '').toLowerCase();
      final combined = '$stdout\n$stderr';

      if (combined.contains('canceled by the user') ||
          combined.contains('cancelled by the user') ||
          combined.contains('operation was canceled')) {
        throw CertTrustException(
          'Administrative privileges are required to trust the proxy certificate. Please try again and accept the prompt.',
        );
      }

      // Verify certificate presence in store
      final verified = await isCertInSystemStore(pem: certPem);
      if (!verified) {
        throw CertTrustException(
          res.exitCode != 0
              ? 'Administrative privileges are required to trust the proxy certificate. Please try again and accept the prompt.'
              : 'Certificate could not be verified in the Windows Trusted Root store. Please try again.',
        );
      }
    } finally {
      for (final f in certFiles) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      try {
        if (await scriptFile.exists()) {
          await scriptFile.delete();
        }
      } catch (_) {}
    }
  } else if (Platform.isMacOS) {
    final certFiles = <File>[];
    final scriptFile =
        File('${Directory.systemTemp.path}/lux-trust-ca-$stamp.sh');
    try {
      final selfSignedFlags = <bool>[];
      for (int i = 0; i < derCerts.length; i++) {
        final cerFile =
            File('${Directory.systemTemp.path}/lux-upstream-ca-$stamp-$i.cer');
        await cerFile.writeAsBytes(derCerts[i], flush: true);
        certFiles.add(cerFile);
        selfSignedFlags.add(await _isMacOSDerCertSelfSigned(cerFile.path));
      }
      final hasSelfSigned = selfSignedFlags.any((v) => v);
      final scriptLines = <String>['set -e'];
      for (int i = 0; i < certFiles.length; i++) {
        final escaped = certFiles[i].path.replaceAll("'", "'\\''");
        scriptLines.add(
          "/usr/bin/security add-certificates -k /Library/Keychains/System.keychain '$escaped' >/dev/null 2>&1 || true",
        );
        if (selfSignedFlags[i]) {
          scriptLines.add(
            "/usr/bin/security remove-trusted-cert -d '$escaped' >/dev/null 2>&1 || true",
          );
          scriptLines.add(
            "/usr/bin/security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain '$escaped'",
          );
        } else if (!hasSelfSigned) {
          scriptLines.add(
            "/usr/bin/security remove-trusted-cert -d '$escaped' >/dev/null 2>&1 || true",
          );
          scriptLines.add(
            "/usr/bin/security add-trusted-cert -d -r trustAsRoot -k /Library/Keychains/System.keychain '$escaped'",
          );
        }
      }
      await scriptFile.writeAsString('${scriptLines.join('\n')}\n', flush: true);

      final shellCmd = "/bin/sh '${scriptFile.path.replaceAll("'", "'\\''")}'";
      final appleEscaped =
          shellCmd.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
      final res = await Process.run('/usr/bin/osascript', [
        '-e',
        'do shell script "$appleEscaped" with administrator privileges',
      ]);

      final err = (res.stderr as String? ?? '');
      if (res.exitCode != 0 ||
          err.contains('User canceled') ||
          err.contains('-128')) {
        throw CertTrustException(
          'Administrative privileges are required to trust the proxy certificate. Please try again and accept the prompt.',
        );
      }

      var verified = await isCertInSystemStore(pem: certPem);
      if (!verified) {
        await clearMacOSUserCertOverrides(certPem);
        verified = await isCertInSystemStore(pem: certPem);
      }
      if (!verified) {
        throw CertTrustException(
          'Certificate could not be verified as trusted in the macOS System Keychain. Please try again.',
        );
      }
    } finally {
      for (final f in certFiles) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      try {
        if (await scriptFile.exists()) await scriptFile.delete();
      } catch (_) {}
    }
  }
}
