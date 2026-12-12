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

  static const defaults = ContributionSettings._(
    ContributionPresentation.both,
    ContributionBasis.percent,
    true,
    [5, 10, 15],
    20,
    1,
    true,
    {},
  );

  const ContributionSettings._(
    this.presentation,
    this.basis,
    this.allowCustom,
    this.presets,
    this.max,
    this.step,
    this.showSliderPoints,
    this.impact,
  );

  bool get showPresets =>
      presentation != ContributionPresentation.slider || showSliderPoints;
  bool isPoint(int level) =>
      showSlider && showSliderPoints && level <= max && level % step == 0;
  static bool validPoints(List<int> levels, int max, int step) =>
      step > 0 && levels.every((value) => value <= max && value % step == 0);
  bool get showSlider => presentation != ContributionPresentation.presets;
  bool get percent => basis == ContributionBasis.percent;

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
  }) {
    final points =
        showSliderPoints ?? presentation == ContributionPresentation.both;
    if (!validLevels(presets, basis) ||
        !validRange(max, step, basis) ||
        (presentation == ContributionPresentation.slider &&
            points &&
            !validPoints(presets, max, step)) ||
        impact.entries.any(
          (entry) =>
              !presets.contains(entry.key) ||
              entry.value.trim().isEmpty ||
              entry.value.runes.length > 240,
        )) {
      throw const FormatException('Invalid contribution settings');
    }
    return ContributionSettings._(
      presentation,
      basis,
      allowCustom,
      List.unmodifiable(presets),
      max,
      step,
      points,
      Map.unmodifiable(impact),
    );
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
  };
}

/// All calculations use minor units. A fixed slider may have a million steps,
/// so only percentages need to be enumerated to handle rounding collisions.
class ContributionOptions {
  final ContributionSettings settings;
  final int subtotalMinor;
  final String currency;

  ContributionOptions(this.settings, this.subtotalMinor, this.currency);

  int amountFor(int level) {
    if (!settings.percent) return level * 100;
    if (level <= 0 || subtotalMinor <= 0) return 0;
    if (currency == 'CZK') {
      final whole = (subtotalMinor * level + 5000) ~/ 10000;
      return whole > 0 ? whole * 100 : 100;
    }
    return (subtotalMinor * level + 50) ~/ 100;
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
