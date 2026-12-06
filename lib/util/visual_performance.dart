import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/widgets.dart';

/// User-facing visual effects setting persisted in `lux_prefs.json`.
enum VisualEffectsMode {
  auto,
  full,
  reduced;

  String toWire() {
    switch (this) {
      case VisualEffectsMode.auto:
        return 'auto';
      case VisualEffectsMode.full:
        return 'full';
      case VisualEffectsMode.reduced:
        return 'reduced';
    }
  }
}

VisualEffectsMode parseVisualEffectsMode(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'full':
      return VisualEffectsMode.full;
    case 'reduced':
      return VisualEffectsMode.reduced;
    case 'auto':
    default:
      return VisualEffectsMode.auto;
  }
}

/// Resolved runtime visual tier computed from [VisualEffectsMode] and
/// [HardwareVisualProfile].
enum VisualEffectsTier {
  full,
  balanced,
  reduced;

  bool get enableSparkline => this != VisualEffectsTier.reduced;
  bool get enableSparklineGradient => this == VisualEffectsTier.full;
  bool get enableStatusPulse => this == VisualEffectsTier.full;
  bool get enableGlowShadows => this != VisualEffectsTier.reduced;
  bool get enablePageTransitions => this != VisualEffectsTier.reduced;
  bool get enableScrollEdgeFade => this != VisualEffectsTier.reduced;
  bool get enableHoverHighlights => this != VisualEffectsTier.reduced;

  Duration get pageTransitionDuration {
    switch (this) {
      case VisualEffectsTier.full:
        return const Duration(milliseconds: 160);
      case VisualEffectsTier.balanced:
        return const Duration(milliseconds: 90);
      case VisualEffectsTier.reduced:
        return Duration.zero;
    }
  }

  Duration get microAnimationDuration =>
      this == VisualEffectsTier.reduced
          ? Duration.zero
          : const Duration(milliseconds: 140);
}

@immutable
class HardwareVisualProfile {
  final int? totalRamMb;
  final int cpuCores;
  final bool isLegacyOs;
  final bool disableWindowBlur;
  final bool reduceMotion;

  const HardwareVisualProfile({
    this.totalRamMb,
    this.cpuCores = 4,
    this.isLegacyOs = false,
    this.disableWindowBlur = false,
    this.reduceMotion = false,
  });

  HardwareVisualProfile copyWith({
    int? totalRamMb,
    int? cpuCores,
    bool? isLegacyOs,
    bool? disableWindowBlur,
    bool? reduceMotion,
  }) =>
      HardwareVisualProfile(
        totalRamMb: totalRamMb ?? this.totalRamMb,
        cpuCores: cpuCores ?? this.cpuCores,
        isLegacyOs: isLegacyOs ?? this.isLegacyOs,
        disableWindowBlur: disableWindowBlur ?? this.disableWindowBlur,
        reduceMotion: reduceMotion ?? this.reduceMotion,
      );

  String describeHardware({
    String singularCore = 'core',
    String pluralCores = 'cores',
  }) {
    final coresLabel = '$cpuCores ${cpuCores == 1 ? singularCore : pluralCores}';
    final ram = totalRamMb;
    if (ram != null && ram > 0) {
      final gb = (ram / 1024).round().clamp(1, 4096);
      return '$gb GB RAM · $coresLabel';
    }
    return coresLabel;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HardwareVisualProfile &&
        other.totalRamMb == totalRamMb &&
        other.cpuCores == cpuCores &&
        other.isLegacyOs == isLegacyOs &&
        other.disableWindowBlur == disableWindowBlur &&
        other.reduceMotion == reduceMotion;
  }

  @override
  int get hashCode =>
      Object.hash(totalRamMb, cpuCores, isLegacyOs, disableWindowBlur, reduceMotion);
}

/// Resolves the effective [VisualEffectsTier] given the user's mode preference
/// and detected host hardware / OS accessibility flags.
VisualEffectsTier resolveVisualEffectsTier({
  required VisualEffectsMode mode,
  required HardwareVisualProfile hardware,
}) {
  switch (mode) {
    case VisualEffectsMode.reduced:
      return VisualEffectsTier.reduced;
    case VisualEffectsMode.full:
      return VisualEffectsTier.full;
    case VisualEffectsMode.auto:
      if (hardware.reduceMotion || hardware.isLegacyOs) {
        return VisualEffectsTier.reduced;
      }
      final ramMb = hardware.totalRamMb;
      if ((ramMb != null && ramMb < 4096) || hardware.cpuCores <= 2) {
        return VisualEffectsTier.reduced;
      }
      if ((ramMb != null && ramMb < 7500) ||
          hardware.cpuCores < 4 ||
          hardware.disableWindowBlur) {
        return VisualEffectsTier.balanced;
      }
      return VisualEffectsTier.full;
  }
}

/// Probes host RAM, CPU core count, legacy OS version, and OS Reduce Motion
/// accessibility state. Never throws on sandboxed/unsupported environments.
Future<HardwareVisualProfile> probeHardwareVisualProfile({
  DeviceInfoPlugin? deviceInfo,
}) async {
  var cores = 4;
  try {
    final n = Platform.numberOfProcessors;
    if (n > 0) cores = n;
  } catch (_) {}

  var reduceMotion = false;
  try {
    reduceMotion = WidgetsBinding
        .instance.platformDispatcher.accessibilityFeatures.disableAnimations;
  } catch (_) {}

  int? totalRamMb;
  var isLegacyOs = false;
  final plugin = deviceInfo ?? DeviceInfoPlugin();

  try {
    if (Platform.isMacOS) {
      final info = await plugin.macOsInfo;
      if (info.memorySize > 0) {
        totalRamMb = info.memorySize ~/ (1024 * 1024);
      }
      if (info.activeCPUs > 0) {
        cores = info.activeCPUs;
      }
      if (info.majorVersion > 0 && info.majorVersion < 13) {
        isLegacyOs = true;
      }
    } else if (Platform.isWindows) {
      final info = await plugin.windowsInfo;
      if (info.systemMemoryInMegabytes > 0) {
        totalRamMb = info.systemMemoryInMegabytes;
      }
      if (info.numberOfCores > 0) {
        cores = info.numberOfCores;
      }
      if (info.majorVersion > 0 && info.majorVersion < 10) {
        isLegacyOs = true;
      }
    }
  } catch (_) {}

  return HardwareVisualProfile(
    totalRamMb: totalRamMb,
    cpuCores: cores,
    isLegacyOs: isLegacyOs,
    reduceMotion: reduceMotion,
  );
}
