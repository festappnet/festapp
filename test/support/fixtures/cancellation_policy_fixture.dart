/// Synthetic travel policy using the pilot's actual day boundaries.
Map<String, dynamic> travelPolicy() {
  const profile = '4f477091-21bb-4a2d-b83f-73e489243487';
  const since = '2026-12-15T16:00:00Z';
  const name = 'Silvestrovská pravidla';
  const formName = 'Silvestrovská pouť do Medjugorje';
  final rules = <String, dynamic>{
    'scope': 'forms',
    'name': name,
    'formIds': [521],
    'basis': 'gross',
    'dueDays': 14,
    'currency': 'CZK',
    'timezone': 'Europe/Prague',
    'startSource': 'occasion',
    'simulationOnly': true,
    'reasons': {
      'withdrawal': 'bands',
      'organizer': 'zero',
      'nonpayment': 'review',
    },
    'bands': [
      {'from': 0, 'to': 14, 'method': 'percent', 'value': 100},
      {'from': 15, 'to': 30, 'method': 'percent', 'value': 50},
      {'from': 31, 'to': 60, 'method': 'percent', 'value': 20},
      {'from': 61, 'to': null, 'method': 'review'},
    ],
  };
  return {
    'version': 1,
    'profileVersion': 1,
    'profile': profile,
    'rules': rules,
    'effectiveAt': since,
    'effectiveRules': rules,
    'effectiveVersion': 1,
    'effectiveSince': since,
    'scheduled': [],
    'draftVersion': 0,
    'profiles': [
      {'id': profile, 'name': name, 'draftVersion': 0},
    ],
    'forms': [
      {
        'id': 521,
        'label': formName,
        'formLabel': formName,
        'formLink': 'medjugorje',
        'occasionId': 12,
        'occasionTitle': 'Silvestrovská pouť',
        'occasionLink': 'pout',
        'startsAt': '2026-12-27T17:00:00Z',
        'canOpenEditor': true,
      },
    ],
    'currentByForm': {
      '521': {
        'profile': profile,
        'version': 1,
        'name': name,
        'scope': 'forms',
        'effectiveAt': since,
      },
    },
  };
}
