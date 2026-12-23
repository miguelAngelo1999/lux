import 'package:flutter/material.dart';

/// Static status indicator dot with a soft glow halo when connected.
/// Keeps zero ongoing animation tickers in steady state so an idle window
/// never schedules continuous display-link redraws.
class LuxStatusPulseDot extends StatelessWidget {
  final bool active;
  final bool animate;
  final bool showGlow;
  final Color activeColor;
  final Color inactiveColor;
  final double size;

  /// Retained for API compatibility with existing callers/tests.
  /// Steady-state pulsing is intentionally disabled to keep idle CPU near 0%.
  @visibleForTesting
  static bool allowContinuousPulseInTests = false;

  const LuxStatusPulseDot({
    super.key,
    required this.active,
    required this.animate,
    required this.activeColor,
    required this.inactiveColor,
    this.showGlow = true,
    this.size = 6.0,
  });

  @override
  Widget build(BuildContext context) {
    final dotColor = active ? activeColor : inactiveColor;
    final haloColor = activeColor.withValues(alpha: 0.18);

    return RepaintBoundary(
      child: SizedBox(
        width: size + 4,
        height: size + 4,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            if (active && showGlow)
              Container(
                width: size + 4,
                height: size + 4,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: haloColor,
                ),
              ),
            Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotColor,
                boxShadow: active && showGlow
                    ? [
                        BoxShadow(
                          color: activeColor.withValues(alpha: 0.45),
                          blurRadius: 5,
                        ),
                      ]
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
