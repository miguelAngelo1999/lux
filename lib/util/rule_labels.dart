/// Shared helper for turning raw rule-mode IDs from `lux_core` into clean,
/// human-readable, localizable display labels across the UI.
library;

/// Canonical English source strings for built-in rule mode IDs.
const Map<String, String> _builtInRuleLabelKeys = {
  'custom_rules': 'Custom Rules',
  'proxy_all': 'Proxy All',
  'bypass_all': 'Bypass All',
  'bypass_except_proxy': 'Bypass (keep proxy rules)',
  'bypass_cn': 'Bypass CN',
  'proxy_gfw': 'Proxy GFW',
  'direct': 'Direct',
};

/// Returns a human-readable, optionally translated display name for [ruleId].
///
/// - Built-in IDs (e.g. `custom_rules`, `proxy_all`, `bypass_all`,
///   `bypass_cn`, `proxy_gfw`, `direct`, `bypass_except_proxy`) map to their
///   canonical English key and are passed through [translate] when supplied.
/// - Unknown `snake_case` / `kebab-case` IDs are converted to Title Case so raw
///   machine identifiers never leak into badges, dropdowns, tooltips, or menus.
String formatRuleDisplayName(
  String ruleId, {
  String Function(String)? translate,
}) {
  final trimmed = ruleId.trim();
  if (trimmed.isEmpty) return '';

  final tr = translate ?? _identity;
  final canonicalKey = _builtInRuleLabelKeys[trimmed.toLowerCase()];
  if (canonicalKey != null) {
    return tr(canonicalKey);
  }

  return _humanizeIdentifier(trimmed);
}

String _identity(String value) => value;

String _humanizeIdentifier(String raw) {
  final words = raw
      .split(RegExp(r'[_\-\s]+'))
      .where((w) => w.isNotEmpty)
      .map((w) {
    final lower = w.toLowerCase();
    // Preserve well-known uppercase acronyms when humanizing unknown IDs.
    switch (lower) {
      case 'cn':
      case 'gfw':
      case 'dns':
      case 'ip':
      case 'lan':
      case 'pac':
      case 'tun':
      case 'url':
      case 'vpn':
        return lower.toUpperCase();
      default:
        return '${lower[0].toUpperCase()}${lower.substring(1)}';
    }
  }).toList();
  return words.join(' ');
}
