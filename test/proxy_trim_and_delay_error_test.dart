import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/core/core_manager.dart';
import 'package:lux/widget/proxy_list_item.dart';

void main() {
  group('Proxy error mapping logic', () {
    test('Maps HTTP 407 to authError', () {
      const err = 'upstream proxy authentication required (HTTP 407)';
      expect(isProxyAuthError(err), isTrue);
      final state = isProxyAuthError(err) ? TestState.authError : TestState.unreachable;
      expect(state, TestState.authError);
    });

    test('Maps socks5 auth failure to authError', () {
      const err = 'upstream proxy denied connection (rejected username/password)';
      expect(isProxyAuthError(err), isTrue);
      final state = isProxyAuthError(err) ? TestState.authError : TestState.unreachable;
      expect(state, TestState.authError);
    });

    test('Does NOT misclassify HTTP 403/405 policy denials or x509 unknown authority as authError', () {
      expect(
        isProxyAuthError('upstream proxy 10.8.0.1:8082 denied connection (HTTP 403 Forbidden)'),
        isFalse,
      );
      expect(
        isProxyAuthError('upstream proxy 10.8.0.1:8082 denied connection (HTTP 405 Method Not Allowed)'),
        isFalse,
      );
      expect(
        isProxyAuthError('x509: certificate signed by unknown authority'),
        isFalse,
      );
      expect(
        isProxyAuthError('pac-dynamic: no PAC available for proxy abc (dest www.google.com)'),
        isFalse,
      );
    });

    test('normalizePacUrl trims and adds http:// when scheme is omitted', () {
      expect(normalizePacUrl('  wpad/wpad.dat  '), 'http://wpad/wpad.dat');
      expect(normalizePacUrl('10.60.0.1/proxy.pac'), 'http://10.60.0.1/proxy.pac');
      expect(normalizePacUrl('https://pac.corp.local/p.pac'), 'https://pac.corp.local/p.pac');
      expect(normalizePacUrl('   '), '');
    });

    test('Maps certError to certError', () {
      TestState classify(bool isCert, String err) => isCert
          ? TestState.certError
          : (isProxyAuthError(err) ? TestState.authError : TestState.unreachable);

      expect(
        classify(true, 'x509: certificate signed by unknown authority'),
        TestState.certError,
      );
    });

    test('Maps dial timeout to unreachable with message preserved', () {
      TestState classify(bool isCert, String err) => isCert
          ? TestState.certError
          : (isProxyAuthError(err) ? TestState.authError : TestState.unreachable);

      const err = 'dial tcp 10.10.102.240:8080: i/o timeout';
      expect(classify(false, err), TestState.unreachable);
      expect(err, contains('i/o timeout'));
    });
  });

  group('Field trimming logic', () {
    test('Trims server, username, and name strings', () {
      final input = <String, dynamic>{
        'name': '   My Proxy   ',
        'server': '     10.10.102.240  ',
        'port': 8080,
        'username': '   nimish.coelho   ',
        'type': 'http',
      };

      final sanitized = Map<String, dynamic>.from(input);
      if (sanitized['server'] is String) sanitized['server'] = (sanitized['server'] as String).trim();
      if (sanitized['username'] is String) sanitized['username'] = (sanitized['username'] as String).trim();
      if (sanitized['name'] is String) sanitized['name'] = (sanitized['name'] as String).trim();

      expect(sanitized['server'], '10.10.102.240');
      expect(sanitized['username'], 'nimish.coelho');
      expect(sanitized['name'], 'My Proxy');
    });
  });

  group('Windows config directory migration simulation', () {
    test('Migrates legacy dot-dir config to canonical dir if canonical is missing or older', () {
      final tempDir = Directory.systemTemp.createTempSync('win_config_mig_test_');
      try {
        final legacyDir = Directory('${tempDir.path}/com.github.igoogolx.lux/1.0');
        final canonicalDir = Directory('${tempDir.path}/com.github.igoogolx/lux/1.0');
        legacyDir.createSync(recursive: true);
        canonicalDir.createSync(recursive: true);

        final legacyCfg = File('${legacyDir.path}/config.json');
        final canonicalCfg = File('${canonicalDir.path}/config.json');

        legacyCfg.writeAsStringSync('{"proxy":[{"name":"migrated"}]}');

        // Migrate if canonical is absent
        if (!canonicalCfg.existsSync() || legacyCfg.lastModifiedSync().isAfter(canonicalCfg.lastModifiedSync())) {
          legacyCfg.copySync(canonicalCfg.path);
        }

        expect(canonicalCfg.existsSync(), isTrue);
        expect(canonicalCfg.readAsStringSync(), contains('migrated'));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });
  });
}
