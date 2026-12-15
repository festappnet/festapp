import 'cancellation_api.dart';

class CancellationRefundOption {
  const CancellationRefundOption({
    required this.caseId,
    required this.revision,
    required this.amount,
    required this.placeCount,
    required this.effectiveAt,
  });

  final String caseId;
  final int revision;
  final num amount;
  final int placeCount;
  final DateTime? effectiveAt;
}

List<CancellationRefundOption> cancellationRefundOptions(
  CancellationData data,
) {
  final cases = data['cases'];
  if (cases is! List) return [];
  final options = <CancellationRefundOption>[];
  for (final entry in cases.whereType<Map>()) {
    final caseId = entry['caseId'];
    final revisions = entry['revisions'];
    final live = entry['live'];
    if (caseId is! String ||
        revisions is! List ||
        revisions.isEmpty ||
        revisions.last is! Map ||
        live is! Map ||
        live['canRefund'] != true ||
        live['directionBlocked'] == true) {
      continue;
    }
    final last = revisions.last as Map;
    final revision = last['revision'];
    if (revision is! int) continue;

    final amount = live['sourceRefundAmount'] as num? ?? 0;
    if (amount <= 0) continue;
    options.add(
      CancellationRefundOption(
        caseId: caseId,
        revision: revision,
        amount: amount,
        placeCount: (entry['tickets'] as List?)?.length ?? 0,
        effectiveAt: DateTime.tryParse(entry['effectiveAt']?.toString() ?? ''),
      ),
    );
  }
  return options;
}
