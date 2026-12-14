import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_config.dart';
import 'package:lux/util/cert_trust.dart';
import 'package:lux/util/proxy_env.dart';

void main() {
  group('CertTrust Tests', () {
    test('extractCertThumbprintSha1 extracts uppercase SHA-1 thumbprint', () {
      // Dummy valid base64 payload
      const testPem = '''
-----BEGIN CERTIFICATE-----
MIIBtzCCAVygAwIBAgIUQ1234567890wDQYJKoZIhvcNAQELBQAwFzEVMBMGA1UE
AwwMTHV4IFRlc3QgQ0EwHhcNMjYxMTE1MDAwMDAwWhcNMjcxMTE1MDAwMDAwWjAX
MRUwEwYDVQQDDAxMdXggVGVzdCBDQTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCC
AQoCggEBAL0=
-----END CERTIFICATE-----
''';
      final thumbprint = extractCertThumbprintSha1(testPem);
      expect(thumbprint, isNotNull);
      expect(thumbprint!.length, equals(40));
      expect(thumbprint, equals(thumbprint.toUpperCase()));
    });

    test('extractCertThumbprintSha1 handles empty or malformed PEM gracefully', () {
      expect(extractCertThumbprintSha1(''), isNull);
      expect(extractCertThumbprintSha1('invalid pem data'), isNull);
    });

    test('extractCertThumbprintSha1 handles multi-cert PEM bundles cleanly', () {
      const cert1 = '''-----BEGIN CERTIFICATE-----
AQIDBAUGBwg=
-----END CERTIFICATE-----''';
      const cert2 = '''-----BEGIN CERTIFICATE-----
CQoLDA0ODxA=
-----END CERTIFICATE-----''';
      const bundle = '$cert1\n$cert2\n';

      final parts = splitPemCertificates(bundle);
      expect(parts, hasLength(2));

      final all = extractAllCertThumbprintsSha1(bundle);
      expect(all, hasLength(2));
      expect(all[0], equals(extractCertThumbprintSha1(cert1)));
      expect(all[1], equals(extractCertThumbprintSha1(cert2)));
      expect(all[0], isNot(equals(all[1])));
      // Default thumbprint for a chain bundle is the last cert (root CA).
      expect(extractCertThumbprintSha1(bundle), equals(all[1]));
    });

    test('fetchRootCaPem returns null for invalid host without throwing', () async {
      final res = await fetchRootCaPem('127.0.0.1:59999');
      expect(res, isNull);
    });

    test('isCertInSystemStore rejects untrusted self-signed CA on macOS', () async {
      if (!Platform.isMacOS) return;
      final dir = await Directory.systemTemp.createTemp('lux_cert_test_');
      try {
        final keyPath = '${dir.path}/ca.key';
        final pemPath = '${dir.path}/ca.pem';
        final gen = await Process.run('/usr/bin/openssl', [
          'req',
          '-x509',
          '-newkey',
          'rsa:2048',
          '-nodes',
          '-keyout',
          keyPath,
          '-out',
          pemPath,
          '-days',
          '1',
          '-subj',
          '/CN=Lux Ephemeral Untrusted Test CA',
          '-addext',
          'basicConstraints=critical,CA:TRUE',
        ]);
        expect(gen.exitCode, equals(0), reason: 'openssl stderr: ${gen.stderr}');
        final untrustedPem = await File(pemPath).readAsString();
        expect(await isCertInSystemStore(pem: untrustedPem), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });


  group('Runtime & Node.js CA Trust Tests', () {
    test('requiredCaEnvKeys and allCaEnvKeys include Node, Python, curl, Antigravity, Deno, AWS', () {
      expect(requiredCaEnvKeys, containsAll([
        'NODE_EXTRA_CA_CERTS',
        'SSL_CERT_FILE',
        'REQUESTS_CA_BUNDLE',
        'CURL_CA_BUNDLE',
        'AGY_CA_CERT',
      ]));
      expect(allCaEnvKeys, containsAll([
        ...requiredCaEnvKeys,
        'AGY_LLM_GATEWAY_CA_CERT',
        'DENO_CERT',
        'AWS_CA_BUNDLE',
      ]));
    });

    test('CertCheckResult parses system & runtime trust diagnostics accurately', () {
      final res = CertCheckResult.fromJson({
        'intercepted': false,
        'bumpDetected': true,
        'systemTrusted': true,
        'nodeBundleTrusted': false,
        'runtimeEnvReady': false,
        'missingEnvVars': ['NODE_EXTRA_CA_CERTS', 'SSL_CERT_FILE'],
        'runtimeTrustIssue':
            'Proxy CA missing from Node.js/Electron trust bundle and env vars not configured (NODE_EXTRA_CA_CERTS, SSL_CERT_FILE)',
        'issuer': 'O=Acme Corp, CN=Acme Proxy CA',
      });
      expect(res.intercepted, isFalse);
      expect(res.bumpDetected, isTrue);
      expect(res.systemTrusted, isTrue);
      expect(res.nodeBundleTrusted, isFalse);
      expect(res.runtimeEnvReady, isFalse);
      expect(res.missingEnvVars, equals(['NODE_EXTRA_CA_CERTS', 'SSL_CERT_FILE']));
      expect(res.needsRuntimeRepair, isTrue);

      final untrusted = CertCheckResult.fromJson({
        'intercepted': true,
        'bumpDetected': true,
      });
      expect(untrusted.systemTrusted, isFalse);
      expect(untrusted.needsRuntimeRepair, isFalse);
    });

    test('buildWindowsSetEnvScript and buildWindowsGetEnvScript batch cleanly', () {
      final setScript = buildWindowsSetEnvScript({
        'NODE_EXTRA_CA_CERTS': r"C:\Users\Alice's\lux\proxy_ca_bundle.pem",
        'HTTP_PROXY': null,
      });
      expect(setScript, contains("\$ErrorActionPreference = 'Stop';"));
      expect(
        setScript,
        contains(r"'NODE_EXTRA_CA_CERTS','C:\Users\Alice''s\lux\proxy_ca_bundle.pem'"),
      );
      expect(setScript, contains("'HTTP_PROXY',\$null"));

      final getScript = buildWindowsGetEnvScript(requiredCaEnvKeys);
      for (final k in requiredCaEnvKeys) {
        expect(getScript, contains("'$k'"));
      }
      expect(getScript, contains('"User"'));
      expect(getScript, contains('"Machine"'));
    });
  });
}
