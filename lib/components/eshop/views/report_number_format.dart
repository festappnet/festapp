import 'package:festapp_core/formatting.dart';

/// Format server decimals using the shared display policy without precision loss.
String formatReportNumber(String value, {String? locale}) =>
    formatExactDisplayNumber(value, locale: locale);

/// Occupancy is shown only when the report provides a limit.
String formatReportQuantity(int count, {int? capacity, String? locale}) {
  final confirmed = formatDisplayNumber(count, locale: locale);
  if (capacity == null) return confirmed;
  return '$confirmed / ${formatDisplayNumber(capacity, locale: locale)}';
}
