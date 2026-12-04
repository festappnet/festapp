import 'package:collection/collection.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/forms/widgets_view/product_buyer_inputs.dart';
import 'package:fstapp/widgets/standard_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../models/order_admin_detail.dart';
import '../order_detail_controller.dart';
import '../order_detail_strings.dart';

class OrderProductBuyerAnswersDialog extends StatefulWidget {
  const OrderProductBuyerAnswersDialog({
    super.key,
    required this.controller,
    required this.ticketId,
    required this.edit,
  });

  final OrderDetailController controller;
  final int ticketId;
  final OrderProductBuyerEdit edit;

  @override
  State<OrderProductBuyerAnswersDialog> createState() =>
      _OrderProductBuyerAnswersDialogState();
}

class _OrderProductBuyerAnswersDialogState
    extends State<OrderProductBuyerAnswersDialog> {
  var _form = GlobalKey<FormBuilderState>();
  late OrderProductBuyerEdit _edit = widget.edit;
  bool _conflict = false;
  OrderProductBuyerEdit? _latest;
  Map<String, Object>? _lastAnswers;
  String? _commandId;
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    if (_saving || _conflict || _form.currentState?.validate() != true) return;
    final answers = ProductBuyerInputs.readAnswers(
      _form.currentState,
      'sold',
      _edit.product.buyerFields,
    );
    if (!const DeepCollectionEquality().equals(_lastAnswers, answers)) {
      _lastAnswers = answers;
      _commandId = const Uuid().v4();
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final outcome = await widget.controller.saveProductBuyerAnswers(
        ticketId: widget.ticketId,
        itemId: _edit.product.orderItemId!,
        revision: _edit.revision,
        commandId: _commandId!,
        answers: answers,
      );
      if (!mounted) return;
      if (outcome == ProductBuyerSave.saved) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _conflict = outcome == ProductBuyerSave.conflict;
        if (_conflict) {
          _latest = widget.controller.detail?.productBuyerEdit(
            widget.ticketId,
            _edit.product.orderItemId,
          );
        }
        _error = _latest != null
            ? productBuyerText('answersConflict')
            : OrderDetailStrings.text('responses_unavailable');
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = OrderDetailStrings.text('responses_unavailable'),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _reload(OrderProductBuyerEdit latest) {
    setState(() {
      _edit = latest;
      _latest = null;
      _lastAnswers = null;
      _commandId = null;
      _conflict = false;
      _error = null;
      _form = GlobalKey<FormBuilderState>();
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: StandardDialog(
      title: Text(productBuyerText('editAnswers')),
      onClose: _saving ? null : () => Navigator.of(context).pop(),
      content: SingleChildScrollView(
        child: FormBuilder(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(_edit.product.toString()),
              const SizedBox(height: 12),
              ProductBuyerInputs(
                scope: 'sold',
                fields: _edit.product.buyerFields,
                answers: {
                  for (final answer in _edit.product.buyerAnswers)
                    answer.id: answer.value,
                },
              ),
              if (_error case final error?)
                Semantics(liveRegion: true, child: Text(error)),
              if (_latest case final latest?)
                FilledButton(
                  onPressed: () => _reload(latest),
                  child: Text(productBuyerText('reloadAnswers')),
                )
              else
                FilledButton(
                  onPressed: _saving || _conflict ? null : _save,
                  child: Text(CommonStrings.save),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
