import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../models/order_admin_detail.dart';
import '../order_detail_controller.dart';
import '../order_detail_strings.dart';

class OrderContributionDialog extends StatefulWidget {
  const OrderContributionDialog({
    super.key,
    required this.controller,
    required this.edit,
  });

  final OrderDetailController controller;
  final OrderContributionEdit edit;

  @override
  State<OrderContributionDialog> createState() =>
      _OrderContributionDialogState();
}

class _OrderContributionDialogState extends State<OrderContributionDialog> {
  late final _amount = TextEditingController(
    text: widget.edit.amount == widget.edit.amount.truncateToDouble()
        ? '${widget.edit.amount.toInt()}'
        : '${widget.edit.amount}',
  );
  double? _lastAmount;
  String? _commandId;
  String? _error;
  bool _saving = false;
  bool _locked = false;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _save(double? amount) async {
    if (_saving || _locked) return;
    if (amount == null) {
      setState(() => _error = FormStrings.contributionInvalid);
      return;
    }
    if (widget.edit.currency == 'CZK' && amount != amount.truncateToDouble()) {
      setState(() => _error = FormStrings.contributionWholeCzk);
      return;
    }
    if (amount != _lastAmount) {
      _lastAmount = amount;
      _commandId = const Uuid().v4();
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final outcome = await widget.controller.saveContribution(
        revision: widget.edit.revision,
        amount: amount,
        commandId: _commandId!,
      );
      if (!mounted) return;
      if (outcome == ContributionSave.saved) {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {
        _locked = true;
        _error = OrderDetailStrings.text(
          outcome == ContributionSave.conflict
              ? 'contribution_edit_conflict'
              : 'contribution_edit_unavailable',
        );
      });
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _error = OrderDetailStrings.text('contribution_edit_unavailable'),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final editable = !_saving && !_locked;
    void close() {
      if (!_saving) Navigator.of(context).pop();
    }

    return PopScope(
      canPop: !_saving,
      child: AppAlertDialog(
        title: Text(OrderDetailStrings.text('edit_contribution')),
        scrollable: true,
        onClose: close,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(OrderDetailStrings.text('edit_contribution_hint')),
              const SizedBox(height: 12),
              TextField(
                controller: _amount,
                enabled: editable,
                autofocus: true,
                keyboardType: TextInputType.numberWithOptions(
                  decimal: widget.edit.currency != 'CZK',
                ),
                decoration: InputDecoration(
                  labelText: FormStrings.contributionAmount,
                  suffixText: widget.edit.currency,
                  errorText: _error,
                  errorMaxLines: 3,
                ),
                onSubmitted: (value) => _save(parseContribution(value)),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: editable ? () => _save(0) : null,
            child: Text(OrderDetailStrings.text('remove_contribution')),
          ),
          TextButton(
            onPressed: _saving ? null : close,
            child: Text(CommonStrings.cancel),
          ),
          FilledButton(
            onPressed: editable
                ? () => _save(parseContribution(_amount.text))
                : null,
            child: Text(CommonStrings.save),
          ),
        ],
      ),
    );
  }
}
