import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_timeline_geometry.dart';

class VerticalGridLinesPainter extends CustomPainter {
  VerticalGridLinesPainter({
    required this.geometry,
    required this.pan,
    required this.isDarkMode,
  }) : super(repaint: pan);

  final ActivityTimelineGeometry geometry;
  final ValueListenable<double> pan;
  final bool isDarkMode;

  @override
  void paint(Canvas canvas, Size size) {
    final color = isDarkMode ? Colors.white : Colors.black;
    final paint = Paint();

    final left = -pan.value;
    for (final tick in geometry.ticksWithin(left, left + size.width)) {
      final (alpha, width) = switch (tick.kind) {
        ActivityTickKind.midnight => (0.4, 0.8),
        ActivityTickKind.hour => (0.18, 0.6),
        ActivityTickKind.halfHour ||
        ActivityTickKind.quarterHour => (0.08, 0.5),
        ActivityTickKind.fine => (0.08, 0.4),
      };
      paint
        ..color = color.withValues(alpha: alpha)
        ..strokeWidth = width;
      final x = tick.x - left;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(covariant VerticalGridLinesPainter oldDelegate) =>
      oldDelegate.geometry != geometry ||
      oldDelegate.pan != pan ||
      oldDelegate.isDarkMode != isDarkMode;
}
