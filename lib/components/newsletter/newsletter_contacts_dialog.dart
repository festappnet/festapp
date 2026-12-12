import 'dart:convert';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../widgets/app_dialog.dart';
import '../_shared/common_strings.dart';

String newsletterContactsText(String key) => 'NewsletterContacts.$key'.tr();

class NewsletterContactsDialog extends StatefulWidget {
  const NewsletterContactsDialog({required this.command, super.key});

  final Future<Map<String, dynamic>> Function(
    String action,
    Map<String, dynamic> input,
  )
  command;

  @override
  State<NewsletterContactsDialog> createState() =>
      _NewsletterContactsDialogState();
}

class _NewsletterContactsDialogState extends State<NewsletterContactsDialog> {
  static const _pageSize = 100;
  static const _importLimit = 100;
  static const _maxFileBytes = 120000;
  final _search = TextEditingController();
  final _input = TextEditingController();
  final _date = TextEditingController();
  final _source = TextEditingController();
  var _contacts = <Map<String, dynamic>>[];
  var _total = 0;
  var _offset = 0;
  var _busy = false;
  var _adding = false;
  var _consentConfirmed = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _run(() => _load(0));
  }

  @override
  void dispose() {
    _search.dispose();
    _input.dispose();
    _date.dispose();
    _source.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await task();
    } on FormatException catch (error) {
      final row = error.offset;
      if (mounted) {
        setState(() {
          _error = row == null
              ? newsletterContactsText(error.message)
              : 'NewsletterContacts.invalidRow'.tr(args: [row.toString()]);
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = newsletterContactsText('error'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load(int offset) async {
    final result = await widget.command('contacts', {
      'offset': offset,
      'search': _search.text.trim(),
    });
    if (!mounted) return;
    setState(() {
      _contacts = (result['contacts'] as List)
          .map((contact) => Map<String, dynamic>.from(contact as Map))
          .toList();
      _total = result['total'] as int;
      _offset = offset;
    });
  }

  Future<void> _chooseFile() async {
    final selected = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['csv', 'tsv'],
    );
    if (!mounted || selected == null) return;
    if ((selected.lengthSync() ?? 0) > _maxFileBytes) {
      throw const FormatException('invalidFile');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in selected.readAsByteStream()) {
      if (!mounted) return;
      if (bytes.length + chunk.length > _maxFileBytes) {
        throw const FormatException('invalidFile');
      }
      bytes.add(chunk);
    }
    try {
      _input.text = utf8.decode(bytes.takeBytes());
    } on FormatException {
      throw const FormatException('invalidFile');
    }
  }

  DateTime? _consentDate(String value) {
    final date = DateTime.tryParse(value);
    if (date == null ||
        !RegExp(
          r'^\d{4}-\d{2}-\d{2}(?:T(?:[01]\d|2[0-3]):[0-5]\d'
          r'(?::[0-5]\d(?:\.\d+)?)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d))?$',
        ).hasMatch(value)) {
      return null;
    }
    final day = DateTime.tryParse('${value.substring(0, 10)}T00:00:00Z');
    if (day == null ||
        !day.toIso8601String().startsWith(value.substring(0, 10))) {
      return null;
    }
    if (value.length == 10) return day;
    return date.toUtc();
  }

  List<Map<String, String>> _parseContacts() {
    final raw = _input.text.trim().replaceFirst(RegExp(r'^\uFEFF'), '');
    if (raw.isEmpty) throw const FormatException('emptyInput');
    if (raw.length > _maxFileBytes) throw const FormatException('invalidFile');
    final rows = Csv().decode(raw);
    if (rows.isEmpty) throw const FormatException('emptyInput');
    final headers = rows.first
        .map((column) => column.toString().trim().toLowerCase())
        .toList();
    final hasHeader = headers.contains('email');
    if (hasHeader &&
        ['email', 'consented_at', 'consent_source'].any(
          (header) => headers.where((column) => column == header).length > 1,
        )) {
      throw const FormatException('invalidRow', null, 1);
    }
    final emailIndex = hasHeader ? headers.indexOf('email') : 0;
    final dateIndex = hasHeader ? headers.indexOf('consented_at') : -1;
    final sourceIndex = hasHeader ? headers.indexOf('consent_source') : -1;
    String? valueAt(List<dynamic> row, int index) {
      if (index < 0 || index >= row.length) return null;
      final value = row[index].toString().trim();
      return value.isEmpty ? null : value;
    }

    final contacts = <Map<String, String>>[];
    final now = DateTime.now();
    for (var index = hasHeader ? 1 : 0; index < rows.length; index++) {
      final row = rows[index];
      if (row.every((value) => value.toString().trim().isEmpty)) continue;
      final email = valueAt(row, emailIndex);
      final date = _consentDate(valueAt(row, dateIndex) ?? _date.text.trim());
      final source = valueAt(row, sourceIndex) ?? _source.text.trim();
      if ((!hasHeader && row.length != 1) ||
          email == null ||
          email.length > 254 ||
          !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email) ||
          date == null ||
          date.isAfter(now) ||
          source.isEmpty ||
          source.runes.length > 200) {
        throw FormatException('invalidRow', null, index + 1);
      }
      contacts.add({
        'email': email,
        'consentedAt': date.toIso8601String(),
        'source': source,
      });
      if (contacts.length > _importLimit) {
        throw const FormatException('importLimit');
      }
    }
    if (contacts.isEmpty) throw const FormatException('emptyInput');
    return contacts;
  }

  Future<void> _import() async {
    final contacts = _parseContacts();
    final data = {'contacts': contacts, 'consentConfirmed': _consentConfirmed};
    final encoded = jsonEncode(data);
    if (encoded.length > 55000 || utf8.encode(encoded).length > 80000) {
      throw const FormatException('invalidFile');
    }
    final result = await widget.command('importContacts', data);
    if (!mounted) return;
    setState(() {
      _adding = false;
      _consentConfirmed = false;
      _input.clear();
      _date.clear();
      _source.clear();
      _search.clear();
    });
    await _load(0);
    if (mounted) {
      setState(() {
        _notice = 'NewsletterContacts.importResult'.tr(
          args: [result['added'].toString(), result['skipped'].toString()],
        );
      });
    }
  }

  Future<void> _remove(Map<String, dynamic> contact) async {
    final email = contact['email'] as String;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(newsletterContactsText('remove')),
        content: Text('NewsletterContacts.confirmRemove'.tr(args: [email])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(CommonStrings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(newsletterContactsText('remove')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _run(() async {
      await widget.command('removeContact', {'contactId': contact['id']});
      await _load(
        _contacts.length == 1 && _offset > 0 ? _offset - _pageSize : _offset,
      );
    });
  }

  String _contactDetails(BuildContext context, Map<String, dynamic> contact) {
    final consent = DateTime.tryParse(contact['consentedAt'] as String? ?? '');
    final date = consent == null
        ? ''
        : MaterialLocalizations.of(context)
              .formatCompactDate(consent.toLocal());
    return [
      date,
      contact['source'] as String? ?? '',
    ].where((value) => value.isNotEmpty).join(' · ');
  }

  void _editImport(bool adding) {
    setState(() {
      _adding = adding;
      _error = null;
      _notice = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AppAlertDialog(
      title: Text(newsletterContactsText('title')),
      onClose: () => Navigator.pop(context),
      dismissible: !_busy,
      content: SizedBox(
        width: 580,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (_notice case final notice?) Text(notice),
              if (_adding) ...[
                Text(newsletterContactsText('instructions')),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : () => _run(_chooseFile),
                    icon: const Icon(Icons.upload_file),
                    label: Text(newsletterContactsText('chooseFile')),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _input,
                  enabled: !_busy,
                  minLines: 3,
                  maxLines: 7,
                  maxLength: _maxFileBytes,
                  decoration: InputDecoration(
                    border: const OutlineInputBorder(),
                    labelText: newsletterContactsText('addresses'),
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _date,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: newsletterContactsText('date'),
                    hintText: '2025-03-20',
                  ),
                ),
                TextField(
                  controller: _source,
                  enabled: !_busy,
                  maxLength: 200,
                  decoration: InputDecoration(
                    labelText: newsletterContactsText('source'),
                  ),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(newsletterContactsText('confirmConsent')),
                  value: _consentConfirmed,
                  onChanged: _busy
                      ? null
                      : (value) =>
                            setState(() => _consentConfirmed = value == true),
                ),
              ] else ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _search,
                  enabled: !_busy,
                  maxLength: 200,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _run(() => _load(0)),
                  decoration: InputDecoration(
                    labelText: newsletterContactsText('search'),
                    counterText: '',
                    suffixIcon: IconButton(
                      tooltip: newsletterContactsText('search'),
                      icon: const Icon(Icons.search),
                      onPressed: _busy ? null : () => _run(() => _load(0)),
                    ),
                  ),
                ),
                if (_contacts.isEmpty && !_busy && _error == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(newsletterContactsText('empty')),
                  ),
                for (final contact in _contacts)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(contact['email'] as String),
                    subtitle: Text(_contactDetails(context, contact)),
                    trailing: IconButton(
                      onPressed: _busy ? null : () => _remove(contact),
                      tooltip: newsletterContactsText('remove'),
                      icon: const Icon(Icons.person_remove_outlined),
                    ),
                  ),
                if (_total > _pageSize)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      IconButton(
                        tooltip: newsletterContactsText('previous'),
                        onPressed: _busy || _offset == 0
                            ? null
                            : () => _run(() => _load(_offset - _pageSize)),
                        icon: const Icon(Icons.chevron_left),
                      ),
                      IconButton(
                        tooltip: newsletterContactsText('next'),
                        onPressed: _busy || _offset + _pageSize >= _total
                            ? null
                            : () => _run(() => _load(_offset + _pageSize)),
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: _adding
          ? [
              TextButton(
                onPressed: _busy ? null : () => _editImport(false),
                child: Text(CommonStrings.cancel),
              ),
              FilledButton(
                onPressed: _busy || !_consentConfirmed
                    ? null
                    : () => _run(_import),
                child: Text(newsletterContactsText('import')),
              ),
            ]
          : [
              FilledButton.icon(
                onPressed: _busy ? null : () => _editImport(true),
                icon: const Icon(Icons.person_add_outlined),
                label: Text(newsletterContactsText('add')),
              ),
            ],
    );
  }
}
