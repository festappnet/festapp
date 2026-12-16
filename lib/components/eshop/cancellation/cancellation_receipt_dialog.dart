import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import 'cancellation_api.dart';
import 'cancellation_strings.dart';

class CancellationReceiptDialog extends StatefulWidget {
  const CancellationReceiptDialog({
    super.key,
    required this.api,
    required this.order,
  });

  final CancellationApi api;
  final int order;

  @override
  State<CancellationReceiptDialog> createState() =>
      _CancellationReceiptDialogState();
}

class _CancellationReceiptDialogState extends State<CancellationReceiptDialog> {
  final _form = GlobalKey<FormState>();
  String _currency = 'CZK', _amount = '', _evidence = '';
  String? _command;
  DateTime _receivedAt = DateTime.now();
  bool _busy = false;

  String t(String key) => CancellationStrings.text(context, key);

  Future<void> _pickReceivedAt() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _receivedAt,
      firstDate: DateTime(2000),
      lastDate: DateTime.now(),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_receivedAt),
    );
    if (time == null || !mounted) return;
    setState(() {
      _command = null;
      _receivedAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
    });
  }

  Future<void> _save() async {
    if (_form.currentState?.validate() != true) return;
    final command = _command ??= ClientCommandIdentity.newCommandId();
    setState(() => _busy = true);
    final result = await ExceptionHandler.guard(
      context,
      showAsDialog: true,
      futureFunction: () => widget.api.recordCashReceipt(
        widget.order,
        command,
        _currency,
        _amount,
        _receivedAt,
        _evidence,
      ),
    );
    if (!mounted) return;
    if (result != null) {
      Navigator.pop(context, true);
    } else {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppAlertDialog(
    title: Text(t('recordCash')),
    scrollable: true,
    onClose: _busy ? null : () => Navigator.pop(context, false),
    dismissible: !_busy,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(t('cashReceiptHelp')),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: TextFormField(
                  enabled: !_busy,
                  decoration: InputDecoration(labelText: t('cashReceived')),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (value) {
                    _amount = value.trim().replaceAll(',', '.');
                    _command = null;
                  },
                  validator: (_) =>
                      RegExp(r'^\d{1,8}(\.\d{1,2})?$').hasMatch(_amount) &&
                          num.parse(_amount) > 0
                      ? null
                      : t('number'),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 92,
                child: DropdownButtonFormField<String>(
                  initialValue: _currency,
                  decoration: InputDecoration(labelText: t('currency')),
                  items: const [
                    DropdownMenuItem(value: 'CZK', child: Text('CZK')),
                    DropdownMenuItem(value: 'EUR', child: Text('EUR')),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() {
                          _currency = value!;
                          _command = null;
                        }),
                ),
              ),
            ],
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('receivedDate')),
            subtitle: Text(
              DateFormat.yMd(Localizations.localeOf(context).toLanguageTag())
                  .add_jm()
                  .format(_receivedAt),
            ),
            trailing: const Icon(Icons.calendar_today_outlined),
            onTap: _busy ? null : _pickReceivedAt,
          ),
          TextFormField(
            enabled: !_busy,
            maxLength: 1000,
            decoration: InputDecoration(labelText: t('evidence')),
            onChanged: (value) {
              _evidence = value.trim();
              _command = null;
            },
            validator: (_) => _evidence.isEmpty ? t('required') : null,
          ),
        ],
      ),
    ),
    actions: [
      FilledButton(
        onPressed: _busy ? null : _save,
        child: Text(t('saveEvidence')),
      ),
    ],
  );
}
