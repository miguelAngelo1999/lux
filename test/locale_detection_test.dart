import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lux/util/utils.dart';

void main() {
  group('OS locale auto-detection', () {
    test('system preference adapts to supported OS locales', () {
      expect(
        convertLocale('system', systemLocaleOverride: 'pt_BR'),
        const Locale('pt'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'pt-PT'),
        const Locale('pt'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'es_ES'),
        const Locale('es'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'es-419'),
        const Locale('es'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'it_IT'),
        const Locale('it'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'zh_CN'),
        const Locale('zh'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'zh-Hans-CN'),
        const Locale('zh'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'fil_PH'),
        const Locale('fil'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'tl_PH'),
        const Locale('fil'),
      );
    });

    test('system preference falls back to English for unsupported OS locales', () {
      expect(
        convertLocale('system', systemLocaleOverride: 'fr_FR'),
        const Locale('en'),
      );
      expect(
        convertLocale('system', systemLocaleOverride: 'de_DE'),
        const Locale('en'),
      );
      expect(
        convertLocale('', systemLocaleOverride: 'pt_BR'),
        const Locale('pt'),
      );
    });

    test('explicit preference overrides OS locale', () {
      expect(
        convertLocale('en', systemLocaleOverride: 'pt_BR'),
        const Locale('en'),
      );
      expect(
        convertLocale('pt', systemLocaleOverride: 'en_US'),
        const Locale('pt'),
      );
      expect(
        convertLocale('es', systemLocaleOverride: 'en_US'),
        const Locale('es'),
      );
      expect(
        convertLocale('it', systemLocaleOverride: 'en_US'),
        const Locale('it'),
      );
      expect(
        convertLocale('fil', systemLocaleOverride: 'en_US'),
        const Locale('fil'),
      );
      expect(
        convertLocale('zh-CN', systemLocaleOverride: 'en_US'),
        const Locale('zh'),
      );
    });

    test('resolveLanguageCode returns concrete code for tray and UI', () {
      expect(
        resolveLanguageCode('system', systemLocaleOverride: 'pt_BR'),
        'pt',
      );
      expect(
        resolveLanguageCode('system', systemLocaleOverride: 'ja_JP'),
        'en',
      );
    });
  });
}
