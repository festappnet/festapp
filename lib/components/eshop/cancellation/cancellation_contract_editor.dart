import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'cancellation_api.dart';
import 'cancellation_strings.dart';

class CancellationContractEditor extends StatefulWidget {
  const CancellationContractEditor({
    super.key,
    required this.api,
    required this.order,
    required this.data,
  });

  final CancellationApi api;
  final int order;
  final CancellationData data;

  @override
  State<CancellationContractEditor> createState() =>
      _CancellationContractEditorState();
}

class _ContractLine {
  _ContractLine(this.ticket);
  int ticket;
  String currency = 'CZK';
  num gross = 0, discount = 0, codeDiscount = 0;
  String source = '', codeSource = '';

  CancellationData toJson() => {
    'ticket': ticket,
    'currency': currency,
    'gross': gross,
    'net':
        ((gross * 100).round() -
            (discount * 100).round() -
            (codeDiscount * 100).round()) /
        100,
    'discounts': [
      if (discount > 0) {'type': 'price', 'source': source, 'amount': discount},
      if (codeDiscount > 0)
        {'type': 'code', 'source': codeSource, 'amount': codeDiscount},
    ],
  };
}

class _CancellationContractEditorState
    extends State<CancellationContractEditor> {
  final _form = GlobalKey<FormState>();
  late final _tickets = (widget.data['contractTickets'] as List).cast<Map>();
  late final _lines = _tickets
      .map((ticket) => _ContractLine(ticket['id'] as int))
      .toList();
  late DateTime _startsAt = DateTime.parse(widget.data['startsAt'] as String)
      .toLocal();
  late final _documents = (widget.data['contractDocuments'] as List)
      .cast<Map>();
  late String? _source = _documents.length == 1
      ? _documents.single['source'] as String
      : null;
  String? _error;
  bool _busy = false;

  String t(String key) => CancellationStrings.text(context, key);

  Future<void> _pickTime() async {
    final day = await showDatePicker(
      context: context,
      initialDate: _startsAt,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (!mounted || day == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_startsAt),
    );
    if (!mounted || time == null) return;
    setState(
      () => _startsAt = DateTime(
        day.year,
        day.month,
        day.day,
        time.hour,
        time.minute,
      ),
    );
  }

  Future<void> _save() async {
    if (_form.currentState?.validate() != true) return;
    if (_lines.any((line) => line.discount + line.codeDiscount > line.gross)) {
      setState(() => _error = t('invalidDiscount'));
      return;
    }
    if (_tickets.any(
      (ticket) => !_lines.any((line) => line.ticket == ticket['id']),
    )) {
      setState(() => _error = t('missingLine'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await ExceptionHandler.guard(
      context,
      showAsDialog: true,
      futureFunction: () => widget.api.recordContract(
        widget.order,
        widget.data['contractVersion'] as int,
        _startsAt,
        _lines.map((line) => line.toJson()).toList(),
        _source!,
      ),
    );
    if (!mounted) return;
    if (result != null) {
      Navigator.pop(context, true);
    } else {
      setState(() => _busy = false);
    }
  }

  Widget _amount(
    String label,
    ValueChanged<num> change, {
    bool isRequired = false,
  }) => TextFormField(
    enabled: !_busy,
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    decoration: InputDecoration(labelText: t(label)),
    validator: (value) {
      final amount = (value ?? '').trim();
      if (amount.isEmpty) return isRequired ? t('required') : null;
      return RegExp(r'^\d{1,9}([,.]\d{1,2})?$').hasMatch(amount)
          ? null
          : t('number');
    },
    onChanged: (value) => setState(
      () => change(num.tryParse(value.trim().replaceAll(',', '.')) ?? 0),
    ),
  );

  Widget _line(_ContractLine line) => Column(
    key: ObjectKey(line),
    children: [
      const Divider(),
      Row(
        children: [
          Expanded(
            child: DropdownButtonFormField<int>(
              initialValue: line.ticket,
              isExpanded: true,
              decoration: InputDecoration(labelText: t('ticket')),
              items: _tickets
                  .map(
                    (ticket) => DropdownMenuItem(
                      value: ticket['id'] as int,
                      child: Text(
                        ticket['label']?.toString() ?? '#${ticket['id']}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              onChanged: _busy
                  ? null
                  : (value) => setState(() => line.ticket = value!),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            onPressed: _busy ? null : () => setState(() => _lines.remove(line)),
            tooltip: t('removeLine'),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      DropdownButtonFormField<String>(
        initialValue: line.currency,
        decoration: InputDecoration(labelText: t('currency')),
        items: const [
          DropdownMenuItem(value: 'CZK', child: Text('CZK')),
          DropdownMenuItem(value: 'EUR', child: Text('EUR')),
        ],
        onChanged: _busy
            ? null
            : (value) => setState(() => line.currency = value!),
      ),
      _amount('gross', (value) => line.gross = value, isRequired: true),
      _amount('ordinaryDiscount', (value) => line.discount = value),
      if (line.discount > 0)
        TextFormField(
          initialValue: line.source,
          enabled: !_busy,
          maxLength: 250,
          decoration: InputDecoration(labelText: t('discountSource')),
          onChanged: (value) => line.source = value.trim(),
          validator: (value) =>
              (value ?? '').trim().isEmpty ? t('required') : null,
        ),
      _amount('codeDiscount', (value) => line.codeDiscount = value),
      if (line.codeDiscount > 0)
        TextFormField(
          initialValue: line.codeSource,
          enabled: !_busy,
          maxLength: 250,
          decoration: InputDecoration(labelText: t('discountSource')),
          onChanged: (value) => line.codeSource = value.trim(),
          validator: (value) =>
              (value ?? '').trim().isEmpty ? t('required') : null,
        ),
    ],
  );

  String _documentLabel(Map document) => t(
    document['source'] == 'terms'
        ? 'contractDocumentTerms'
        : 'contractDocumentBackfill',
  );

  Widget _documentPicker() {
    final document = _source == null
        ? null
        : _documents.firstWhere((entry) => entry['source'] == _source);
    final reference = document?['reference'] as String?;
    final uri = reference == null ? null : Uri.tryParse(reference);
    final date = DateTime.tryParse(document?['effectiveAt'] as String? ?? '');
    final locale = Localizations.localeOf(context).toLanguageTag();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_documents.length > 1)
          DropdownButtonFormField<String>(
            initialValue: _source,
            isExpanded: true,
            decoration: InputDecoration(labelText: t('contractDocument')),
            items: [
              for (final entry in _documents)
                DropdownMenuItem(
                  value: entry['source'] as String,
                  child: Text(_documentLabel(entry)),
                ),
            ],
            onChanged: _busy
                ? null
                : (value) => setState(() => _source = value),
            validator: (value) => value == null ? t('required') : null,
          ),
        if (document != null) ...[
          const SizedBox(height: 8),
          Text(
            '${document['name']} · v${document['version']}',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (date != null) Text(DateFormat.yMd(locale).format(date.toLocal())),
          if (uri != null && uri.scheme == 'https' && uri.host.isNotEmpty)
            TextButton.icon(
              onPressed: _busy
                  ? null
                  : () => launchUrl(uri, mode: LaunchMode.externalApplication),
              icon: const Icon(Icons.open_in_new),
              label: Text(t('contractDocumentOpen')),
            )
          else if (reference != null)
            SelectableText(reference),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AppAlertDialog(
    title: Text(t('contractEvidence')),
    scrollable: true,
    dismissible: !_busy,
    onClose: _busy ? null : () => Navigator.pop(context, false),
    content: SizedBox(
      width: 530,
      child: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _documentPicker(),
            const SizedBox(height: 20),
            Text(t('contractHelp')),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('first_service')),
              subtitle: Text(
                DateFormat.yMd(Localizations.localeOf(context).toLanguageTag())
                    .add_jm()
                    .format(_startsAt),
              ),
              trailing: const Icon(Icons.calendar_today_outlined),
              onTap: _busy ? null : _pickTime,
            ),
            ..._lines.map(_line),
            TextButton.icon(
              onPressed: _busy
                  ? null
                  : () => setState(
                      () => _lines.add(
                        _ContractLine(_tickets.first['id'] as int),
                      ),
                    ),
              icon: const Icon(Icons.add),
              label: Text(t('addLine')),
            ),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      FilledButton(
        onPressed: _busy || _source == null ? null : _save,
        child: Text(t('saveEvidence')),
      ),
    ],
  );
}
