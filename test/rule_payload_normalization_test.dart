import 'package:flutter_test/flutter_test.dart';
import 'package:lux/pages/rules_page.dart';

void main() {
  group('normalizeRulePayload', () {
    test('strips scheme, path, query, port, and trailing dot for DOMAIN rules',
        () {
      expect(
        normalizeRulePayload('DOMAIN', 'https://congregatio.info/'),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN', 'http://Congregatio.Info:8443/login?a=1'),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN', '  congregatio.info/path#frag  '),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN', 'congregatio.info:443'),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN', 'congregatio.info.'),
        'congregatio.info',
      );
    });

    test('strips leading wildcard and dots for DOMAIN-SUFFIX rules', () {
      expect(
        normalizeRulePayload('DOMAIN-SUFFIX', '*.congregatio.info'),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN-SUFFIX', '.congregatio.info.'),
        'congregatio.info',
      );
      expect(
        normalizeRulePayload('DOMAIN-SUFFIX', 'https://suporte.congregatio.info/tickets'),
        'suporte.congregatio.info',
      );
    });

    test('normalizes DNS-MAP domain without altering URL or REGEX rules', () {
      expect(
        normalizeRulePayload('DNS-MAP-DOMAIN', 'https://mail.congregatio.info/'),
        'mail.congregatio.info',
      );
      expect(
        normalizeRulePayload('URL-PREFIX', 'https://youtube.com/shorts/'),
        'https://youtube.com/shorts/',
      );
      expect(
        normalizeRulePayload('DOMAIN-REGEX', r'^ads\..*\.com$'),
        r'^ads\..*\.com$',
      );
    });
  });
}
