import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lux/theme.dart';

/// Compact dual-series traffic sparkline rendered inside the sidebar speed
/// capsule. Wrapped in a [RepaintBoundary] so second-by-second sample updates
/// never repaint neighboring navigation items.
class LuxTrafficSparkline extends StatelessWidget {
  final List<double> downSamples;
  final List<double> upSamples;
  final bool showGradient;
  final double height;

  const LuxTrafficSparkline({
    super.key,
    required this.downSamples,
    required this.upSamples,
    this.showGradient = true,
    this.height = 18,
  });

  @override
  Widget build(BuildContext context) {
    final tokens = LuxTokens.of(context);
    return RepaintBoundary(
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(
          painter: _TrafficSparklinePainter(
            downSamples: downSamples,
            upSamples: upSamples,
            downColor: tokens.emerald,
            upColor: tokens.cobalt.withValues(alpha: 0.6),
            baselineColor: tokens.hairline,
            showGradient: showGradient,
          ),
        ),
      ),
    );
  }
}

class _TrafficSparklinePainter extends CustomPainter {
  final List<double> downSamples;
  final List<double> upSamples;
  final Color downColor;
  final Color upColor;
  final Color baselineColor;
  final bool showGradient;

  late final Paint _baselinePaint = Paint()
    ..color = baselineColor
    ..strokeWidth = 0.75;
  late final Paint _upPaint = Paint()
    ..color = upColor
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  late final Paint _downPaint = Paint()
    ..color = downColor
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.35
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  Paint? _fillPaint;

  Size? _cachedSize;
  Path? _cachedUpPath;
  Path? _cachedDownPath;
  Path? _cachedFillPath;

  _TrafficSparklinePainter({
    required this.downSamples,
    required this.upSamples,
    required this.downColor,
    required this.upColor,
    required this.baselineColor,
    required this.showGradient,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 2 || size.height <= 2) return;

    final baseY = size.height - 1.0;
    canvas.drawLine(Offset(0, baseY), Offset(size.width, baseY), _baselinePaint);

    if (_cachedSize != size) {
      _cachedSize = size;
      _cachedUpPath = null;
      _cachedDownPath = null;
      _cachedFillPath = null;
      _fillPaint = null;

      final peak = _findPeak(downSamples, upSamples);
      if (peak > 0) {
        // Minimum 4 KB/s scale keeps tiny idle background keepalives calm
        // instead of pegging the graph to 100%.
        final scaleMax = math.max(peak, 4096.0);
        final usableHeight = size.height - 2.5;

        if (upSamples.isNotEmpty) {
          _cachedUpPath =
              _buildSmoothPath(upSamples, size.width, usableHeight, scaleMax);
        }

        if (downSamples.isNotEmpty) {
          final downPath =
              _buildSmoothPath(downSamples, size.width, usableHeight, scaleMax);
          _cachedDownPath = downPath;
          if (showGradient) {
            _cachedFillPath = Path.from(downPath)
              ..lineTo(size.width, baseY)
              ..lineTo(_startXFor(downSamples.length, size.width), baseY)
              ..close();
            _fillPaint = Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  downColor.withValues(alpha: 0.22),
                  downColor.withValues(alpha: 0.0),
                ],
              ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
          }
        }
      }
    }

    final upPath = _cachedUpPath;
    if (upPath != null) {
      canvas.drawPath(upPath, _upPaint);
    }

    final downPath = _cachedDownPath;
    if (downPath != null) {
      final fillPath = _cachedFillPath;
      final fillPaint = _fillPaint;
      if (fillPath != null && fillPaint != null) {
        canvas.drawPath(fillPath, fillPaint);
      }
      canvas.drawPath(downPath, _downPaint);
    }
  }

  static double _findPeak(List<double> a, List<double> b) {
    var peak = 0.0;
    for (final v in a) {
      if (v > peak) peak = v;
    }
    for (final v in b) {
      if (v > peak) peak = v;
    }
    return peak;
  }

  static double _startXFor(int count, double width) {
    if (count <= 1) return 0;
    const maxSlots = 28;
    final usedWidth = count >= maxSlots ? width : width * (count - 1) / (maxSlots - 1);
    return width - usedWidth;
  }

  static Path _buildSmoothPath(
    List<double> samples,
    double width,
    double usableHeight,
    double scaleMax,
  ) {
    final path = Path();
    if (samples.length == 1) {
      final y = (1.0 - (samples[0] / scaleMax).clamp(0.0, 1.0)) * usableHeight + 1.0;
      path.moveTo(0, y);
      path.lineTo(width, y);
      return path;
    }

    const maxSlots = 28;
    final n = samples.length;
    final startX = _startXFor(n, width);
    final span = width - startX;
    final points = <Offset>[];
    for (var i = 0; i < n; i++) {
      final x = startX + (span * i / (maxSlots > 1 && n > 1 ? (n - 1) : 1));
      final norm = (samples[i] / scaleMax).clamp(0.0, 1.0);
      final y = (1.0 - norm) * usableHeight + 1.0;
      points.add(Offset(x, y));
    }

    path.moveTo(points[0].dx, points[0].dy);
    for (var i = 0; i < points.length - 1; i++) {
      final p0 = points[i];
      final p1 = points[i + 1];
      final mid = Offset((p0.dx + p1.dx) / 2, (p0.dy + p1.dy) / 2);
      path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
    }
    path.lineTo(points.last.dx, points.last.dy);
    return path;
  }

  @override
  bool shouldRepaint(covariant _TrafficSparklinePainter old) {
    if (old.downColor != downColor ||
        old.upColor != upColor ||
        old.baselineColor != baselineColor ||
        old.showGradient != showGradient) {
      return true;
    }
    if (identical(old.downSamples, downSamples) &&
        identical(old.upSamples, upSamples)) {
      return false;
    }
    if (old.downSamples.length != downSamples.length ||
        old.upSamples.length != upSamples.length) {
      return true;
    }
    for (var i = 0; i < downSamples.length; i++) {
      if (old.downSamples[i] != downSamples[i]) return true;
    }
    for (var i = 0; i < upSamples.length; i++) {
      if (old.upSamples[i] != upSamples[i]) return true;
    }
    return false;
  }
}
