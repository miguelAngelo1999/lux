import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/util/cert_trust.dart';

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
}
