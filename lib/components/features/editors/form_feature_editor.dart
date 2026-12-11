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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(),
        SwitchListTile(
          title: Text(FormStrings.labelUseExternalForm),
          value: widget.formFeature.formUseExternal ?? false,
          onChanged: (v) {
            _refresh(() {
              widget.formFeature.formUseExternal = v;
              // When toggling, clear the fields of the other mode to prevent confusion.
              if (v) {
                // Switched to external: clear internal fields' controllers
                _deadlineController.clear();
                _reminderController.clear();
              } else {
                // Switched to internal: clear external fields' controllers
                _externalLinkController.clear();
                _externalPriceController.clear();
              }
            });
          },
        ),
        if (widget.formFeature.formUseExternal ?? false)
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16.0,
                  vertical: 8.0,
                ),
                child: TextFormField(
                  controller: _externalLinkController,
                  decoration: InputDecoration(
                    labelText: FormStrings.labelReservationLink,
                    helperText: FormStrings.helperReservationLink,
                    helperMaxLines: 5,
                  ),
                  onSaved: (val) => widget.formFeature.formExternalLink = val,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16.0,
                  vertical: 8.0,
                ),
                child: TextFormField(
                  controller: _externalPriceController,
                  decoration: InputDecoration(
                    labelText: FormStrings.labelPrice,
                    helperText: FormStrings.helperPrice,
                    helperMaxLines: 5,
                  ),
                  onSaved: (val) => widget.formFeature.formExternalPrice = val,
                ),
              ),
            ],
          ),
        if (!(widget.formFeature.formUseExternal ?? false))
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Text(
                  FormStrings.occasionPaymentDefaultsTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(FormStrings.occasionPaymentDefaultsHelp),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: widget.formFeature.paymentDeadlineMode == 'none'
                      ? 'none'
                      : 'custom',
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
                  onChanged: (mode) => _refresh(
                    () => widget.formFeature.paymentDeadlineMode = mode,
                  ),
                ),
              ),
              if (widget.formFeature.paymentDeadlineMode != 'none')
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16.0,
                    vertical: 8.0,
                  ),
                  child: TextFormField(
                    controller: _deadlineController,
                    decoration: InputDecoration(
                      labelText: FormStrings.labelDeadlineDuration,
                      helperText: FormStrings.helperDeadlineDuration,
                      helperMaxLines: 5,
                    ),
                    keyboardType: TextInputType.number,
                    onChanged: (_) =>
                        _refresh(() {}), // Rebuild for live validation
                    validator: (_) => _deadlineSeconds == null
                        ? FormStrings.invalidPaymentDeadline
                        : null,
                    onSaved: (_) {
                      if (_deadlineSeconds case final seconds?) {
                        feature.deadlineDurationSeconds = seconds;
                      }
                    },
                  ),
                ),
              SwitchListTile(
                title: Text(FormStrings.labelReminderEnabled),
                subtitle: Text(FormStrings.helperReminderEnabled),
                value: widget.formFeature.reminderIsEnabled ?? true,
                onChanged: (v) =>
                    _refresh(() => widget.formFeature.reminderIsEnabled = v),
              ),
              if (widget.formFeature.paymentDeadlineMode != 'none' &&
                  (widget.formFeature.reminderIsEnabled ?? true))
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16.0,
                    vertical: 8.0,
                  ),
                  child: TextFormField(
                    controller: _reminderController,
                    decoration: InputDecoration(
                      labelText: FormStrings.labelReminderInterval,
                      helperText: FormStrings.helperReminderInterval,
                      helperMaxLines: 5,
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
                ),
              if (deadline != null &&
                  lead != null &&
                  timing.reminderIsImmediate)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: ImmediatePaymentReminderNotice(),
                ),
              if (feature.isEnabled &&
                  widget.loadTimingForms != null &&
                  widget.openForm != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: PaymentTimingOverview(
                    defaults: draft,
                    validDefaults:
                        (deadline != null ||
                            feature.paymentDeadlineMode == 'none') &&
                        lead != null,
                    loadForms: widget.loadTimingForms!,
                    openForm: widget.openForm!,
                  ),
                ),
            ],
          ),
        const SizedBox(height: 16),
        ExpansionTile(
          title: Text(FormStrings.labelAdvancedSettings),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 16.0,
                vertical: 8.0,
              ),
              child: TextFormField(
                controller: _reserveButtonController,
                decoration: InputDecoration(
                  labelText: FormStrings.labelReserveButtonTitle,
                ),
                onSaved: (val) => widget.formFeature.reserveButtonTitle = val,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
