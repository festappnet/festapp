import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';

import 'package:material_ui/material_ui.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';

import '../models/form_editor_draft.dart';
import '../customer_order_changes.dart';
import '../../features/feature_service.dart';
import '../../features/feature_constants.dart';
import '../form_strings.dart';
import 'form_bank_account_picker.dart';
import 'form_settings_section.dart';

import 'package:fstapp/data_services/rights_service.dart';

/// An owned editor draft. Only the surrounding form Save persists these rules.
class CustomerSelfServiceSettings extends StatefulWidget {
  const CustomerSelfServiceSettings({
    super.key,
    required this.form,
    required this.canEdit,
    required this.onChanged,
  });
  final FormEditorDraft form;
  final bool canEdit;
  final VoidCallback onChanged;
  @override
  State<CustomerSelfServiceSettings> createState() =>
      _CustomerSelfServiceSettingsState();
}

class _CustomerSelfServiceSettingsState
    extends State<CustomerSelfServiceSettings> {
  late final Map<String, dynamic> _cancel = {
    'enabled': false,
    'mode': 'approval_required',
    'reason_required': false,
    'refund_mode': 'none',
    ...Map<String, dynamic>.from(
      jsonDecode(
        jsonEncode(
          widget.form.definition.customerSelfService?['policy']?['cancel'] ??
              {},
        ),
      ) as Map,
    ),
  };
  late final _savedTransfer = Map<String, dynamic>.from(
    widget.form.definition.customerSelfService?['policy']?['transfer']
            as Map? ??
        const {},
  );
  late final _savedStripe = _savedTransfer['stripe_fee'] as Map?;
  late bool _transferEnabled = _savedTransfer['enabled'] == true;
  late bool _bankResale = _savedTransfer['bank'] == true;
  late bool _stripeResale = _savedStripe != null;
  late int? _payoutAccount = _savedTransfer['payout_bank_account'] as int?;
  late String _feePercentage = _savedStripe == null
      ? ''
      : ((_savedStripe['bps'] as num) / 100).toStringAsFixed(2);
  late String _feeFixed = _savedStripe?['fixed']?.toString() ?? '';
  bool _transferEdited = false;
  String? _error;
  bool get _paidResale => _bankResale || _stripeResale;
  bool get _canChangeTransfer => widget.canEdit && _enabled;
  String _transferText(String key) => 'TicketTransfer.$key'.tr();

  int? get _feeBps {
    final value = _feePercentage.trim().replaceAll(',', '.');
    if (!RegExp(r'^\d{1,2}(\.\d{1,2})?$').hasMatch(value)) return null;
    final parts = value.split('.');
    final fraction = parts.length == 2
        ? int.parse(parts[1].padRight(2, '0'))
        : 0;
    return int.parse(parts.first) * 100 + fraction;
  }

  String? get _normalizedFixedFee {
    final value = _feeFixed.trim().replaceAll(',', '.');
    return RegExp(r'^\d{1,6}(\.\d{1,2})?$').hasMatch(value) ? value : null;
  }

  bool get _validFee {
    final fixed = _normalizedFixedFee;
    final bps = _feeBps;
    return bps != null && fixed != null && (bps > 0 || double.parse(fixed) > 0);
  }

  List<BankAccountModel> get _eligibleAccounts {
    final view =
        widget.form.definition.customerSelfService?['payoutBankAccounts'];
    final accounts = view is List
        ? view.whereType<Map>().map(
            (entry) =>
                BankAccountModel.fromJson(Map<String, dynamic>.from(entry)),
          )
        : (widget.form.availableBankAccounts ?? const <BankAccountModel>[])
              .where((account) => account.isAdmin);
    final currencies = formBankTransferCurrencies(widget.form);
    return accounts
        .where(
          (account) =>
              account.type != 'CASH' &&
              currencies.every(account.supportedCurrencies.contains),
        )
        .toList();
  }

  Map<String, dynamic> _transferPolicy() {
    if (!_transferEnabled) return {..._savedTransfer, 'enabled': false};
    return {
      'enabled': true,
      'bank': _bankResale,
      if (_paidResale && _payoutAccount != null)
        'payout_bank_account': _payoutAccount,
      if (_stripeResale && _validFee)
        'stripe_fee': {'bps': _feeBps, 'fixed': _normalizedFixedFee},
    };
  }

  void _editTransfer(VoidCallback apply) {
    apply();
    _transferEdited = true;
    _change();
  }

  bool get _enabled =>
      FeatureService.isFeatureEnabled(FeatureConstants.customerSelfService);
  void _change() {
    widget.form.customerPolicyDirty = true;
    widget.form.definition = widget.form.definition.copyWith(
      customerSelfService: {
        ...?widget.form.definition.customerSelfService,
        'policy': {
          'cancel': jsonDecode(jsonEncode(_cancel)),
          if (_transferEdited)
            'transfer': _transferPolicy()
          else if (_savedTransfer.isNotEmpty)
            'transfer': _savedTransfer,
        },
      },
    );
    widget.onChanged();
    setState(() {});
  }

  Widget _date(String label, DateTime? value, ValueChanged<DateTime?> changed) {
    final wall = value == null ? null : TimeHelper.eventTime.atInstant(value);
    void save(DateTime day, TimeOfDay time) {
      final instants = TimeHelper.eventTime.instantsForWallTime(
        DateTime(day.year, day.month, day.day, time.hour, time.minute),
      );
      if (instants.length != 1) {
        setState(() => _error = 'invalidTime');
        return;
      }
      changed(instants.single);
      setState(() => _error = null);
    }

    return FormField<DateTime>(
      key: ValueKey('$label:${value?.toIso8601String()}'),
      initialValue: value,
      builder: (state) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label),
            TimeDatePicker(
              timeLabel: customerChangeText('deadlineTime'),
              dateLabel: customerChangeText('deadlineDate'),
              date: wall,
              time: wall == null ? null : TimeOfDay.fromDateTime(wall),
              enabled: widget.canEdit,
              isValid: !state.hasError,
              onDateChanged: (day) => save(
                day,
                wall == null
                    ? const TimeOfDay(hour: 12, minute: 0)
                    : TimeOfDay.fromDateTime(wall),
              ),
              onTimeChanged: (time) => save(wall ?? TimeHelper.now(), time),
            ),
            if (state.errorText != null)
              Text(
                state.errorText!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (value != null)
              TextButton(
                onPressed: widget.canEdit ? () => changed(null) : null,
                child: Text(customerChangeText('clearDate')),
              ),
          ],
        ),
      ),
    );
  }

  Widget _cancellation() {
    final rule = _cancel;
    final enabled = rule['enabled'] == true;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(customerChangeText('cancel')),
            value: enabled,
            onChanged: widget.canEdit && _enabled
                ? (v) {
                    rule['enabled'] = v;
                    _change();
                  }
                : null,
          ),
          if (enabled) ...[
            _date(
              customerChangeText('deadline'),
              DateTime.tryParse(rule['allowed_until']?.toString() ?? ''),
              (v) {
                if (v == null) {
                  rule.remove('allowed_until');
                } else {
                  rule['allowed_until'] = v.toUtc().toIso8601String();
                }
                _change();
              },
            ),
            Text(customerChangeText('deadlineDefault')),
            DropdownButtonFormField<String>(
              initialValue: rule['mode'] as String?,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: customerChangeText('cancellationMode'),
              ),
              items: [
                for (final pair in {
                  'approval_required': 'approvalRequired',
                  'automatic': 'automatic',
                }.entries)
                  DropdownMenuItem(
                    value: pair.key,
                    child: Text(customerChangeText(pair.value)),
                  ),
              ],
              onChanged: widget.canEdit
                  ? (v) {
                      rule['mode'] = v;
                      _change();
                    }
                  : null,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(customerChangeText('requireReason')),
              value: rule['reason_required'] == true,
              onChanged: widget.canEdit
                  ? (v) {
                      rule['reason_required'] = v;
                      _change();
                    }
                  : null,
            ),
            DropdownButtonFormField<String>(
              initialValue: rule['refund_mode'] as String?,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: customerChangeText('refundMode'),
              ),
              items: [
                for (final pair in {
                  'none': 'none',
                  'manual': 'manualRefund',
                  'automatic': 'automaticRefund',
                }.entries)
                  DropdownMenuItem(
                    value: pair.key,
                    enabled:
                        pair.key != 'automatic' ||
                        widget
                                .form
                                .definition
                                .customerSelfService?['canEnableAutomaticRefund'] ==
                            true,
                    child: Text(customerChangeText(pair.value)),
                  ),
              ],
              onChanged: widget.canEdit
                  ? (v) {
                      rule['refund_mode'] = v;
                      _change();
                    }
                  : null,
            ),
          ],
        ],
      ),
    );
  }

  String get _summary {
    if (!_enabled) return customerChangeText('offHelp');
    if (_cancel['enabled'] != true) return customerChangeText('notConfigured');

    final savedDeadline = _cancel['allowed_until'];
    final occasion =
        widget.form.occasionModel ?? RightsService.currentOccasion();
    final deadline = savedDeadline == null
        ? occasion?.startTime
        : DateTime.tryParse(savedDeadline.toString());
    if (deadline == null || _error != null) {
      return FormStrings.cancellationIncomplete;
    }
    if (!deadline.isAfter(DateTime.now())) return FormStrings.cancellationEnded;
    return customerChangeText('configuredHelp');
  }

  Widget _transferSettings() {
    final accounts = _eligibleAccounts;
    final accountLabels = <int, String>{
      for (final account in accounts)
        account.id:
            [
                  account.title,
                  account.accountNumberHumanReadable ?? account.accountNumber,
                ]
                .whereType<String>()
                .where((text) => text.trim().isNotEmpty)
                .join(' · '),
    };
    final savedAccount = _savedTransfer['payout_bank_account'];
    final paidLocked =
        savedAccount is int &&
        (_savedStripe != null || _savedTransfer['bank'] == true) &&
        !accountLabels.containsKey(savedAccount);
    final selectedAccount = accountLabels.containsKey(_payoutAccount)
        ? _payoutAccount
        : null;
    final canEditPaid = _canChangeTransfer && !paidLocked;
    final showPaid = _transferEnabled && _paidResale;

    return FormSettingsSection(
      title: _transferText('settingsTitle'),
      summary: _transferText(
        !_enabled
            ? 'settingsOff'
            : _transferEnabled
            ? 'settingsEnabled'
            : 'settingsDisabled',
      ),
      children: [
        Text(_transferText('settingsHelp')),
        if (!showPaid) Text(_transferText('paidActivationHelp')),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(_transferText('enableFree')),
          value: _transferEnabled,
          onChanged: _canChangeTransfer && (!paidLocked || _transferEnabled)
              ? (value) => _editTransfer(() => _transferEnabled = value)
              : null,
        ),
        if (_transferEnabled) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_transferText('enableBank')),
            value: _bankResale,
            onChanged: canEditPaid
                ? (value) => _editTransfer(() => _bankResale = value)
                : null,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_transferText('enableStripe')),
            value: _stripeResale,
            onChanged: canEditPaid
                ? (value) => _editTransfer(() => _stripeResale = value)
                : null,
          ),
          if (paidLocked) Text(_transferText('payoutLocked')),
          if (showPaid && !paidLocked) ...[
            DropdownButtonFormField<int>(
              initialValue: selectedAccount,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: _transferText('payoutAccount'),
              ),
              items: [
                for (final entry in accountLabels.entries)
                  DropdownMenuItem(
                    value: entry.key,
                    child: Text(entry.value, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: canEditPaid && accounts.isNotEmpty
                  ? (value) => _editTransfer(() => _payoutAccount = value)
                  : null,
              validator: (value) => _transferEdited && value == null
                  ? _transferText('payoutRequired')
                  : null,
            ),
            Text(_transferText('payoutAccountHelp')),
          ],
          if (_stripeResale) ...[
            TextFormField(
              initialValue: _feePercentage,
              enabled: canEditPaid,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: _transferText('feePercentage'),
              ),
              onChanged: (value) => _editTransfer(() => _feePercentage = value),
              validator: (_) =>
                  _transferEdited && canEditPaid && _feeBps == null
                  ? _transferText('feePercentageInvalid')
                  : null,
            ),
            TextFormField(
              initialValue: _feeFixed,
              enabled: canEditPaid,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(labelText: _transferText('feeFixed')),
              onChanged: (value) => _editTransfer(() => _feeFixed = value),
              validator: (_) => _transferEdited && canEditPaid && !_validFee
                  ? _transferText('feeRuleInvalid')
                  : null,
            ),
            Text(_transferText('feeSettingsHelp')),
          ],
        ],
      ],
    );
  }

  Widget _cancellationSettings(BuildContext context) => FormSettingsSection(
    title: FormStrings.orderCancellation,
    summary: _summary,
    children: [
      customerChangesHelp(context),
      Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_enabled) ...[
              Text(customerChangeText('setupHelp')),
              const SizedBox(height: 12),
            ],
            Text(customerChangeText('cancellationScopeHelp')),
            _cancellation(),
            Text(customerChangeText('answersLocked')),
            if (_error != null)
              Semantics(
                liveRegion: true,
                child: Text(customerChangeText(_error!)),
              ),
          ],
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [_cancellationSettings(context), _transferSettings()],
  );
}
