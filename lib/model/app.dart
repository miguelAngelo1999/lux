import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lux/core/policy_config.dart';
import 'package:lux/util/visual_performance.dart';
import 'package:lux/util/window_surface.dart';

/// Host OS capabilities and automatic legacy compatibility adaptations reported
/// by `lux_core`'s `GET /runtime-detail/compat` endpoint.
@immutable
class OsCompatInfo {
  final String goos;
  final String goarch;
  final String osName;
  final String osVersion;
  final int major;
  final int minor;
  final int build;
  final bool isLegacy;
  final bool isWindows7;
  final bool supportsUWP;
  final bool supportsModernPS;
  final bool disableWindowBlur;
  final bool useLaunchAgent;
  final String recommendedMode;
  final String autoAdaptedMode;
  final List<String> adaptationReasons;

  const OsCompatInfo({
    this.goos = '',
    this.goarch = '',
    this.osName = '',
    this.osVersion = '',
    this.major = 0,
    this.minor = 0,
    this.build = 0,
    this.isLegacy = false,
    this.isWindows7 = false,
    this.supportsUWP = false,
    this.supportsModernPS = false,
    this.disableWindowBlur = false,
    this.useLaunchAgent = false,
    this.recommendedMode = '',
    this.autoAdaptedMode = '',
    this.adaptationReasons = const [],
  });

  /// True when legacy compatibility adaptations or a runtime mode fallback
  /// (e.g. Wintun -> System Proxy on Windows 7) are active.
  bool get shouldShowCompatNotice => isLegacy || autoAdaptedMode.isNotEmpty;

  factory OsCompatInfo.fromJson(Map<String, dynamic> json) {
    final rawReasons = json['adaptationReasons'];
    final reasons = rawReasons is List
        ? List<String>.unmodifiable(
            rawReasons
                .map((e) => e?.toString().trim() ?? '')
                .where((s) => s.isNotEmpty),
          )
        : const <String>[];
    return OsCompatInfo(
      goos: json['goos'] as String? ?? '',
      goarch: json['goarch'] as String? ?? '',
      osName: json['osName'] as String? ?? '',
      osVersion: json['osVersion'] as String? ?? '',
      major: (json['major'] as num?)?.toInt() ?? 0,
      minor: (json['minor'] as num?)?.toInt() ?? 0,
      build: (json['build'] as num?)?.toInt() ?? 0,
      isLegacy: json['isLegacy'] == true,
      isWindows7: json['isWindows7'] == true,
      supportsUWP: json['supportsUWP'] == true,
      supportsModernPS: json['supportsModernPS'] == true,
      disableWindowBlur: json['disableWindowBlur'] == true,
      useLaunchAgent: json['useLaunchAgent'] == true,
      recommendedMode: json['recommendedMode'] as String? ?? '',
      autoAdaptedMode: json['autoAdaptedMode'] as String? ?? '',
      adaptationReasons: reasons,
    );
  }

  Map<String, dynamic> toJson() => {
        'goos': goos,
        'goarch': goarch,
        'osName': osName,
        'osVersion': osVersion,
        'major': major,
        'minor': minor,
        'build': build,
        'isLegacy': isLegacy,
        'isWindows7': isWindows7,
        'supportsUWP': supportsUWP,
        'supportsModernPS': supportsModernPS,
        'disableWindowBlur': disableWindowBlur,
        'useLaunchAgent': useLaunchAgent,
        'recommendedMode': recommendedMode,
        if (autoAdaptedMode.isNotEmpty) 'autoAdaptedMode': autoAdaptedMode,
        if (adaptationReasons.isNotEmpty)
          'adaptationReasons': adaptationReasons,
      };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is OsCompatInfo &&
        other.goos == goos &&
        other.goarch == goarch &&
        other.osName == osName &&
        other.osVersion == osVersion &&
        other.major == major &&
        other.minor == minor &&
        other.build == build &&
        other.isLegacy == isLegacy &&
        other.isWindows7 == isWindows7 &&
        other.supportsUWP == supportsUWP &&
        other.supportsModernPS == supportsModernPS &&
        other.disableWindowBlur == disableWindowBlur &&
        other.useLaunchAgent == useLaunchAgent &&
        other.recommendedMode == recommendedMode &&
        other.autoAdaptedMode == autoAdaptedMode &&
        listEquals(other.adaptationReasons, adaptationReasons);
  }

  @override
  int get hashCode => Object.hash(
        goos,
        goarch,
        osName,
        osVersion,
        major,
        minor,
        build,
        isLegacy,
        isWindows7,
        supportsUWP,
        supportsModernPS,
        disableWindowBlur,
        useLaunchAgent,
        recommendedMode,
        autoAdaptedMode,
        Object.hashAll(adaptationReasons),
      );
}

class AppStateModel extends ChangeNotifier {
  late ThemeMode _theme;
  late Locale _locale;
  WindowSurfaceTier _surfaceTier = WindowSurfaceTier.opaque;
  String _selectedProxyId = "";
  bool _isStarted = false;
  // Whether the user has intentionally started the core.
  // The watchdog only restarts when this is true, so a deliberate toggle-off
  // is respected and the app doesn't fight the user.
  bool userWantsRunning = false;
  // Set when Lux was paused automatically due to loss of network connectivity
  // (or woke up offline), so it auto-resumes when connectivity returns.
  bool _pausedForNoNetwork = false;
  bool get pausedForNoNetwork => _pausedForNoNetwork;
  set pausedForNoNetwork(bool value) {
    if (_pausedForNoNetwork == value) return;
    _pausedForNoNetwork = value;
    notifyListeners();
  }

  // Set when lux_core temporarily paused TUN + system proxy so the user can
  // complete a captive-portal Wi-Fi login. While true, the 30s watchdog checks
  // lux_core's live status before skipping so a stuck flag can never disable
  // recovery; manualStop() clears it immediately.
  bool _pausedForCaptivePortal = false;
  DateTime? captivePortalPausedAt;
  bool get pausedForCaptivePortal => _pausedForCaptivePortal;
  set pausedForCaptivePortal(bool value) {
    if (_pausedForCaptivePortal == value) return;
    _pausedForCaptivePortal = value;
    if (value) {
      captivePortalPausedAt ??= DateTime.now();
    } else {
      captivePortalPausedAt = null;
      _captivePortalUrl = null;
    }
    notifyListeners();
  }

  String? _captivePortalUrl;
  String? get captivePortalUrl => _captivePortalUrl;
  set captivePortalUrl(String? value) {
    final normalized = (value != null && value.isNotEmpty) ? value : null;
    if (_captivePortalUrl == normalized) return;
    _captivePortalUrl = normalized;
    notifyListeners();
  }

  // Windows only: true when one-time LuxCoreService admin setup was declined or
  // unavailable and lux_core is running non-elevated in System mode. Drives the
  // non-blocking Dashboard warning banner and Settings status row.
  bool _windowsLimitedMode = false;
  bool get windowsLimitedMode => _windowsLimitedMode;
  void updateWindowsLimitedMode(bool value) {
    if (_windowsLimitedMode == value) return;
    _windowsLimitedMode = value;
    notifyListeners();
  }

  // macOS only: true when one-time admin elevation was declined or could not be
  // satisfied (e.g. a standard non-admin account) and lux_core is running
  // non-elevated in System (Local Proxy) mode. Drives the non-blocking
  // Dashboard warning banner. Mirrors [windowsLimitedMode].
  bool _macosLimitedMode = false;
  bool get macosLimitedMode => _macosLimitedMode;
  void updateMacosLimitedMode(bool value) {
    if (_macosLimitedMode == value) return;
    _macosLimitedMode = value;
    notifyListeners();
  }

  // Legacy OS compatibility info reported by `GET /runtime-detail/compat`.
  // Drives the dismissible Dashboard compat banner and read-only Settings row.
  OsCompatInfo? _osCompat;
  OsCompatInfo? get osCompat => _osCompat;
  void updateOsCompat(OsCompatInfo? value) {
    final nextProfile = _hardwareProfile.copyWith(
      isLegacyOs: value?.isLegacy ?? false,
      disableWindowBlur: value?.disableWindowBlur ?? false,
    );
    if (_osCompat == value && nextProfile == _hardwareProfile) return;
    _osCompat = value;
    _hardwareProfile = nextProfile;
    notifyListeners();
  }

  bool _osCompatBannerDismissed = false;
  bool get osCompatBannerDismissed => _osCompatBannerDismissed;
  set osCompatBannerDismissed(bool value) {
    if (_osCompatBannerDismissed == value) return;
    _osCompatBannerDismissed = value;
    notifyListeners();
  }

  void dismissOsCompatBanner() {
    osCompatBannerDismissed = true;
  }

  // Machine-wide Community / Shared PC policy status reported by `GET /policy`
  // (or derived locally before core startup). Defaults to unmanaged so existing
  // single-user installs see zero behavioral change.
  PolicyStatus _policyStatus = PolicyStatus.unmanaged;
  PolicyStatus get policyStatus => _policyStatus;
  bool get isRestrictedStandardUser => _policyStatus.isRestricted;
  bool get isPolicyManaged => _policyStatus.managed;
  bool get isAdminAccount => _policyStatus.isAdmin;
  bool get allowProxySwitching =>
      !isRestrictedStandardUser || _policyStatus.policy.allowProxySwitching;
  bool get isQuitLocked =>
      isRestrictedStandardUser && _policyStatus.policy.lockQuit;

  void updatePolicyStatus(PolicyStatus status) {
    if (_policyStatus == status) return;
    _policyStatus = status;
    notifyListeners();
  }

  Locale get locale => _locale;
  ThemeMode get theme => _theme;
  WindowSurfaceTier get surfaceTier => _surfaceTier;
  String get selectedProxyId => _selectedProxyId;
  bool get isStarted => _isStarted;

  bool _advancedMode;
  bool get advancedMode => _advancedMode;

  VisualEffectsMode _visualEffectsMode;
  VisualEffectsMode get visualEffectsMode => _visualEffectsMode;

  HardwareVisualProfile _hardwareProfile =
      const HardwareVisualProfile(cpuCores: 4);
  HardwareVisualProfile get hardwareProfile => _hardwareProfile;

  VisualEffectsTier get visualTier => resolveVisualEffectsTier(
        mode: _visualEffectsMode,
        hardware: _hardwareProfile,
      );

  AppStateModel(
    this._theme,
    this._locale, {
    bool advancedMode = true,
    VisualEffectsMode visualEffectsMode = VisualEffectsMode.auto,
  })  : _advancedMode = advancedMode,
        _visualEffectsMode = visualEffectsMode;

  void updateVisualEffectsMode(VisualEffectsMode mode) {
    if (mode == _visualEffectsMode) return;
    _visualEffectsMode = mode;
    notifyListeners();
  }

  void updateHardwareProfile(HardwareVisualProfile profile) {
    final merged = profile.copyWith(
      isLegacyOs: profile.isLegacyOs || (_osCompat?.isLegacy ?? false),
      disableWindowBlur:
          profile.disableWindowBlur || (_osCompat?.disableWindowBlur ?? false),
    );
    if (merged == _hardwareProfile) return;
    _hardwareProfile = merged;
    notifyListeners();
  }

  void updateReduceMotion(bool reduceMotion) {
    if (_hardwareProfile.reduceMotion == reduceMotion) return;
    _hardwareProfile = _hardwareProfile.copyWith(reduceMotion: reduceMotion);
    notifyListeners();
  }

  void updateAdvancedMode(bool value) {
    if (_advancedMode == value) return;
    _advancedMode = value;
    notifyListeners();
  }

  void updateSurfaceTier(WindowSurfaceTier tier) {
    if (tier == _surfaceTier) return;
    _surfaceTier = tier;
    notifyListeners();
  }

  void updateTheme(ThemeMode newTheme) {
    _theme = newTheme;
    WindowSurfaceBridge.syncAppearance(newTheme);
    notifyListeners();
  }

  void updateLocale(Locale newLocale) {
    _locale = newLocale;
    notifyListeners();
  }

  void updateIsStarted(bool newIsStarted) {
    if (newIsStarted == _isStarted) {
      return;
    }
    _isStarted = newIsStarted;
    notifyListeners();
  }

  void updateSelectedProxyId(String newSelectedProxyId) {
    if (newSelectedProxyId == _selectedProxyId) {
      return;
    }
    _selectedProxyId = newSelectedProxyId;
    notifyListeners();
  }

  // Bumped whenever the proxy list changes (add/import/delete) from anywhere
  // in the UI. The proxies page listens and re-fetches so a proxy added from
  // the header bar shows immediately without switching pages.
  int _proxyListRevision = 0;
  int get proxyListRevision => _proxyListRevision;

  void bumpProxyList() {
    _proxyListRevision++;
    notifyListeners();
  }
}
