import 'package:material_ui/material_ui.dart';

import '../features/feature.dart';

class OccasionFeatureErrors {
  final String code;
  final Set<FormFieldState<dynamic>> fields;
  OccasionFeatureErrors(this.code, this.fields);
}

/// Local public FormState registry. It owns no domain data or persistence.
class OccasionFeaturesController {
  OccasionFeaturesController({this.onHydrated});

  final void Function(Feature)? onHydrated;
  final _initialized = <String>{};
  final Map<String, (Feature, GlobalKey<FormState>)> _forms = {};
  void Function(String, BuildContext?)? onReveal;
  void register(Feature feature, GlobalKey<FormState> key) {
    _forms[feature.code] = (feature, key);
    if (onHydrated == null || _initialized.contains(feature.code)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final form = key.currentState;
      if (form == null || !identical(_forms[feature.code]?.$2, key)) return;
      if (!_initialized.add(feature.code)) return;
      // The form's initial values can normalize the model even before any edit.
      form.save();
      onHydrated!(feature);
    });
  }

  void unregister(String code, GlobalKey<FormState> key) {
    if (identical(_forms[code]?.$2, key)) _forms.remove(code);
  }

  void save() {
    for (final entry in _forms.values) {
      entry.$2.currentState?.save();
    }
  }

  bool prepareSave(String code, {required bool enabled}) {
    final form = _forms[code]?.$2.currentState;
    if (form == null) return false;
    final invalid = enabled
        ? form.validateGranularly()
        : const <FormFieldState<dynamic>>{};
    if (invalid.isNotEmpty) {
      reveal(code, target: invalid.first.context);
      return false;
    }
    form.save();
    return true;
  }

  List<OccasionFeatureErrors> validateGranularly() {
    final errors = <OccasionFeatureErrors>[];
    for (final entry in _forms.entries) {
      if (!entry.value.$1.isEnabled) continue;
      final invalid = entry.value.$2.currentState?.validateGranularly();
      if (invalid != null && invalid.isNotEmpty) {
        errors.add(OccasionFeatureErrors(entry.key, invalid));
      }
    }
    return errors;
  }

  void reveal(String code, {BuildContext? target}) =>
      onReveal?.call(code, target);
}
