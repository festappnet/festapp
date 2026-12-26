import 'dart:math' as math;

import 'package:festapp_core/time.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_timeline_geometry.dart';

class TimelinePainter extends CustomPainter {
  TimelinePainter({
    required this.geometry,
    required this.time,
    required this.isDarkMode,
    required this.weekdays,
    required this.dateHeaderHeight,
    required this.timeTickAreaHeight,
    required this.pan,
  }) : super(repaint: pan);

  final ActivityTimelineGeometry geometry;
  final OccasionTimeContext time;
  final bool isDarkMode;
  final List<String> weekdays;
  final double dateHeaderHeight;
  final double timeTickAreaHeight;
  final ValueListenable<double> pan;

  @override
  void paint(Canvas canvas, Size size) {
    final primary = isDarkMode ? Colors.white : Colors.black87;
    final secondary = isDarkMode ? Colors.white70 : Colors.black54;
    final separator = isDarkMode
        ? Colors.blueGrey.shade600
        : Colors.blueGrey.shade300;
    final lineColor = isDarkMode ? Colors.white54 : Colors.black54;
    final minorLines = isDarkMode ? Colors.white24 : Colors.black12;
    final dayColors = isDarkMode
        ? [
            Colors.grey.shade800.withValues(alpha: 0.15),
            Colors.grey.shade800.withValues(alpha: 0.35),
          ]
        : [
            Colors.grey.shade200.withValues(alpha: 0.3),
            Colors.grey.shade200.withValues(alpha: 0.7),
          ];
    final paint = Paint();
    final text = TextPainter(
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    );

    final left = -pan.value;
    final right = math.min(geometry.width, left + size.width);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(pan.value, 0);

    var dayIndex = 0;
    for (final band in geometry.days(time)) {
      final color = dayColors[dayIndex++ % 2];
      if (band.right < left) continue;
      if (band.left > right) break;
      final day = band.day;
      canvas.drawRect(
        Rect.fromLTRB(band.left, 0, band.right, dateHeaderHeight),
        paint..color = color,
      );
      if (band.left > 0) {
        canvas.drawLine(
          Offset(band.left, 0),
          Offset(band.left, dateHeaderHeight),
          paint..color = separator,
        );
      }

      final date =
          "${day.day.toString().padLeft(2, '0')}/${day.month.toString().padLeft(2, '0')}";
      text.text = TextSpan(
        children: [
          TextSpan(
            text: weekdays[day.weekday - 1].toUpperCase(),
            style: TextStyle(
              color: primary,
              fontSize: 13,
              fontWeight: FontWeight.bold,
              height: 1,
            ),
          ),
          TextSpan(
            text: '\n$date',
            style: TextStyle(color: secondary, fontSize: 10),
          ),
        ],
      );
      text.layout();
      final bandWidth = band.right - band.left;
      if (bandWidth < text.width) continue;
      final step = text.width + 40;
      final center = band.left + (bandWidth - text.width) / 2;
      final first =
          center +
          math.max(
                ((band.left - center) / step).ceil(),
                ((left - text.width - center) / step).ceil(),
              ) *
              step;
      final last = math.min(band.right - text.width, right);
      for (var x = first; x <= last; x += step) {
        text.paint(canvas, Offset(x, (dateHeaderHeight - text.height) / 2));
      }
    }

    final baseline = dateHeaderHeight + timeTickAreaHeight - 1;
    canvas.drawLine(
      Offset(left, dateHeaderHeight - 0.5),
      Offset(right, dateHeaderHeight - 0.5),
      paint..color = separator,
    );
    canvas.drawLine(
      Offset(left, baseline),
      Offset(right, baseline),
      paint..color = lineColor,
    );

    for (final tick in geometry.ticksWithin(left - 12, right + 12)) {
      final hour = tick.time.hour;
      final (ratio, color, label) = switch (tick.kind) {
        ActivityTickKind.midnight => (0.40, separator, true),
        ActivityTickKind.hour => (hour % 6 == 0 ? 0.30 : 0.20, lineColor, true),
        ActivityTickKind.halfHour => (
          0.18,
          lineColor,
          geometry.pixelsPerSecond * 1800 > 70,
        ),
        ActivityTickKind.quarterHour => (0.12, minorLines, false),
        ActivityTickKind.fine => (0.08, minorLines, false),
      };
      final top = baseline - timeTickAreaHeight * ratio;
      canvas.drawLine(
        Offset(tick.x, baseline),
        Offset(tick.x, top),
        paint..color = color,
      );
      if (label) {
        final hours = hour.toString().padLeft(2, '0');
        text.text = TextSpan(
          text: tick.time.minute == 0 ? hours : '$hours:30',
          style: TextStyle(
            fontSize: 8,
            color: tick.kind == ActivityTickKind.midnight ? primary : secondary,
          ),
        );
        text.layout();
        text.paint(
          canvas,
          Offset(
            tick.x - text.width / 2,
            math.max(dateHeaderHeight + 1.5, top - text.height - 1.5),
          ),
        );
      }
    }
    text.dispose();
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant TimelinePainter oldDelegate) =>
      oldDelegate.geometry != geometry ||
      oldDelegate.pan != pan ||
      oldDelegate.time.location != time.location ||
      oldDelegate.isDarkMode != isDarkMode ||
      !listEquals(oldDelegate.weekdays, weekdays) ||
      oldDelegate.dateHeaderHeight != dateHeaderHeight ||
      oldDelegate.timeTickAreaHeight != timeTickAreaHeight;
}
