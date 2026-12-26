import 'dart:math' as math;

import 'package:festapp_core/time.dart';
import 'package:flutter/foundation.dart';
import 'package:timezone/timezone.dart' as tz;

import 'constants.dart';

typedef ActivityInterval = ({DateTime start, DateTime end});

enum ActivityGesture { move, resizeStart, resizeEnd }

enum ActivityTickKind { midnight, hour, halfHour, quarterHour, fine }

class ActivityTimelineGeometry {
  ActivityTimelineGeometry(this.start, this.end, this.scale);

  final DateTime start;
  final DateTime end;
  final double scale;

  static const _micros = Duration.microsecondsPerSecond;
  double get pixelsPerSecond => ActivityConstants.kBasePixelsPerSecond * scale;
  double get width => xAt(end);
  Duration get snapStep => ActivityConstants.snapStep(scale);

  double xAt(DateTime instant) =>
      instant.difference(start).inMicroseconds / _micros * pixelsPerSecond;

  DateTime timeAt(double x) => start.add(
    Duration(microseconds: (x / pixelsPerSecond * _micros).round()),
  );

  Duration deltaForPixels(double x) =>
      Duration(microseconds: (x / pixelsPerSecond * _micros).round());

  DateTime snap(DateTime instant) {
    final micros = snapStep.inMicroseconds;
    final step = (instant.difference(start).inMicroseconds / micros).round();
    return start.add(Duration(microseconds: step * micros));
  }

  ActivityInterval place(DateTime proposedStart, Duration duration) =>
      _place(proposedStart, duration, minimum: _minimum);

  ActivityInterval _place(
    DateTime proposedStart,
    Duration duration, {
    required Duration minimum,
  }) {
    // At an axis edge the boundary wins over snapping, keeping the duration.
    final bounded = Duration(
      microseconds: duration.inMicroseconds.clamp(
        minimum.inMicroseconds,
        end.difference(start).inMicroseconds,
      ),
    );
    final left = _clamp(snap(proposedStart), start, end.subtract(bounded));
    return (start: left, end: left.add(bounded));
  }

  ActivityInterval project(
    ActivityGesture gesture,
    ActivityInterval original,
    Duration delta,
  ) {
    switch (gesture) {
      case ActivityGesture.move:
        return _place(
          original.start.add(delta),
          original.end.difference(original.start),
          minimum: Duration.zero,
        );
      case ActivityGesture.resizeStart:
        final anchor = original.end;
        final limit = anchor.subtract(_minimum);
        return (
          start: _clamp(
            snap(original.start.add(delta)),
            start,
            limit.isBefore(start) ? start : limit,
          ),
          end: anchor,
        );
      case ActivityGesture.resizeEnd:
        final anchor = original.start;
        final limit = anchor.add(_minimum);
        return (
          start: anchor,
          end: _clamp(
            snap(original.end.add(delta)),
            limit.isAfter(end) ? end : limit,
            end,
          ),
        );
    }
  }

  Duration get _minimum => Duration(
    microseconds: math.min(
      ActivityConstants.kMinTimeLength.inMicroseconds,
      end.difference(start).inMicroseconds,
    ),
  );

  Iterable<({DateTime day, double left, double right})> days(
    OccasionTimeContext time,
  ) sync* {
    final local = time.atInstant(start);
    var day = tz.TZDateTime(time.location, local.year, local.month, local.day);
    while (day.isBefore(end)) {
      final next = tz.TZDateTime(
        time.location,
        day.year,
        day.month,
        day.day + 1,
      );
      yield (
        day: day,
        left: math.max(0, xAt(day)),
        right: math.min(width, xAt(next)),
      );
      day = next;
    }
  }

  late final List<({DateTime time, double x, ActivityTickKind kind})> ticks =
      List.unmodifiable(_ticks());

  Iterable<({DateTime time, double x, ActivityTickKind kind})> ticksWithin(
    double left,
    double right,
  ) sync* {
    var low = 0;
    var high = ticks.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (ticks[mid].x < left) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    for (
      var index = low;
      index < ticks.length && ticks[index].x <= right;
      index++
    ) {
      yield ticks[index];
    }
  }

  Iterable<({DateTime time, double x, ActivityTickKind kind})> _ticks() sync* {
    final pps = pixelsPerSecond;
    final minutes = switch (pps) {
      _ when pps * 300 > 25 => 5,
      _ when pps * 900 > 30 => 15,
      _ when pps * 1800 > 35 => 30,
      _ => 60,
    };
    final step = Duration(minutes: minutes);
    var tick = start.subtract(
      Duration(
        minutes: start.minute % minutes,
        seconds: start.second,
        milliseconds: start.millisecond,
        microseconds: start.microsecond,
      ),
    );
    if (tick.isBefore(start)) tick = tick.add(step);
    while (!tick.isAfter(end)) {
      final kind = switch (tick.minute) {
        0 when tick.hour == 0 => ActivityTickKind.midnight,
        0 => ActivityTickKind.hour,
        30 => ActivityTickKind.halfHour,
        15 || 45 => ActivityTickKind.quarterHour,
        _ => ActivityTickKind.fine,
      };
      yield (time: tick, x: xAt(tick), kind: kind);
      tick = tick.add(step);
    }
  }

  static DateTime _clamp(DateTime value, DateTime min, DateTime max) =>
      value.isBefore(min) ? min : (value.isAfter(max) ? max : value);
}

/// The animated pan, scroll bar, pointer input and zoom all read the same offset.
class ActivityTimelineViewport {
  final offset = ValueNotifier<double>(ActivityConstants.kInitialPanOffset);
  double scale = ActivityConstants.kInitialScale;

  static double contentWidth(double viewportWidth) =>
      math.max(0, viewportWidth - ActivityConstants.kTimelineLabelWidth);

  static double clampOffset(
    double candidate,
    double viewportWidth,
    double width,
  ) => candidate.clamp(math.min(0, contentWidth(viewportWidth) - width), 0.0);

  ActivityInterval visible(
    ActivityTimelineGeometry geometry,
    double viewportWidth,
  ) => (
    start: geometry.timeAt((-offset.value).clamp(0, geometry.width)),
    end: geometry.timeAt(
      (contentWidth(viewportWidth) - offset.value).clamp(0, geometry.width),
    ),
  );

  void zoom(
    double factor,
    double viewportWidth,
    ActivityTimelineGeometry geometry,
  ) {
    final nextScale = (scale * factor).clamp(
      ActivityConstants.kMinScale,
      ActivityConstants.kMaxScale,
    );
    if (scale == nextScale) return;
    final center = contentWidth(viewportWidth) / 2;
    final ratio = nextScale / scale;
    offset.value = clampOffset(
      center - (center - offset.value) * ratio,
      viewportWidth,
      geometry.width * ratio,
    );
    scale = nextScale;
  }

  void dispose() => offset.dispose();
}
