import 'dart:convert';

import 'package:collection/collection.dart';

import '../features/feature.dart';
import '../features/feature_constants.dart';

/// Tracks the editor's typed fields. The server owns the rest of each feature.
class OccasionFeatureDraft {
  final _persistedCodes = <String>{};
  var _baseline = <String, Map<String, dynamic>>{};

  void load(Iterable<Feature> stored) {
    _persistedCodes
      ..clear()
      ..addAll(stored.map((feature) => feature.code));
    _baseline = {};
  }

  void accept(
    Iterable<Feature> features, {
    Iterable<Map<String, dynamic>> persistedChanges = const [],
  }) {
    _persistedCodes.addAll(
      persistedChanges.map(
        (change) => change[FeatureConstants.metaCode] as String,
      ),
    );
    _baseline = {
      for (final feature in features) feature.code: _settings(feature),
    };
  }

  void hydrate(Feature feature) {
    final previous = _baseline[feature.code];
    if (previous == null) return;
    _baseline[feature.code] = _settings(feature)
      ..[FeatureConstants.metaIsEnabled] =
          previous[FeatureConstants.metaIsEnabled];
  }

  Map<String, dynamic> togglePatch(String code, bool enabled) => {
    FeatureConstants.metaCode: code,
    // Initialize a previously absent feature with its saved editor defaults.
    if (enabled && !_persistedCodes.contains(code)) ...?_baseline[code],
    FeatureConstants.metaIsEnabled: enabled,
  };

  void acceptToggle(String code, bool enabled) {
    _persistedCodes.add(code);
    _baseline[code]?[FeatureConstants.metaIsEnabled] = enabled;
  }

  List<Map<String, dynamic>> changes(Iterable<Feature> features) {
    const equality = DeepCollectionEquality();
    final changes = <Map<String, dynamic>>[];
    for (final feature in features) {
      final current = _settings(feature);
      final previous = _baseline[feature.code] ?? const <String, dynamic>{};
      final update = <String, dynamic>{
        for (final entry in current.entries)
          if (!equality.equals(previous[entry.key], entry.value))
            entry.key: entry.value,
      };
      final cleared = previous.keys
          .where((key) => !current.containsKey(key))
          .toList();
      if (update.isEmpty && cleared.isEmpty) continue;

      // A new enabled feature needs the editor's defaults along with its toggle.
      final starting =
          !_persistedCodes.contains(feature.code) && feature.isEnabled;
      changes.add({
        FeatureConstants.metaCode: feature.code,
        ...starting ? current : update,
        if (!starting && cleared.isNotEmpty) 'clear_fields': cleared,
      });
    }
    return changes;
  }

  Map<String, dynamic> _settings(Feature feature) {
    final settings = feature.toJson()
      ..remove(FeatureConstants.metaCode)
      // PDF artwork uses the dedicated ticket layout command.
      ..remove(FeatureConstants.ticketLayout)
      ..remove(FeatureConstants.ticketType)
      ..remove(FeatureConstants.ticketBackground)
      ..remove(FeatureConstants.ticketLightColor)
      ..remove(FeatureConstants.ticketDarkColor);
    return jsonDecode(jsonEncode(settings)) as Map<String, dynamic>;
  }
}
