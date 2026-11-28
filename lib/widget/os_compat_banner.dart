import 'package:flutter/material.dart';
import 'package:lux/model/app.dart';
import 'package:lux/theme.dart';
import 'package:lux/util/t_text.dart';
import 'package:provider/provider.dart';

/// Builds a concise localized banner title for [compat], e.g.
/// `"Compatibility Mode — macOS 12 Monterey"` or `"Compatibility Mode — Windows 7"`.
String formatOsCompatTitle(OsCompatInfo compat, String languageCode) {
  final base = TranslationCache.translate('Compatibility Mode', languageCode);
  final osName = compat.osName.trim();
  if (osName.isEmpty) return base;
  return '$base — $osName';
}

/// Builds a concise localized summary of active legacy/fallback adaptations
/// for [compat].
String formatOsCompatSummary(OsCompatInfo compat, String languageCode) {
  final parts = <String>[];

  if (compat.autoAdaptedMode.isNotEmpty) {
    final modeLabel = _localizeProxyMode(compat.autoAdaptedMode, languageCode);
    parts.add(
      TranslationCache.translate(
        'Switched to {mode} mode automatically',
        languageCode,
      ).replaceAll('{mode}', modeLabel),
    );
  }
  if (compat.useLaunchAgent) {
    parts.add(
      TranslationCache.translate(
        'Using LaunchAgent for Auto Launch',
        languageCode,
      ),
    );
  }
  if (compat.disableWindowBlur) {
    parts.add(
      TranslationCache.translate(
        'Window translucency disabled for performance',
        languageCode,
      ),
    );
  }
  if (compat.isWindows7 && compat.autoAdaptedMode.isEmpty) {
    parts.add(
      TranslationCache.translate(
        'System Proxy mode recommended',
        languageCode,
      ),
    );
  }

  if (parts.isNotEmpty) {
    return parts.join(' · ');
  }
  if (compat.adaptationReasons.isNotEmpty) {
    return compat.adaptationReasons.join(' · ');
  }
  return TranslationCache.translate(
    'Legacy OS compatibility adaptations are active.',
    languageCode,
  );
}

String _localizeProxyMode(String mode, String languageCode) {
  switch (mode.toLowerCase()) {
    case 'system':
      return TranslationCache.translate('System Proxy', languageCode);
    case 'mixed':
      return TranslationCache.translate('Mixed', languageCode);
    case 'tun':
      return TranslationCache.translate('TUN', languageCode);
    default:
      return mode;
  }
}

/// Subtle, dismissible banner shown on legacy operating systems (e.g. macOS 12
/// Monterey, Intel Macs, Windows 7/8) or when Lux automatically adapts its
/// proxy mode at runtime (e.g. Wintun -> System Proxy fallback).
class OsCompatBanner extends StatelessWidget {
  const OsCompatBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final compat =
        context.select<AppStateModel, OsCompatInfo?>((m) => m.osCompat);
    final dismissed =
        context.select<AppStateModel, bool>((m) => m.osCompatBannerDismissed);
    final lang =
        context.select<AppStateModel, String>((m) => m.locale.languageCode);

    if (compat == null || !compat.shouldShowCompatNotice || dismissed) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final tokens = theme.extension<LuxTokens>() ??
        (isDark ? LuxTokens.dark : LuxTokens.light);

    final isAutoFallback = compat.autoAdaptedMode.isNotEmpty;
    final accent = isAutoFallback ? tokens.amber : tokens.cobalt;
    final bgColor = accent.withValues(alpha: isDark ? 0.13 : 0.08);
    final borderColor = accent.withValues(alpha: isDark ? 0.34 : 0.24);

    final title = formatOsCompatTitle(compat, lang);
    final summary = formatOsCompatSummary(compat, lang);

    return Container(
      key: const Key('os_compat_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: bgColor,
        border: Border(bottom: BorderSide(color: borderColor, width: 0.75)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            isAutoFallback ? Icons.tune_rounded : Icons.info_outline_rounded,
            size: 16,
            color: accent,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
                const SizedBox(height: 1.5),
                Text(
                  summary,
                  style: TextStyle(
                    fontSize: 11,
                    color: tokens.textSecondary,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            key: const Key('os_compat_banner_dismiss_btn'),
            icon: Icon(Icons.close, size: 15, color: tokens.textMuted),
            tooltip: TranslationCache.translate('Dismiss', lang),
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
            onPressed: () {
              Provider.of<AppStateModel>(context, listen: false)
                  .dismissOsCompatBanner();
            },
          ),
        ],
      ),
    );
  }
}
