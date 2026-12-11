import 'package:festapp_core/forms.dart';
import 'package:fstapp/services/decimal_input.dart';

import '../../forms/form_payment_timing.dart';
import '../../forms/payment_method_strings.dart';
import '../../forms/views/payment_timing_overview.dart';

import 'package:fstapp/components/_shared/editor_draft_scope.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/forms/form_strings.dart';

import '../form_feature.dart';

const int _secondsInADay = 86400;
const int _secondsInAWeek = _secondsInADay * 7;

extension FormFeatureSettingsEditor on FormFeature {
  Widget buildSettingsEditor({
    Future<List<FormDefinition>> Function()? loadTimingForms,
    ValueChanged<String>? openForm,
  }) {
    return _FormFeatureEditor(
      formFeature: this,
      loadTimingForms: loadTimingForms,
      openForm: openForm,
    );
  }
}

class _FormFeatureEditor extends StatefulWidget {
  final FormFeature formFeature;
  final Future<List<FormDefinition>> Function()? loadTimingForms;
  final ValueChanged<String>? openForm;
  const _FormFeatureEditor({
    required this.formFeature,
    this.loadTimingForms,
    this.openForm,
  });

  @override
  State<_FormFeatureEditor> createState() => _FormFeatureEditorState();
}

class _FormFeatureEditorState extends State<_FormFeatureEditor> {
  void _refresh(VoidCallback change) {
    setState(change);
    EditorDraftScope.changed(context);
  }

  late final TextEditingController _externalLinkController;
  late final TextEditingController _externalPriceController;
  late final TextEditingController _reserveButtonController;
  late final TextEditingController _deadlineController;
  late final TextEditingController _reminderController;

  @override
  void initState() {
    super.initState();
    // Initialize controllers with values from the model.
    _externalLinkController = TextEditingController(
      text: widget.formFeature.formExternalLink,
    );
    _externalPriceController = TextEditingController(
      text: widget.formFeature.formExternalPrice,
    );
    _reserveButtonController = TextEditingController(
      text: widget.formFeature.reserveButtonTitle,
    );

    // For day-based fields, convert seconds from the model to days for the UI.
    final deadlineDays = widget.formFeature.deadlineDurationSeconds;
    _deadlineController = TextEditingController(
      text: deadlineDays != null
          ? (deadlineDays / _secondsInADay).round().toString()
          : "",
    );

    final reminderDays = widget.formFeature.reminderIntervalSeconds;
    _reminderController = TextEditingController(
      text: reminderDays != null
          ? (reminderDays / _secondsInADay).toString()
          : "",
    );
  }

  @override
  void dispose() {
    // Dispose all controllers to prevent memory leaks.
    _externalLinkController.dispose();
    _externalPriceController.dispose();
    _reserveButtonController.dispose();
    _deadlineController.dispose();
    _reminderController.dispose();
    super.dispose();
  }

  int? get _deadlineSeconds {
    final text = _deadlineController.text.trim();
    if (text.isEmpty) return _secondsInAWeek;
    final days = int.tryParse(text);
    if (days == null || days < 0 || days > 365) return null;
    final saved = widget.formFeature.deadlineDurationSeconds;
    return saved != null && (saved / _secondsInADay).round() == days
        ? saved
        : days * _secondsInADay;
  }

  int? get _reminderSeconds {
    final text = _reminderController.text.trim();
    if (text.isEmpty) return _secondsInADay;
    final days = DecimalInput.tryParse(text);
    if (days == null || days < 0 || days > 365) return null;
    return (days * _secondsInADay).round();
  }

  @override
  Widget build(BuildContext context) {
    final feature = widget.formFeature;
    final deadline = _deadlineSeconds;
    final lead = _reminderSeconds;
    final draft = FormFeature(
      code: feature.code,
      isEnabled: feature.isEnabled,
      deadlineDurationSeconds: deadline,
      reminderIntervalSeconds: lead,
      reminderIsEnabled: feature.reminderIsEnabled,
      paymentDeadlineMode: feature.paymentDeadlineMode,
    );
    final timing = FormPaymentTiming.resolve(
      occasion: draft,
      deadlineMode: 'inherit',
      deadlineOverride: null,
      bankPayment: true,
      reminderEnabledOverride: null,
      reminderLeadOverride: null,
    );
    final external = feature.formUseExternal == true;
    final hasDeadline = feature.paymentDeadlineMode != 'none';
    final remindersOn = feature.reminderIsEnabled ?? true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!external) ...[
          if (feature.isEnabled &&
              widget.loadTimingForms != null &&
              widget.openForm != null)
            PaymentTimingOverview(
              defaults: draft,
              validDefaults: (deadline != null || !hasDeadline) && lead != null,
              loadForms: widget.loadTimingForms!,
              openForm: widget.openForm!,
            ),
          Text(
            FormStrings.occasionPaymentDefaultsTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 4),
          Text(
            FormStrings.occasionPaymentDefaultsHelp,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          _paymentFields([
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  decoration: _fieldDecoration(
                    FormStrings.paymentDeadlineLabel,
                  ),
                  initialValue: hasDeadline ? 'custom' : 'none',
                  items: [
                    for (final mode in ['custom', 'none'])
                      DropdownMenuItem(
                        value: mode,
                        child: Text(
                          PaymentMethodStrings.text(
                            mode == 'none' ? 'deadlineNone' : 'deadlineCustom',
                          ),
                        ),
                      ),
                  ],
                  onChanged: (mode) =>
                      _refresh(() => feature.paymentDeadlineMode = mode),
                ),
                if (hasDeadline) ...[
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _deadlineController,
                    decoration: _fieldDecoration(
                      FormStrings.labelDeadlineDuration,
                      hint: '${_secondsInAWeek ~/ _secondsInADay}',
                      helper: _deadlineController.text.trim().isEmpty
                          ? FormStrings.helperDeadlineDuration
                          : null,
                    ),
                    keyboardType: TextInputType.number,
                    onChanged: (_) => _refresh(() {}),
                    validator: (_) => _deadlineSeconds == null
                        ? FormStrings.invalidPaymentDeadline
                        : null,
                    onSaved: (_) {
                      if (_deadlineSeconds case final seconds?) {
                        feature.deadlineDurationSeconds = seconds;
                      }
                    },
                  ),
                ],
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(FormStrings.labelReminderEnabled),
                  value: remindersOn,
                  onChanged: (value) =>
                      _refresh(() => feature.reminderIsEnabled = value),
                ),
                if (hasDeadline && remindersOn) ...[
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _reminderController,
                    decoration: _fieldDecoration(
                      FormStrings.labelReminderInterval,
                      hint: '1',
                    ),
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => _refresh(() {}),
                    validator: (_) => _reminderSeconds == null
                        ? FormStrings.nonNegativeDays
                        : null,
                    onSaved: (_) {
                      if (_reminderSeconds case final seconds?) {
                        feature.reminderIntervalSeconds = seconds;
                      }
                    },
                  ),
                ],
              ],
            ),
          ]),
          if (deadline != null && lead != null && timing.reminderIsImmediate)
            const ImmediatePaymentReminderNotice(),
          const SizedBox(height: 16),
          const Divider(height: 1),
        ],
        ExpansionTile(
          key: const ValueKey('occasion-form-advanced'),
          initiallyExpanded: external,
          maintainState: true,
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 4),
          title: Text(FormStrings.labelAdvancedSettings),
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(FormStrings.labelUseExternalForm),
              value: external,
              onChanged: (value) => _refresh(() {
                feature.formUseExternal = value;
                if (value) {
                  _deadlineController.clear();
                  _reminderController.clear();
                } else {
                  _externalLinkController.clear();
                  _externalPriceController.clear();
                }
              }),
            ),
            if (external) ...[
              TextFormField(
                controller: _externalLinkController,
                decoration: _fieldDecoration(
                  FormStrings.labelReservationLink,
                  helper: FormStrings.helperReservationLink,
                ),
                onSaved: (value) => feature.formExternalLink = value,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _externalPriceController,
                decoration: _fieldDecoration(
                  FormStrings.labelPrice,
                  helper: FormStrings.helperPrice,
                ),
                onSaved: (value) => feature.formExternalPrice = value,
              ),
              const SizedBox(height: 12),
            ],
            TextFormField(
              controller: _reserveButtonController,
              decoration: _fieldDecoration(FormStrings.labelReserveButtonTitle),
              onSaved: (value) => feature.reserveButtonTitle = value,
            ),
          ],
        ),
      ],
    );
  }

  InputDecoration _fieldDecoration(
    String label, {
    String? helper,
    String? hint,
  }) => InputDecoration(
    labelText: label,
    helperText: helper,
    helperMaxLines: 5,
    hintText: hint,
    border: const OutlineInputBorder(),
  );

  Widget _paymentFields(List<Widget> fields) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      const gap = 16.0;
      final width = constraints.maxWidth / scale >= 480
          ? (constraints.maxWidth - gap) / 2
          : constraints.maxWidth;
      return Wrap(
        spacing: gap,
        runSpacing: 12,
        children: [
          for (final field in fields) SizedBox(width: width, child: field),
        ],
      );
    },
  );
}
