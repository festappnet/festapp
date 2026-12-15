import 'cancellation_api.dart';

const newPolicyProfile = '00000000-0000-0000-0000-000000000000';

List<CancellationData> policyRows(dynamic raw) => [
  for (final row in raw as List? ?? const []) CancellationData.from(row as Map),
];

class PolicyReason {
  PolicyReason(this.key, this.method, this.label);
  final String? key;
  String method;
  String label;
  String get id => key ?? label.trim();
  static const defaults = {
    'withdrawal': 'bands',
    'nonpayment': 'review',
    'organizer': 'review',
    'extraordinary': 'review',
    'no_show': 'review',
    'other': 'review',
  };
}

/// Keep incomplete user input apart from a deliberate open end. Only a
/// validated band may be serialized into the calculation contract.
class PolicyBand {
  PolicyBand(this.original)
    : from = original['from'].toString(),
      to = original['to']?.toString(),
      method = original['method'] as String,
      amount = (original['value'] ?? 0).toString(),
      currency = original['currency'] as String?,
      per = original['per'] as String? ?? 'ticket';

  final CancellationData original;
  String from, method, amount, per;
  String? to, currency;
  int? get lower => int.tryParse(from);
  int? get upper => int.tryParse(to ?? '');
  bool get priced => method == 'fixed' || method == 'percent';
  bool get validBounds =>
      RegExp(r'^\d{1,5}$').hasMatch(from) &&
      (to == null || RegExp(r'^\d{1,5}$').hasMatch(to!) && upper! >= lower!);
  bool get validValue =>
      !priced ||
      RegExp(r'^\d{1,9}([,.]\d{1,2})?$').hasMatch(amount) &&
          (method != 'percent' ||
              num.parse(amount.replaceAll(',', '.')) <= 100);

  int? overlap(PolicyBand other) {
    if (identical(this, other) || !validBounds || !other.validBounds) {
      return null;
    }
    final start = lower! > other.lower! ? lower! : other.lower!;
    if (upper != null && upper! < start ||
        other.upper != null && other.upper! < start) {
      return null;
    }
    return start;
  }

  CancellationData toJson(String settlementCurrency) => {
    ...original,
    'from': lower,
    'to': upper,
    'method': method,
    if (priced) 'value': num.parse(amount.replaceAll(',', '.')),
    if (method == 'fixed') ...{
      'currency': currency ?? settlementCurrency,
      'per': per,
    },
  };
}

class PolicyDraft {
  PolicyDraft(CancellationData input)
    : fields = {
        'name': '',
        'scope': 'disabled',
        'terms': '',
        'timezone': 'Europe/Prague',
        'basis': 'net',
        'currency': 'CZK',
        'collectionCurrency': input['currency'] ?? 'CZK',
        'startSource': 'occasion',
        'dueDays': 14,
        'refundDueDays': input['dueDays'] ?? 14,
        'fxMode': 'cnb',
        'fallbackDays': 0,
        'simulationOnly': false,
        'showBreakdown': false,
        ...input,
      },
      formIds = input['scope'] == 'unit'
          ? <int>{}
          : (input['formIds'] as List? ?? []).cast<int>().toSet(),
      disableSelectedForms =
          input['scope'] == 'disabled' &&
          (input['formIds'] as List? ?? []).isNotEmpty,
      bands = policyRows(input['bands']).map(PolicyBand.new).toList(),
      reasons = [
        for (final entry
            in (input['reasons'] as Map? ?? PolicyReason.defaults).entries)
          PolicyReason(
            entry.key as String,
            entry.value as String,
            (input['reasonLabels'] as Map?)?[entry.key] as String? ?? '',
          ),
      ] {
    bands.sort((a, b) => b.lower!.compareTo(a.lower!));
  }

  final CancellationData fields;
  final Set<int> formIds;
  final List<PolicyBand> bands;
  final List<PolicyReason> reasons;
  bool disableSelectedForms;

  String value(String key) => fields[key]?.toString() ?? '';
  String get zone => value('timezone').trim();
  String get currency => value('currency');
  bool get limited =>
      fields['scope'] == 'forms' ||
      fields['scope'] == 'disabled' && disableSelectedForms;
  bool get financeEnabled =>
      fields['scope'] != 'disabled' &&
      fields['scope'] != 'inherit' &&
      fields['simulationOnly'] != true;
  String get scopeChoice => fields['scope'] == 'disabled'
      ? disableSelectedForms
            ? 'disabledForms'
            : 'disabledUnit'
      : value('scope');

  void setScope(String choice) {
    disableSelectedForms = choice == 'disabledForms';
    fields['scope'] = choice == 'disabledUnit' || disableSelectedForms
        ? 'disabled'
        : choice;
    if (!limited) formIds.clear();
  }

  bool duplicate(PolicyReason reason) => reasons.any(
    (other) =>
        other != reason &&
        (other.id.trim() == reason.id.trim() ||
            reason.label.trim().isNotEmpty &&
                other.label.trim() == reason.label.trim()),
  );

  List<PolicyBand> get gaps {
    if (bands.any((b) => !b.validBounds)) return [];
    final ordered = [...bands]..sort((a, b) => a.lower!.compareTo(b.lower!));
    final result = <PolicyBand>[];
    int start = 0;
    for (final band in ordered) {
      if (band.lower! < start) return [];
      if (band.lower! > start) {
        result.add(
          PolicyBand({
            'from': start,
            'to': band.lower! - 1,
            'method': 'review',
          }),
        );
      }
      if (band.upper == null) return result;
      start = band.upper! + 1;
    }
    result.add(PolicyBand({'from': start, 'to': null, 'method': 'review'}));
    return result;
  }

  CancellationData toJson(String profile) {
    final cleaned = {...fields}..remove('assignmentConfirmation');
    if (fields['fxMode'] == 'cnb') cleaned.remove('fixingDate');
    if (fields['fxMode'] != 'contract') {
      cleaned.remove('fixedRate');
      cleaned.remove('fixingEvidence');
    } else {
      cleaned['fixedRate'] = num.parse(value('fixedRate').replaceAll(',', '.'));
    }
    final labels = {
      for (final r in reasons)
        if (r.label.trim().isNotEmpty) r.id: r.label.trim(),
    };
    return {
      ...cleaned,
      'profileId': profile,
      'name': value('name').trim(),
      'terms': value('terms').trim(),
      'timezone': zone,
      for (final key in ['dueDays', 'refundDueDays', 'fallbackDays'])
        key: int.parse(value(key)),
      'formIds': formIds.toList()..sort(),
      'bands': (bands.map((b) => b.toJson(currency)).toList()
        ..sort((a, b) => (a['from'] as int).compareTo(b['from'] as int))),
      'reasons': {for (final r in reasons) r.id: r.method},
      if (labels.isNotEmpty || fields.containsKey('reasonLabels'))
        'reasonLabels': labels,
    };
  }
}
