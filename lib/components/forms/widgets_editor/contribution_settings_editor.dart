import 'package:festapp_core/formatting.dart';
import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import '../form_strings.dart';

String _presentation(ContributionPresentation mode) => switch (mode) {
  ContributionPresentation.presets => FormStrings.contributionPresets,
  ContributionPresentation.slider => FormStrings.contributionSlider,
  ContributionPresentation.both => FormStrings.contributionBoth,
};

String _basis(ContributionBasis basis) => basis == ContributionBasis.percent
    ? FormStrings.contributionPercentage
    : FormStrings.contributionFixed;

class ContributionSettingsEditor extends StatelessWidget {
  const ContributionSettingsEditor({
    super.key,
    required this.settings,
    this.onChanged,
  });

  final ContributionSettings settings;
  final ValueChanged<ContributionSettings>? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '${_presentation(settings.presentation)} · ${_basis(settings.basis)}',
      ),
      if (onChanged != null)
        TextButton.icon(
          icon: const Icon(Icons.tune),
          label: Text(FormStrings.contributionSettings),
          onPressed: () async {
            final result = await showDialog<ContributionSettings>(
              context: context,
              builder: (_) => _SettingsDialog(settings),
            );
            if (context.mounted && result != null) onChanged!(result);
          },
        ),
    ],
  );
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog(this.initial);
  final ContributionSettings initial;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late var presentation = widget.initial.presentation;
  late var basis = widget.initial.basis;
  late var custom = widget.initial.allowCustom;
  late final points = {
    widget.initial.presentation: widget.initial.showSliderPoints,
  };
  late final impact = Map<int, String>.of(widget.initial.impact);
  bool get showPoints =>
      points[presentation] ?? presentation == ContributionPresentation.both;
  final form = GlobalKey<FormState>();
  late final presets = TextEditingController(
    text: widget.initial.presets.join(', '),
  );
  late final maximum = TextEditingController(
    text: widget.initial.max.toString(),
  );
  late final step = TextEditingController(text: widget.initial.step.toString());

  @override
  void dispose() {
    presets.dispose();
    maximum.dispose();
    step.dispose();
    super.dispose();
  }

  bool get showPresets =>
      presentation != ContributionPresentation.slider || showPoints;
  bool get showSlider => presentation != ContributionPresentation.presets;
  String get limit => formatDisplayNumber(ContributionSettings.limit(basis));
  String? get suffix => basis == ContributionBasis.percent ? '%' : null;
  int parse(String value) => int.tryParse(value.trim(), radix: 10) ?? 0;
  List<int> get levels => presets.text.split(',').map(parse).toList();
  bool get validLevels => ContributionSettings.validLevels(levels, basis);
  bool get validRange => ContributionSettings.validRange(
    parse(maximum.text),
    parse(step.text),
    basis,
  );

  void save() {
    if (!form.currentState!.validate()) return;
    // Inactive controls may still contain unfinished edits or values from
    // another basis. Persist valid values without blocking the active mode.
    final defaults = ContributionSettings.defaults;
    final savedLevels = validLevels ? levels : defaults.presets;
    Navigator.pop(
      context,
      ContributionSettings(
        presentation: presentation,
        basis: basis,
        allowCustom: custom,
        presets: savedLevels,
        showSliderPoints: showSlider && showPoints,
        impact: {
          for (final level in savedLevels)
            if ((impact[level]?.trim().isNotEmpty ?? false) &&
                impact[level]!.trim().runes.length <= 240)
              level: impact[level]!.trim(),
        },
        max: validRange ? parse(maximum.text) : defaults.max,
        step: validRange ? parse(step.text) : defaults.step,
      ),
    );
  }

  Widget choices<T>(
    String title,
    List<T> values,
    T current,
    String Function(T) label,
    ValueChanged<T> select,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      Wrap(
        spacing: 8,
        children: [
          for (final value in values)
            ChoiceChip(
              label: Text(label(value)),
              selected: current == value,
              onSelected: (_) => setState(() => select(value)),
            ),
        ],
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    void close() => Navigator.of(context).pop();
    return AppAlertDialog(
      title: Text(FormStrings.contributionSettings),
      onClose: close,
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(FormStrings.contributionOrderScope),
              const SizedBox(height: 12),
              choices(
                FormStrings.contributionPresentation,
                const [
                  ContributionPresentation.both,
                  ContributionPresentation.slider,
                  ContributionPresentation.presets,
                ],
                presentation,
                _presentation,
                (value) => presentation = value,
              ),
              const SizedBox(height: 12),
              choices(
                FormStrings.contributionCalculation,
                ContributionBasis.values,
                basis,
                _basis,
                (value) => basis = value,
              ),
              Text(
                basis == ContributionBasis.percent
                    ? FormStrings.contributionBasis
                    : FormStrings.contributionFixedAmount,
              ),
              if (showSlider)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(FormStrings.contributionShowSliderPoints),
                  value: showPoints,
                  onChanged: (value) =>
                      setState(() => points[presentation] = value),
                ),
              const SizedBox(height: 12),
              if (showPresets)
                TextFormField(
                  controller: presets,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: FormStrings.contributionLevels,
                    suffixText: suffix,
                    errorMaxLines: 4,
                  ),
                  validator: (_) => validLevels
                      ? null
                      : FormStrings.contributionInvalidLevels(limit),
                ),
              if (showSlider) ...[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: maximum,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: FormStrings.contributionMax,
                          suffixText: suffix,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: step,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: FormStrings.contributionStep,
                          suffixText: suffix,
                        ),
                      ),
                    ),
                  ],
                ),
                FormField<void>(
                  validator: (_) {
                    if (!validRange) {
                      return FormStrings.contributionInvalidRange(limit);
                    }
                    if (presentation == ContributionPresentation.slider &&
                        showPoints &&
                        validLevels &&
                        !ContributionSettings.validPoints(
                          levels,
                          parse(maximum.text),
                          parse(step.text),
                        )) {
                      return FormStrings.contributionInvalidPoints;
                    }
                    return null;
                  },
                  builder: (state) => state.hasError
                      ? Text(
                          state.errorText!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
              ],
              if (showPresets && validLevels)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(FormStrings.contributionImpact),
                  maintainState: true,
                  initiallyExpanded: widget.initial.impact.isNotEmpty,
                  children: [
                    for (final level in levels)
                      TextFormField(
                        key: ValueKey(level),
                        initialValue: impact[level],
                        decoration: InputDecoration(
                          labelText:
                              '${formatDisplayNumber(level)}${suffix == null ? '' : ' %'}',
                        ),
                        minLines: 1,
                        maxLines: 3,
                        maxLength: 240,
                        onChanged: (text) => impact[level] = text,
                        validator: (value) => (value?.runes.length ?? 0) > 240
                            ? FormStrings.contributionImpactTooLong
                            : null,
                      ),
                  ],
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(FormStrings.contributionAllowCustom),
                subtitle: showSlider
                    ? Text(FormStrings.contributionCustomSliderHint)
                    : null,
                value: custom,
                onChanged: (value) => setState(() => custom = value),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: close, child: Text(CommonStrings.cancel)),
        FilledButton(onPressed: save, child: Text(CommonStrings.save)),
      ],
    );
  }
}
