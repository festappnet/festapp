import 'package:material_ui/material_ui.dart';

import 'activity_timeline_geometry.dart';

class VerticalGridLinesPainter extends CustomPainter {
  const VerticalGridLinesPainter({
    required this.geometry,
    required this.viewHeight,
    required this.isDarkMode,
  });

  final ActivityTimelineGeometry geometry;
  final double viewHeight;
  final bool isDarkMode;

  @override
  void paint(Canvas canvas, Size size) {
    final color = isDarkMode ? Colors.white : Colors.black;
    final paint = Paint();

    for (final tick in geometry.ticks) {
      final (alpha, width) = switch (tick.kind) {
        ActivityTickKind.midnight => (0.4, 0.8),
        ActivityTickKind.hour => (0.18, 0.6),
        ActivityTickKind.halfHour || ActivityTickKind.quarterHour => (0.08, 0.5),
        ActivityTickKind.fine => (0.08, 0.4),
      };
      paint
        ..color = color.withValues(alpha: alpha)
        ..strokeWidth = width;
      canvas.drawLine(Offset(tick.x, 0), Offset(tick.x, viewHeight), paint);
    }
  }

  @override
  bool shouldRepaint(covariant VerticalGridLinesPainter oldDelegate) =>
      oldDelegate.geometry != geometry ||
      oldDelegate.viewHeight != viewHeight ||
      oldDelegate.isDarkMode != isDarkMode;
}
