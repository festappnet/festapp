import 'dart:convert';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_saver/file_saver.dart';
import 'package:material_ui/material_ui.dart';
import 'package:trina_grid/trina_grid.dart';

import '../../services/import_file.dart';
import '../../widgets/app_dialog.dart';
import '../../widgets/drop_file.dart';
import '../_shared/common_strings.dart';
import '../_shared/editor_file_drop_region.dart';
import '../_shared/editor_file_drop_strings.dart';
import '../single_data_grid/single_data_grid_header.dart';

String newsletterContactsText(String key) => 'NewsletterContacts.$key'.tr();

String newsletterContactsCsv(Iterable<Map<String, dynamic>> contacts) {
  const headers = [
    'email',
    'first_name',
    'last_name',
    'consented_at',
    'consent_source',
  ];
  final formulaPrefix = RegExp(r'^[=+@\-\s\x00-\x1f\x7f-\x9f\uFEFF＝＋－＠]');
  String cell(Object? value) {
    final text = value?.toString() ?? '';
    return formulaPrefix.hasMatch(text) ? "'$text" : text;
  }

  return Csv().encode([
    headers,
    for (final contact in contacts)
      [
        cell(contact['email']),
        cell(contact['firstName']),
        cell(contact['lastName']),
        cell(contact['consentedAt']),
        cell(contact['source']),
      ],
  ]);
}

enum _ContactColumn {
  email('email', ['email', 'e_mail', 'e_mailová_adresa', 'email_address']),
  date('consentDateColumn', [
    'consented_at',
    'consent_date',
    'datum_souhlasu',
    'dátum_súhlasu',
  ]),
  source('consentSourceColumn', [
    'consent_source',
    'source',
    'zdroj_souhlasu',
    'zdroj_súhlasu',
  ]),
  firstName('firstName', [
    'first_name',
    'firstName',
    'given_name',
    'name',
    'jméno',
    'meno',
  ]),
  lastName('lastName', [
    'last_name',
    'lastName',
    'surname',
    'family_name',
    'příjmení',
    'priezvisko',
  ]);

  const _ContactColumn(this.label, this.aliases);
  final String label;
  final List<String> aliases;

  bool matches(String header) => aliases.any(
    (alias) =>
        alias.toLowerCase() ==
        header.toLowerCase().replaceAll(RegExp(r'[\s-]+'), '_'),
  );
}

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
  static const _allowedExtensions = ['csv', 'tsv'];
  final _search = TextEditingController();
  final _input = TextEditingController();
  final _date = TextEditingController();
  final _source = TextEditingController();
  var _rows = <List<String>>[];
  var _columnCount = 0;
  var _hasHeader = false;
  final _columns = <_ContactColumn, int>{};
  var _contacts = <Map<String, dynamic>>[];
  var _total = 0;
  var _offset = 0;
  var _busy = false;
  var _adding = false;
  var _consentConfirmed = false;
  String? _error;
  String? _notice;
  String? _fileName;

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

  Future<void> _export() async {
    final contacts = <Map<String, dynamic>>[];
    String? cutoff;
    String? after;
    while (mounted) {
      final result = await widget.command('exportContacts', {
        'afterId': ?after,
        'asOf': ?cutoff,
      });
      if (!mounted) return;
      final asOf = result['asOf'] as String;
      if (cutoff != null && cutoff != asOf) {
        throw StateError('Inconsistent newsletter export cutoff');
      }
      cutoff = asOf;
      final page = (result['contacts'] as List).cast<Map<String, dynamic>>();
      contacts.addAll(page);
      if (page.length < _pageSize) break;
      final next = page.last['id'] as String;
      if (next == after) throw StateError('Repeated newsletter export cursor');
      after = next;
    }
    if (!mounted) return;
    await FileSaver.instance.saveFile(
      name: 'newsletter-contacts',
      bytes: Uint8List.fromList(
        utf8.encode('\uFEFF${newsletterContactsCsv(contacts)}'),
      ),
      fileExtension: 'csv',
      mimeType: MimeType.csv,
    );
  }

  Future<void> _chooseFile() async {
    final selected = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: _allowedExtensions,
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
    if (mounted) _readImportBytes(bytes.takeBytes(), selected.name);
  }

  Future<void> _dropFile(ImportFile file) async {
    if (await file.length() > _maxFileBytes) {
      throw const FormatException('invalidFile');
    }
    if (!mounted) return;
    final bytes = await file.readAsBytes();
    if (mounted) _readImportBytes(bytes, file.name);
  }

  void _readImportBytes(Uint8List bytes, String name) {
    if (bytes.length > _maxFileBytes) {
      throw const FormatException('invalidFile');
    }
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('invalidFile');
    }
    _input.text = text;
    _fileName = name;
    _consentConfirmed = false;
    _readSheet();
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

  void _readSheet({bool? hasHeader}) {
    final raw = _input.text.replaceFirst(RegExp(r'^\uFEFF'), '');
    var rows = <List<String>>[];
    if (raw.trim().isNotEmpty && raw.length <= _maxFileBytes) {
      try {
        rows = Csv()
            .decode(raw)
            .map((row) => row.map((value) => value.toString().trim()).toList())
            .toList();
      } on FormatException {
        // Keep invalid input editable.
      }
    }
    var count = rows.fold(
      0,
      (width, row) => row.length > width ? row.length : width,
    );
    if (count > 128) {
      rows = [];
      count = 0;
    }
    final first = rows.firstOrNull ?? const <String>[];
    final previous = _rows.firstOrNull ?? const <String>[];
    final sameLayout =
        count == _columnCount &&
        (!_hasHeader || first.join('\u0000') == previous.join('\u0000'));
    final header =
        hasHeader ??
        (sameLayout
            ? _hasHeader
            : count > 1 ||
                  first.any(
                    (value) => _ContactColumn.values.any(
                      (column) => column.matches(value),
                    ),
                  ));
    setState(() {
      _rows = rows;
      _columnCount = count;
      if (sameLayout && header == _hasHeader) return;
      _hasHeader = header;
      _columns.clear();
      if (count == 1) _columns[_ContactColumn.email] = 0;
      if (!header) return;
      for (final column in _ContactColumn.values) {
        final index = first.indexWhere(column.matches);
        if (index >= 0 && !_columns.containsValue(index)) {
          _columns[column] = index;
        }
      }
    });
  }

  List<Map<String, String>> _parseContacts() {
    if (_input.text.trim().isEmpty) throw const FormatException('emptyInput');
    if (_rows.isEmpty) throw const FormatException('invalidFile');
    if (!_columns.containsKey(_ContactColumn.email)) {
      throw const FormatException('emailColumnRequired');
    }
    String? valueAt(List<String> row, _ContactColumn column) {
      final index = _columns[column];
      if (index == null || index >= row.length) return null;
      final value = row[index];
      return value.isEmpty ? null : value;
    }

    final contacts = <Map<String, String>>[];
    final now = DateTime.now();
    for (var index = _hasHeader ? 1 : 0; index < _rows.length; index++) {
      final row = _rows[index];
      if (row.every((value) => value.isEmpty)) continue;
      final email = valueAt(row, _ContactColumn.email);
      final date = _consentDate(
        valueAt(row, _ContactColumn.date) ?? _date.text.trim(),
      );
      final source = valueAt(row, _ContactColumn.source) ?? _source.text.trim();
      final firstName = valueAt(row, _ContactColumn.firstName);
      final lastName = valueAt(row, _ContactColumn.lastName);
      if (email == null ||
          email.length > 254 ||
          !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email) ||
          date == null ||
          date.isAfter(now) ||
          source.isEmpty ||
          source.runes.length > 200 ||
          !_validName(firstName) ||
          !_validName(lastName)) {
        throw FormatException('invalidRow', null, index + 1);
      }
      contacts.add({
        'email': email,
        'consentedAt': date.toIso8601String(),
        'source': source,
        'firstName': ?firstName,
        'lastName': ?lastName,
      });
      if (contacts.length > _importLimit) {
        throw const FormatException('importLimit');
      }
    }
    if (contacts.isEmpty) throw const FormatException('emptyInput');
    return contacts;
  }

  bool _validName(String? value) =>
      value == null ||
      value.runes.length <= 100 &&
          !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(value);

  Future<void> _import() async {
    final contacts = _parseContacts();
    final data = {'contacts': contacts, 'consentConfirmed': _consentConfirmed};
    final encoded = jsonEncode(data);
    if (utf8.encode(encoded).length > 250000) {
      throw const FormatException('invalidFile');
    }
    final result = await widget.command('importContacts', data);
    if (!mounted) return;
    setState(() {
      _adding = false;
      _consentConfirmed = false;
      _fileName = null;
      _input.clear();
      _date.clear();
      _source.clear();
      _search.clear();
    });
    _readSheet();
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

  Widget _contactsGrid(BuildContext context) {
    final contactsById = {
      for (final contact in _contacts) contact['id']: contact,
    };
    final dateFormat = MaterialLocalizations.of(context);

    TrinaColumn column(String field, double width) => TrinaColumn(
      title: newsletterContactsText(field),
      field: field,
      width: width,
      type: TrinaColumnType.text(),
      enableEditingMode: false,
      enableSorting: false,
      enableContextMenu: false,
    );

    return SizedBox(
      height: (44.0 + _contacts.length * 32).clamp(112.0, 360.0),
      child: TrinaGrid(
        key: ObjectKey(_contacts),
        mode: TrinaGridMode.readOnly,
        configuration: SingleDataGridHeader.defaultTrinaGridConfiguration(
          context,
          Localizations.localeOf(context).languageCode,
        ),
        columns: [
          column('actions', 124)
            ..frozen = TrinaColumnFrozen.start
            ..renderer = (cell) {
              final contact = contactsById[cell.cell.value]!;
              return Row(
                children: [
                  IconButton(
                    onPressed: _busy ? null : () => _editNames(contact),
                    tooltip: newsletterContactsText('editNames'),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                  IconButton(
                    onPressed: _busy ? null : () => _remove(contact),
                    tooltip: newsletterContactsText('remove'),
                    icon: const Icon(Icons.person_remove_outlined, size: 18),
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                ],
              );
            },
          column('email', 240),
          column('firstName', 140),
          column('lastName', 140),
          column('consentDateColumn', 150),
          column('consentSourceColumn', 240),
        ],
        rows: [
          for (final contact in _contacts)
            TrinaRow(
              cells: {
                'actions': TrinaCell(value: contact['id']),
                'email': TrinaCell(value: contact['email']),
                'firstName': TrinaCell(value: contact['firstName'] ?? ''),
                'lastName': TrinaCell(value: contact['lastName'] ?? ''),
                'consentDateColumn': TrinaCell(
                  value: switch (DateTime.tryParse(
                    contact['consentedAt'] as String? ?? '',
                  )) {
                    final date? => dateFormat.formatCompactDate(date.toLocal()),
                    null => '',
                  },
                ),
                'consentSourceColumn': TrinaCell(
                  value: contact['source'] ?? '',
                ),
              },
            ),
        ],
      ),
    );
  }

  Future<void> _editNames(Map<String, dynamic> contact) async {
    var first = contact['firstName'] as String? ?? '';
    var last = contact['lastName'] as String? ?? '';
    final form = GlobalKey<FormState>();
    final changes = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(newsletterContactsText('editNames')),
        content: SizedBox(
          width: 420,
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (label, value, update) in [
                  ('firstName', first, (String value) => first = value),
                  ('lastName', last, (String value) => last = value),
                ])
                  TextFormField(
                    initialValue: value,
                    maxLength: 100,
                    textCapitalization: TextCapitalization.words,
                    onChanged: update,
                    validator: (text) => _validName(text?.trim())
                        ? null
                        : newsletterContactsText('invalidName'),
                    decoration: InputDecoration(
                      labelText: newsletterContactsText(label),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(CommonStrings.cancel),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState?.validate() != true) return;
              Navigator.pop(context, {
                'contactId': contact['id'],
                'firstName': first.trim().isEmpty ? null : first.trim(),
                'lastName': last.trim().isEmpty ? null : last.trim(),
              });
            },
            child: Text(CommonStrings.save),
          ),
        ],
      ),
    );
    if (!mounted || changes == null) return;
    await _run(() async {
      final result = await widget.command('updateContactNames', changes);
      await _load(_offset);
      if (mounted && result['updated'] != true) {
        setState(() => _error = newsletterContactsText('error'));
      }
    });
  }

  bool get _showColumnMapping =>
      _columnCount > 1 ||
      _hasHeader ||
      (_rows.length > 1 && !(_rows.first.firstOrNull ?? '').contains('@'));

  Widget _columnMapping() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        newsletterContactsText('mapColumns'),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(newsletterContactsText('headerRow')),
        value: _hasHeader,
        onChanged: _busy ? null : (value) => _readSheet(hasHeader: value),
      ),
      for (final field in _ContactColumn.values)
        InputDecorator(
          decoration: InputDecoration(
            labelText: newsletterContactsText(field.label),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              key: ValueKey('newsletter-contact-column-${field.name}'),
              isExpanded: true,
              value: _columns[field] ?? -1,
              onChanged: _busy
                  ? null
                  : (index) {
                      if (index == null) return;
                      setState(() {
                        _columns.removeWhere(
                          (key, value) => key == field || value == index,
                        );
                        if (index >= 0) _columns[field] = index;
                      });
                    },
              items: [
                DropdownMenuItem(
                  value: -1,
                  child: Text(newsletterContactsText('skipColumn')),
                ),
                for (var index = 0; index < _columnCount; index++)
                  DropdownMenuItem(
                    value: index,
                    child: Text(
                      _hasHeader &&
                              index < _rows.first.length &&
                              _rows.first[index].isNotEmpty
                          ? '${index + 1} · ${_rows.first[index]}'
                          : 'NewsletterContacts.columnNumber'.tr(
                              args: ['${index + 1}'],
                            ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ),
    ],
  );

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
        width: _adding ? 580 : 940,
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
                SizedBox(
                  height: 118,
                  child: EditorFileDropRegion(
                    enabled: !_busy,
                    active: true,
                    hint: EditorFileDropStrings.hint,
                    allowedExtensions: _allowedExtensions,
                    onFileDropped: (file) => _run(() => _dropFile(file)),
                    child: FileDropSurface(
                      height: 118,
                      prompt: CommonStrings.dropFileHereOrClick,
                      hint: 'CSV / TSV',
                      selectionLabel: _fileName,
                      onTap: _busy ? null : () => _run(_chooseFile),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _input,
                  enabled: !_busy,
                  onChanged: (_) {
                    _fileName = null;
                    _consentConfirmed = false;
                    _readSheet();
                  },
                  minLines: 3,
                  maxLines: 7,
                  maxLength: _maxFileBytes,
                  decoration: InputDecoration(
                    border: const OutlineInputBorder(),
                    labelText: newsletterContactsText('address'),
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 12),
                if (_showColumnMapping) ...[
                  _columnMapping(),
                  const SizedBox(height: 12),
                ],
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
                if (_contacts.isNotEmpty) _contactsGrid(context),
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
              TextButton.icon(
                onPressed: _busy ? null : () => _run(_export),
                icon: const Icon(Icons.download_outlined),
                label: Text(newsletterContactsText('export')),
              ),
              FilledButton.icon(
                onPressed: _busy ? null : () => _editImport(true),
                icon: const Icon(Icons.person_add_outlined),
                label: Text(newsletterContactsText('add')),
              ),
            ],
    );
  }
}
