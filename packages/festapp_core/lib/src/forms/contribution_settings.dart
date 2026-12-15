/// Parse a buyer or staff contribution in major currency units.
double? parseContribution(Object? value) {
  final text = value?.toString().trim() ?? '';
  if (!RegExp(r'^[0-9]+(?:[.,][0-9]{1,2})?$').hasMatch(text)) return null;
  final amount = double.tryParse(text.replaceAll(',', '.'));
  return amount != null && amount <= 1000000 ? amount : null;
}

enum ContributionPresentation { presets, slider, both }

enum ContributionBasis { percent, fixed }

/// The field's configuration is independent of the current order currency.
class ContributionSettings {
  final ContributionPresentation presentation;
  final ContributionBasis basis;
  final bool allowCustom;
  final List<int> presets;
  final int max;
  final int step;
  final bool showSliderPoints;
  final Map<int, String> impact;
  final int? defaultLevel;
  final bool? autoPresets;
  final Map<String, ContributionSettings> currencyProfiles;

  static const defaults = ContributionSettings._(
    ContributionPresentation.both,
    ContributionBasis.percent,
    true,
    [5, 10, 15],
    20,
    1,
    true,
    {},
    null,
    null,
    {},
  );

  static ContributionSettings fixedDefaults(String currency) {
    final smallUnits = const {'EUR', 'GBP', 'USD'}.contains(currency);
    return ContributionSettings(
      presentation: ContributionPresentation.both,
      basis: ContributionBasis.fixed,
      allowCustom: true,
      presets: smallUnits ? [5, 10, 15] : [50, 100, 150],
      max: smallUnits ? 20 : 200,
      step: smallUnits ? 1 : 10,
    );
  }

  static ContributionSettings fixedDefaultsForCurrencies(
    List<String> currencies,
  ) {
    final initial = fixedDefaults(currencies.firstOrNull ?? 'CZK');
    if (currencies.length < 2) return initial;
    return initial._withCurrencyProfiles({
      for (final currency in currencies) currency: fixedDefaults(currency),
    });
  }

  const ContributionSettings._(
    this.presentation,
    this.basis,
    this.allowCustom,
    this.presets,
    this.max,
    this.step,
    this.showSliderPoints,
    this.impact,
    this.defaultLevel,
    this.autoPresets,
    this.currencyProfiles,
  );

  ContributionSettings forCurrency(String currency) {
    if (currencyProfiles.isEmpty) return this;
    return currencyProfiles[currency] ?? fixedDefaults(currency);
  }

  /// Seeds an explicit editor draft with the given currency's amounts.
  ContributionSettings recommendedFixedProfile(String currency) {
    final recommended = fixedDefaults(currency);
    return ContributionSettings(
      presentation: presentation,
      basis: ContributionBasis.fixed,
      allowCustom: allowCustom,
      presets: recommended.presets,
      max: recommended.max,
      step: recommended.step,
      showSliderPoints: showSliderPoints,
    );
  }

  ContributionSettings withCurrencyProfile(
    String currency,
    ContributionSettings draft,
    List<String> currencies,
  ) {
    if (draft.percent || (currencies.length < 2 && currencyProfiles.isEmpty)) {
      return draft;
    }
    final profiles = {
      ...currencyProfiles,
      // When splitting a previously shared fixed setting, preserve what each
      // other active currency was already offering. In a profiled field,
      // leave unconfigured currencies on their recommendations until edited.
      if (!percent && currencyProfiles.isEmpty)
        for (final code in currencies) code: this,
      currency: draft,
    };
    final primary = currencies.firstOrNull ?? currency;
    final initial = profiles[primary] ?? fixedDefaults(primary);
    return initial._withCurrencyProfiles(profiles);
  }

  ContributionSettings _withCurrencyProfiles(
    Map<String, ContributionSettings> profiles,
  ) => ContributionSettings(
    presentation: presentation,
    basis: basis,
    allowCustom: allowCustom,
    presets: presets,
    max: max,
    step: step,
    showSliderPoints: showSliderPoints,
    impact: impact,
    defaultLevel: defaultLevel,
    autoPresets: autoPresets,
    currencyProfiles: profiles,
  );

  bool get showPresets =>
      presentation != ContributionPresentation.slider || showSliderPoints;
  bool isPoint(int level) =>
      showSlider && showSliderPoints && level <= max && level % step == 0;
  static bool validPoints(List<int> levels, int max, int step) =>
      step > 0 && levels.every((value) => value <= max && value % step == 0);
  bool get showSlider => presentation != ContributionPresentation.presets;
  bool get percent => basis == ContributionBasis.percent;

  bool get automaticPresets {
    if (autoPresets != null) return autoPresets!;
    if (impact.isNotEmpty) return false;
    final recommended = recommendedLevels(max, step);
    return presets.length == recommended.length &&
        presets.indexed.every((entry) => entry.$2 == recommended[entry.$1]);
  }

  /// Up to three balanced, distinct positions inside the slider range.
  static List<int> recommendedLevels(int max, int step) {
    if (step <= 0 || max < step || max % step != 0) return const [];
    final divisions = max ~/ step;
    if (divisions <= 3) {
      return [
        for (var index = 1; index < divisions; index++) index * step,
        if (divisions == 1) step,
      ];
    }
    final quarter = (divisions + 2) ~/ 4;
    return [
      quarter * step,
      ((divisions + 1) ~/ 2) * step,
      (divisions - quarter) * step,
    ];
  }

  int get suggestedDefaultLevel {
    if (showSlider) return ((max ~/ step + 1) ~/ 2) * step;
    return presets[presets.length ~/ 2];
  }

  bool acceptsDefaultLevel(int level) =>
      level > 0 &&
      ((presentation != ContributionPresentation.slider &&
              presets.contains(level)) ||
          (showSlider && level <= max && level % step == 0));

  static int limit(ContributionBasis basis) =>
      basis == ContributionBasis.percent ? 100 : 1000000;

  static bool validLevels(List<int> levels, ContributionBasis basis) {
    if (levels.isEmpty || levels.length > 6) return false;
    var previous = 0;
    for (final value in levels) {
      if (value <= previous || value > limit(basis)) return false;
      previous = value;
    }
    return true;
  }

  static bool validRange(int max, int step, ContributionBasis basis) =>
      max > 0 && max <= limit(basis) && step > 0 && max % step == 0;

  factory ContributionSettings({
    required ContributionPresentation presentation,
    required ContributionBasis basis,
    required bool allowCustom,
    required List<int> presets,
    required int max,
    required int step,
    bool? showSliderPoints,
    Map<int, String> impact = const {},
    int? defaultLevel,
    bool? autoPresets,
    Map<String, ContributionSettings> currencyProfiles = const {},
  }) {
    final points =
        showSliderPoints ?? presentation == ContributionPresentation.both;
    if (!validLevels(presets, basis) ||
        !validRange(max, step, basis) ||
        (presentation == ContributionPresentation.slider &&
            points &&
            !validPoints(presets, max, step)) ||
        currencyProfiles.length > 16 ||
        (currencyProfiles.isNotEmpty && basis != ContributionBasis.fixed) ||
        currencyProfiles.entries.any(
          (entry) =>
              !RegExp(r'^[A-Z]{3}$').hasMatch(entry.key) ||
              entry.value.percent ||
              entry.value.currencyProfiles.isNotEmpty,
        ) ||
        impact.entries.any(
          (entry) =>
              !presets.contains(entry.key) ||
              entry.value.trim().isEmpty ||
              entry.value.runes.length > 240,
        )) {
      throw const FormatException('Invalid contribution settings');
    }
    final settings = ContributionSettings._(
      presentation,
      basis,
      allowCustom,
      List.unmodifiable(presets),
      max,
      step,
      points,
      Map.unmodifiable(impact),
      defaultLevel,
      autoPresets,
      Map.unmodifiable(currencyProfiles),
    );
    if (defaultLevel != null && !settings.acceptsDefaultLevel(defaultLevel)) {
      throw const FormatException('Invalid default contribution level');
    }
    return settings;
  }

  factory ContributionSettings.fromData(dynamic data) {
    final raw = data is Map ? data['contribution'] : null;
    if (raw == null) return defaults;
    int integer(num value) {
      if (value != value.truncate()) {
        throw const FormatException('Expected an integer contribution level');
      }
      return value.toInt();
    }

    return ContributionSettings(
      presentation: ContributionPresentation.values.byName(raw['presentation']),
      basis: ContributionBasis.values.byName(raw['basis']),
      allowCustom: raw['allowCustom'],
      presets: (raw['presets'] as List).cast<num>().map(integer).toList(),
      max: integer(raw['max']),
      step: integer(raw['step']),
      showSliderPoints: raw['showSliderPoints'],
      defaultLevel: raw['defaultLevel'] == null
          ? null
          : integer(raw['defaultLevel'] as num),
      autoPresets: raw['autoPresets'] as bool?,
      currencyProfiles: {
        for (final entry in (raw['currencyProfiles'] as Map? ?? {}).entries)
          entry.key as String: ContributionSettings.fromData({
            'contribution': entry.value,
          }),
      },
      impact: Map<String, String>.from(
        raw['impact'] ?? {},
      ).map((key, value) => MapEntry(int.parse(key), value)),
    );
  }

  /// Omit defaults so a no-op edit keeps older buyers compatible.
  Map<String, dynamic>? applyTo(dynamic data) {
    final result = Map<String, dynamic>.from(data ?? {});
    if (presentation == defaults.presentation &&
        basis == defaults.basis &&
        allowCustom == defaults.allowCustom &&
        max == defaults.max &&
        step == defaults.step &&
        showSliderPoints == defaults.showSliderPoints &&
        defaultLevel == null &&
        autoPresets == null &&
        currencyProfiles.isEmpty &&
        impact.isEmpty &&
        presets.length == defaults.presets.length &&
        presets.indexed.every(
          (entry) => defaults.presets[entry.$1] == entry.$2,
        )) {
      result.remove('contribution');
    } else {
      result['contribution'] = toJson();
    }
    return result.isEmpty ? null : result;
  }

  Map<String, dynamic> toJson() => {
    'presentation': presentation.name,
    'basis': basis.name,
    'allowCustom': allowCustom,
    'presets': presets,
    'max': max,
    'step': step,
    if (showSliderPoints != (presentation == ContributionPresentation.both))
      'showSliderPoints': showSliderPoints,
    if (impact.isNotEmpty)
      'impact': impact.map((key, value) => MapEntry(key.toString(), value)),
    if (defaultLevel != null) 'defaultLevel': defaultLevel,
    if (autoPresets != null) 'autoPresets': autoPresets,
    if (currencyProfiles.isNotEmpty)
      'currencyProfiles': currencyProfiles.map(
        (currency, profile) => MapEntry(currency, profile.toJson()),
      ),
  };
}

/// All calculations use minor units. A fixed slider may have a million steps,
/// so only percentages need to be enumerated to handle rounding collisions.
class ContributionOptions {
  final ContributionSettings settings;
  final int subtotalMinor;
  final String currency;

  ContributionOptions(
    ContributionSettings settings,
    this.subtotalMinor,
    this.currency,
  ) : settings = settings.forCurrency(currency);

  int amountFor(int level) {
    if (!settings.percent) return level * 100;
    if (level <= 0 || subtotalMinor <= 0) return 0;
    if (currency == 'CZK') {
      final whole = (subtotalMinor * level + 5000) ~/ 10000;
      return whole > 0 ? whole * 100 : 100;
    }
    return (subtotalMinor * level + 50) ~/ 100;
  }

  /// Use the highest note threshold reached by the amount in minor units.
  String? impactFor(int amountMinor) {
    if (amountMinor <= 0 || settings.impact.isEmpty) return null;
    for (final level in settings.presets.reversed) {
      final note = settings.impact[level];
      if (note == null) continue;
      final threshold = amountFor(level);
      if (threshold > 0 && threshold <= amountMinor) return note;
    }
    return null;
  }

  int get sliderMax {
    if (!settings.showSlider) return 0;
    var max = settings.max;
    while (max > 0 && amountFor(max) > 100000000) {
      max -= settings.step;
    }
    return amountFor(max) == 0 ? 0 : max;
  }

  Iterable<int> get levels sync* {
    if (!settings.showPresets) return;
    final max = sliderMax;
    var previous = 0;
    for (final level in settings.presets) {
      final amount = amountFor(level);
      final onTrack = level <= max && settings.isPoint(level);
      if (amount > 0 && amount <= 100000000 && (amount > previous || onTrack)) {
        yield level;
        previous = amount;
      }
    }
  }

  bool get available => sliderMax > 0 || levels.isNotEmpty;

  int get defaultAmountMinor {
    final level = settings.defaultLevel;
    if (level == null) return 0;
    final amount = amountFor(level);
    if (amount <= 0 || amount > 100000000) return 0;
    return amount;
  }

  bool accepts(int minor) {
    if (minor < 0 ||
        minor > 100000000 ||
        (currency == 'CZK' && minor % 100 != 0)) {
      return false;
    }
    if (settings.allowCustom || minor == 0) return true;
    if (levels.any((level) => amountFor(level) == minor)) return true;
    final max = sliderMax;
    if (!settings.percent)
      return minor <= max * 100 && minor % (settings.step * 100) == 0;
    for (var level = settings.step; level <= max; level += settings.step) {
      if (amountFor(level) == minor) return true;
    }
    return false;
  }

  int sliderPosition(int minor, int chosen) {
    final max = sliderMax;
    if (max == 0) return 0;
    if (chosen <= max &&
        chosen % settings.step == 0 &&
        amountFor(chosen) == minor)
      return chosen;
    final level = settings.percent ? minor * 100 / subtotalMinor : minor / 100;
    return ((level / settings.step).round() * settings.step).clamp(0, max);
  }
}
