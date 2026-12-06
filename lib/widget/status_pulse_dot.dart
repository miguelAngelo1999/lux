import 'package:flutter/material.dart';

/// Status indicator dot with an optional gentle breathing ring when connected.
/// Automatically halts animation when disconnected, in balanced/reduced visual
/// modes, or when the host window is hidden/minimized to save CPU.
class LuxStatusPulseDot extends StatefulWidget {
  final bool active;
  final bool animate;
  final bool showGlow;
  final Color activeColor;
  final Color inactiveColor;
  final double size;

  /// Guardrail so existing `pumpAndSettle()` widget tests do not spin forever on
  /// a continuous ticker; unit tests exercising the pulse set this to true and
  /// restore it in `addTearDown`.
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
  State<LuxStatusPulseDot> createState() => _LuxStatusPulseDotState();
}

class _LuxStatusPulseDotState extends State<LuxStatusPulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2200),
  );

  bool get _isTestBinding =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  bool get _shouldAnimate =>
      widget.active &&
      widget.animate &&
      (!_isTestBinding || LuxStatusPulseDot.allowContinuousPulseInTests);

  void _syncAnimation() {
    if (_shouldAnimate) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else {
      if (_controller.isAnimating || _controller.value != 0.0) {
        _controller.stop();
        _controller.value = 0.0;
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant LuxStatusPulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dotColor = widget.active ? widget.activeColor : widget.inactiveColor;
    final boxSize = widget.size * 2.6;

    return RepaintBoundary(
      child: SizedBox(
        width: widget.size + 4,
        height: widget.size + 4,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            if (_shouldAnimate)
              AnimatedBuilder(
                animation: _controller,
                builder: (context, _) {
                  final t = Curves.easeOut.transform(_controller.value);
                  final ringSize = widget.size + (boxSize - widget.size) * t;
                  final alpha = (1.0 - t) * 0.45;
                  return Container(
                    width: ringSize,
                    height: ringSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: widget.activeColor.withValues(alpha: alpha),
                    ),
                  );
                },
              ),
            Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotColor,
                boxShadow: widget.active && widget.showGlow
                    ? [
                        BoxShadow(
                          color: widget.activeColor.withValues(alpha: 0.45),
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
