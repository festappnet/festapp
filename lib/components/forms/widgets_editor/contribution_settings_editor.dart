import 'package:festapp_core/formatting.dart';
import 'package:festapp_core/forms.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:material_ui/material_ui.dart';

import '../form_strings.dart';
import '../models/form_editor_draft.dart';
import '../models/holder_models/field_holder.dart';
import '../models/holder_models/form_holder.dart';
import '../views/form_bank_account_picker.dart';
import '../widgets_view/form_helper.dart';

List<String> contributionCurrencies(FormEditorDraft form) {
  final paid = formBankTransferCurrencies(form);
  if (paid.isNotEmpty) return paid.toList();
  final supported = form.getSupportedCurrencies().toSet();
  return supported.isEmpty ? const ['CZK'] : supported.toList();
}

String _presentation(ContributionPresentation mode) => switch (mode) {
  ContributionPresentation.presets => FormStrings.contributionPresets,
  ContributionPresentation.slider => FormStrings.contributionSlider,
  ContributionPresentation.both => FormStrings.contributionBoth,
};

String _basis(ContributionBasis basis) => basis == ContributionBasis.percent
    ? FormStrings.contributionPercentage
    : FormStrings.contributionFixed;

class ContributionSettingsEditor extends StatefulWidget {
  const ContributionSettingsEditor({
    super.key,
    required this.settings,
    required this.field,
    required this.currencies,
    this.onChanged,
  });

  final ContributionSettings settings;
  final FormFieldDefinition field;
  final List<String> currencies;
  final ValueChanged<ContributionSettings>? onChanged;

  @override
  State<ContributionSettingsEditor> createState() =>
      _ContributionSettingsEditorState();
}

class _ContributionSettingsEditorState
    extends State<ContributionSettingsEditor> {
  String? _previewCurrency;

  @override
  Widget build(BuildContext context) {
    final currency = widget.currencies.contains(_previewCurrency)
        ? _previewCurrency!
        : widget.currencies.first;
    final settings = widget.settings.forCurrency(currency);
    final onChanged = widget.onChanged;
    final multipleCurrencies = widget.currencies.length > 1;
    final showCurrencyStatus = multipleCurrencies && !settings.percent;
    final hasProfile = widget.settings.currencyProfiles.containsKey(currency);
    final isShared = widget.settings.currencyProfiles.isEmpty;

    void saveProfile(ContributionSettings draft) => onChanged!(
      widget.settings.withCurrencyProfile(currency, draft, widget.currencies),
    );

    return _BuyerPreview(
      useFieldHeading: true,
      field: widget.field,
      settings: settings,
      currency: currency,
      currencyStatus: showCurrencyStatus
          ? switch ((isShared, hasProfile)) {
              (true, _) => FormStrings.contributionSharedAmounts,
              (_, true) => FormStrings.contributionCurrencyProfile(currency),
              _ => FormStrings.contributionSuggestedAmounts(currency),
            }
          : null,
      currencyAction: showCurrencyStatus && !hasProfile && onChanged != null
          ? ContributionSettingsButton(
              field: widget.field,
              currency: currency,
              settings: settings.recommendedFixedProfile(currency),
              multipleCurrencies: true,
              actionLabel: FormStrings.contributionSuggestAmounts(currency),
              onChanged: saveProfile,
            )
          : null,
      actions: [
        if (multipleCurrencies)
          Wrap(
            spacing: 6,
            children: [
              for (final code in widget.currencies)
                ChoiceChip(
                  label: Text(code),
                  selected: code == currency,
                  onSelected: (_) => setState(() => _previewCurrency = code),
                ),
            ],
          ),
        if (onChanged != null)
          ContributionSettingsButton(
            field: widget.field,
            currency: currency,
            settings: settings,
            multipleCurrencies: multipleCurrencies,
            onChanged: saveProfile,
          ),
      ],
    );
  }
}

class ContributionSettingsButton extends StatelessWidget {
  const ContributionSettingsButton({
    super.key,
    required this.settings,
    required this.onChanged,
    required this.field,
    this.currency = 'CZK',
    this.multipleCurrencies = false,
    this.actionLabel,
  });

  final ContributionSettings settings;
  final FormFieldDefinition field;
  final String currency;
  final bool multipleCurrencies;
  final String? actionLabel;
  final ValueChanged<ContributionSettings> onChanged;

  String get title => multipleCurrencies
      ? '${FormStrings.contributionSettings} · $currency'
      : FormStrings.contributionSettings;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    icon: Icon(actionLabel == null ? Icons.tune : Icons.playlist_add),
    label: Text(actionLabel ?? title),
    onPressed: () async {
      final result = await showDialog<ContributionSettings>(
        context: context,
        builder: (_) => _SettingsDialog(this),
      );
      if (context.mounted && result != null) onChanged(result);
    },
  );
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog(this.editor);
  final ContributionSettingsButton editor;
  ContributionSettings get initial => editor.settings;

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
  // Keep even unfinished text when the organizer switches units and back.
  late final drafts = {widget.initial.basis: _Amounts(widget.initial)};
  late final fixedDefaults = ContributionSettings.fixedDefaults(
    widget.editor.currency,
  );
  ContributionSettings get defaults => basis == ContributionBasis.percent
      ? ContributionSettings.defaults
      : fixedDefaults;
  _Amounts get amounts => drafts.putIfAbsent(basis, () => _Amounts(defaults));
  TextEditingController get presets => amounts.presets;
  TextEditingController get maximum => amounts.maximum;
  TextEditingController get step => amounts.step;
  Map<int, String> get impact => amounts.impact;
  bool get showPoints =>
      points[presentation] ?? presentation == ContributionPresentation.both;
  final form = GlobalKey<FormState>();
  @override
  void dispose() {
    for (final draft in drafts.values) {
      draft.dispose();
    }
    super.dispose();
  }

  bool get showPresets =>
      presentation != ContributionPresentation.slider || showPoints;
  bool get showSlider => presentation != ContributionPresentation.presets;
  String get limit => formatDisplayNumber(ContributionSettings.limit(basis));
  String get suffix => basis == ContributionBasis.percent
      ? '%'
      : NumberFormat.simpleCurrency(name: widget.editor.currency)
            .currencySymbol;
  int parse(String value) => int.tryParse(value.trim(), radix: 10) ?? 0;
  List<int> get levels => presets.text.split(',').map(parse).toList();
  bool get validLevels => ContributionSettings.validLevels(levels, basis);
  bool get validRange => ContributionSettings.validRange(
    parse(maximum.text),
    parse(step.text),
    basis,
  );

  String? get rangeError {
    if (!validRange) return FormStrings.contributionInvalidRange(limit);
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
  }

  String? get levelsError {
    if (validLevels) return null;
    if (levels.every((value) => value > 0) &&
        levels.toSet().length < levels.length) {
      return FormStrings.contributionDuplicateLevels;
    }
    return FormStrings.contributionInvalidLevels(limit);
  }

  String? get draftError {
    if (showPresets && !validLevels) {
      return levelsError;
    }
    if (showSlider) return rangeError;
    return null;
  }

  String? get defaultError {
    if (!amounts.defaultEnabled || draftError != null) return null;
    final value = parse(amounts.initialLevel.text);
    return currentSettings(includeDefault: false).acceptsDefaultLevel(value)
        ? null
        : FormStrings.contributionInvalidDefault;
  }

  void updateSuggestions({bool rangeChanged = false}) {
    if (rangeChanged && validRange && amounts.automatic) {
      presets.text = ContributionSettings.recommendedLevels(
        parse(maximum.text),
        parse(step.text),
      ).join(', ');
    }
    if (draftError == null && amounts.followMidpoint) {
      amounts.initialLevel.text = currentSettings(includeDefault: false)
          .suggestedDefaultLevel
          .toString();
    }
  }

  ContributionSettings currentSettings({bool includeDefault = true}) {
    // Inactive controls may contain unfinished edits. Persist only valid values.
    final savedLevels = validLevels ? levels : defaults.presets;
    return ContributionSettings(
      presentation: presentation,
      basis: basis,
      allowCustom: custom,
      presets: savedLevels,
      autoPresets: amounts.autoPresets,
      defaultLevel: includeDefault && amounts.defaultEnabled
          ? parse(amounts.initialLevel.text)
          : null,
      showSliderPoints: showSlider && showPoints,
      impact: {
        for (final level in savedLevels)
          if ((impact[level]?.trim().isNotEmpty ?? false) &&
              impact[level]!.trim().runes.length <= 240)
            level: impact[level]!.trim(),
      },
      max: validRange ? parse(maximum.text) : defaults.max,
      step: validRange ? parse(step.text) : defaults.step,
    );
  }

  void save() {
    if (!form.currentState!.validate() ||
        draftError != null ||
        defaultError != null) {
      return;
    }
    Navigator.pop(context, currentSettings());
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

  Widget controls(BuildContext context) {
    return Form(
      key: form,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(FormStrings.contributionOrderScope),
          if (widget.editor.multipleCurrencies)
            Text(
              FormStrings.contributionCurrencyScope(widget.editor.currency),
              style: Theme.of(context).textTheme.bodySmall,
            ),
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
            (value) {
              presentation = value;
              updateSuggestions();
            },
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
              onChanged: (value) => setState(() {
                points[presentation] = value;
                updateSuggestions();
              }),
            ),
          const SizedBox(height: 12),
          if (showSlider && showPresets)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(FormStrings.contributionAutoPresets),
              value: amounts.automatic,
              onChanged: (enabled) => setState(() {
                amounts.autoPresets = enabled;
                updateSuggestions(rangeChanged: enabled);
              }),
            ),
          if (showPresets)
            TextFormField(
              controller: presets,
              onChanged: (_) => setState(() {
                amounts.autoPresets = false;
                updateSuggestions();
              }),
              decoration: InputDecoration(
                labelText: FormStrings.contributionLevels,
                suffixText: suffix,
                errorMaxLines: 4,
              ),
              validator: (_) => levelsError,
            ),
          if (showSlider) ...[
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextFormField(
                    controller: maximum,
                    onChanged: (_) =>
                        setState(() => updateSuggestions(rangeChanged: true)),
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
                    onChanged: (_) =>
                        setState(() => updateSuggestions(rangeChanged: true)),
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
              validator: (_) => rangeError,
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
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(FormStrings.contributionPreselect),
            subtitle: Text(
              amounts.defaultEnabled
                  ? FormStrings.contributionDefaultHint
                  : FormStrings.contributionNoDefault,
            ),
            value: amounts.defaultEnabled,
            onChanged: (enabled) => setState(() {
              amounts.defaultEnabled = enabled;
              updateSuggestions();
            }),
          ),
          if (amounts.defaultEnabled)
            TextFormField(
              controller: amounts.initialLevel,
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() => amounts.followMidpoint = false),
              decoration: InputDecoration(
                labelText: basis == ContributionBasis.percent
                    ? FormStrings.contributionDefaultPercent
                    : FormStrings.contributionDefaultAmount,
                suffixText: suffix,
                errorMaxLines: 4,
                suffixIcon: IconButton(
                  tooltip: FormStrings.contributionMidpoint,
                  icon: const Icon(Icons.restore),
                  onPressed: draftError != null
                      ? null
                      : () => setState(() {
                          amounts.followMidpoint = true;
                          updateSuggestions();
                        }),
                ),
              ),
              validator: (_) => defaultError,
            ),
          if (validLevels && (showPresets || impact.isNotEmpty))
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(FormStrings.contributionImpact),
              subtitle: Text(FormStrings.contributionImpactHint),
              maintainState: true,
              key: ValueKey(basis),
              initiallyExpanded: impact.isNotEmpty,
              children: [
                for (final level in levels)
                  TextFormField(
                    key: ValueKey(level),
                    initialValue: impact[level],
                    decoration: InputDecoration(
                      labelText: FormStrings.contributionImpactFrom(
                        '${formatDisplayNumber(level)} $suffix',
                      ),
                    ),
                    minLines: 1,
                    maxLines: 3,
                    maxLength: 240,
                    onChanged: (text) => setState(() {
                      impact[level] = text;
                      if (text.trim().isNotEmpty) amounts.autoPresets = false;
                    }),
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
    );
  }

  Widget preview() {
    final valid = draftError == null;
    if (valid) {
      amounts.preview = currentSettings(includeDefault: defaultError == null);
    }
    return _BuyerPreview(
      settings: amounts.preview,
      currency: widget.editor.currency,
      field: widget.editor.field,
      valid: valid,
      onSetDefault: (level) => setState(() {
        amounts.defaultEnabled = level > 0;
        if (level > 0) {
          amounts.followMidpoint = false;
          amounts.initialLevel.text = level.toString();
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    void close() => Navigator.of(context).pop();
    final wide = MediaQuery.sizeOf(context).width >= 900;
    return AppAlertDialog(
      title: Text(widget.editor.title),
      onClose: close,
      insetPadding: const EdgeInsets.all(16),
      constraints: const BoxConstraints(maxWidth: 980),
      content: SizedBox(
        width: wide ? 940 : 460,
        child: wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: SingleChildScrollView(child: controls(context)),
                  ),
                  const SizedBox(width: 24),
                  Expanded(
                    child: SingleChildScrollView(
                      primary: false,
                      child: preview(),
                    ),
                  ),
                ],
              )
            : SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    controls(context),
                    const Divider(height: 32),
                    preview(),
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

class _Amounts {
  _Amounts(ContributionSettings settings)
    : presets = TextEditingController(text: settings.presets.join(', ')),
      maximum = TextEditingController(text: settings.max.toString()),
      step = TextEditingController(text: settings.step.toString()),
      impact = Map.of(settings.impact),
      autoPresets = settings.autoPresets,
      inferredAutomatic = settings.automaticPresets,
      preview = settings,
      initialLevel = TextEditingController(
        text: (settings.defaultLevel ?? settings.suggestedDefaultLevel)
            .toString(),
      ),
      defaultEnabled = settings.defaultLevel != null,
      followMidpoint = settings.defaultLevel == null;

  bool? autoPresets;
  final bool inferredAutomatic;
  bool get automatic => autoPresets ?? inferredAutomatic;
  ContributionSettings preview;
  final TextEditingController initialLevel;
  bool defaultEnabled;
  bool followMidpoint;

  final TextEditingController presets;
  final TextEditingController maximum;
  final TextEditingController step;
  final Map<int, String> impact;

  void dispose() {
    initialLevel.dispose();
    presets.dispose();
    maximum.dispose();
    step.dispose();
  }
}

class _BuyerPreview extends StatefulWidget {
  _BuyerPreview({
    required this.settings,
    required this.field,
    required this.currency,
    this.actions = const [],
    this.useFieldHeading = false,
    this.currencyStatus,
    this.currencyAction,
    this.valid = true,
    this.onSetDefault,
  }) : super(
         // Changing the available choices starts a fresh buyer session.
         key: ValueKey((
           field.id,
           currency,
           settings.basis,
           settings.presentation,
           settings.showSliderPoints,
           settings.allowCustom,
           settings.presets.join(','),
           settings.max,
           settings.step,
           settings.defaultLevel,
         )),
       );

  final ContributionSettings settings;
  final FormFieldDefinition field;
  final String currency;
  final List<Widget> actions;
  final bool useFieldHeading;
  final String? currencyStatus;
  final Widget? currencyAction;
  final bool valid;
  final ValueChanged<int>? onSetDefault;

  @override
  State<_BuyerPreview> createState() => _BuyerPreviewState();
}

class _BuyerPreviewState extends State<_BuyerPreview> {
  int? selectedLevel;

  // Buyer input and validation live outside the organizer's settings form.
  final controller = FormHolderController(
    globalKey: GlobalKey<FormBuilderState>(),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    controller.currencyCode = widget.currency;
    controller.itemsSubtotal =
        const {'EUR', 'GBP', 'USD'}.contains(widget.currency) ? 50.0 : 1000.0;
    final field = FieldHolder(
      id: widget.field.id ?? 0,
      fieldType: FormMetadata.fieldTypeContribution,
      title: widget.field.title,
      description: widget.field.description,
      isRequired: widget.field.isRequired ?? false,
      contributionSettings: widget.settings,
    );
    final holder = FormHolder(fields: [field], isCardDesign: true)
      ..controller = controller;
    final selection = selectedLevel;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          children: [
            if (widget.useFieldHeading)
              FormHelper.buildContributionHeading(context, field)
            else
              Text(
                FormStrings.contributionPreview,
                style: theme.textTheme.titleMedium,
              ),
            ...widget.actions,
          ],
        ),
        if (widget.currencyStatus case final status?)
          Wrap(
            spacing: 12,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(status, style: theme.textTheme.bodySmall),
              if (widget.currencyAction case final action?) action,
            ],
          ),
        if (!widget.valid)
          Text(
            FormStrings.contributionLastPreview,
            style: theme.textTheme.bodySmall,
          ),
        if (widget.settings.percent)
          Text(
            FormStrings.contributionExample(
              Utilities.formatPrice(
                context,
                controller.itemsSubtotal,
                currencyCode: widget.currency,
              ),
            ),
          ),
        const SizedBox(height: 8),
        FormBuilder(
          key: controller.globalKey,
          child: FormHelper.createFormField(
            context,
            controller.globalKey,
            holder,
            field,
            showContributionHeading: !widget.useFieldHeading,
            onContributionLevelChanged: widget.onSetDefault == null
                ? null
                : (level) => setState(() => selectedLevel = level),
          ),
        ),
        if (widget.onSetDefault != null)
          TextButton.icon(
            icon: const Icon(Icons.check_circle_outline),
            label: Text(FormStrings.contributionUsePreview),
            onPressed:
                selection == null ||
                    !widget.valid ||
                    selection == (widget.settings.defaultLevel ?? 0)
                ? null
                : () => widget.onSetDefault!(selection),
          ),
      ],
    );
  }
}
