import 'dart:convert';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_saver/file_saver.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:trina_grid/trina_grid.dart';
import 'package:uuid/uuid.dart';

import '../../services/import_file.dart';
import '../../widgets/app_dialog.dart';
import '../../widgets/drop_file.dart';
import '../_shared/common_strings.dart';
import '../_shared/editor_file_drop_region.dart';
import '../_shared/editor_file_drop_strings.dart';
import '../_shared/editor_action_bar.dart';
import '../single_data_grid/data_grid_action.dart';
import '../single_data_grid/pluto_abstract.dart';
import '../single_data_grid/single_data_grid_controller.dart';
import '../single_data_grid/single_table_data_grid.dart';

String newsletterContactsText(String key) => 'NewsletterContacts.$key'.tr();

String newsletterContactsCsv(Iterable<Map<String, dynamic>> contacts) {
  final includeActivity = contacts.any(
    (contact) => contact['activityConsentedAt'] != null,
  );
  final headers = [
    'email',
    'first_name',
    'last_name',
    'consented_at',
    'consent_source',
    if (includeActivity) ...[
      'activity_consented_at',
      'activity_consent_source',
    ],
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
        if (includeActivity) ...[
          cell(contact['activityConsentedAt']),
          cell(contact['activityConsentSource']),
        ],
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
  activityDate('activityDate', ['activity_consented_at']),
  activitySource('activitySource', ['activity_consent_source']),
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

class _NewsletterContact implements ITrinaRowModel {
  _NewsletterContact(this.data);

  final Map<String, dynamic> data;

  @override
  String get id => data['id'] as String;

  static String? name(Object? value) {
    final trimmed = (value as String?)?.trim();
    return trimmed == '' ? null : trimmed;
  }

  @override
  TrinaRow toTrinaRow(BuildContext context) => TrinaRow(
    cells: {
      for (final field in [
        'id',
        'email',
        'firstName',
        'lastName',
        'consentedAt',
        'source',
        'activityConsentedAt',
        'activityConsentSource',
      ])
        field: TrinaCell(value: data[field] ?? ''),
    },
  );

  @override
  String toBasicString() => data['email'] as String;

  @override
  Future<void> deleteMethod(BuildContext context) async =>
      throw UnsupportedError('Newsletter contacts are saved as a batch');

  @override
  Future<void> updateMethod(BuildContext context) async =>
      throw UnsupportedError('Newsletter contacts are saved as a batch');
}

bool _validContactName(String? value) =>
    value == null ||
    value.runes.length <= 100 &&
        !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(value);

class _NewsletterContactsDialogState extends State<NewsletterContactsDialog> {
  static const _pageSize = 100;
  SingleDataGridController<_NewsletterContact>? _grid;
  Map<String, _NewsletterContact> _original = {};
  late int _revision;
  bool _busy = false;
  bool _confirmingClose = false;
  String? _error;
  String? _notice;

  Future<void> _close() async {
    if (_busy || _confirmingClose) return;
    _confirmingClose = true;
    try {
      if (_grid?.hasUnsavedChanges == true &&
          !await confirmDiscardChanges(context)) {
        return;
      }
      if (mounted) Navigator.pop(context);
    } finally {
      _confirmingClose = false;
    }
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
      if (mounted) {
        setState(() => _error = newsletterContactsText(error.message));
      }
    } on FunctionException catch (error) {
      if (mounted) {
        setState(
          () => _error = newsletterContactsText(
            error.status == 409 ? 'changed' : 'error',
          ),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = newsletterContactsText('error'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<({int revision, List<Map<String, dynamic>> contacts})>
  _snapshot() async {
    final contacts = <Map<String, dynamic>>[];
    String? cutoff;
    String? after;
    int? revision;
    while (true) {
      final result = await widget.command('exportContacts', {
        'afterId': ?after,
        'asOf': ?cutoff,
        'organizerRevision': ?revision,
      });
      final asOf = result['asOf'] as String;
      final pageRevision = result['organizerRevision'] as int;
      if (cutoff != null && (cutoff != asOf || revision != pageRevision)) {
        throw const FormatException('changed');
      }
      cutoff = asOf;
      revision = pageRevision;
      final page = (result['contacts'] as List).cast<Map<String, dynamic>>();
      contacts.addAll(page);
      if (page.length < _pageSize) {
        return (revision: revision, contacts: contacts);
      }
      final next = page.last['id'] as String;
      if (next == after) throw const FormatException('error');
      after = next;
    }
  }

  Future<List<_NewsletterContact>> _load() async {
    final snapshot = await _snapshot();
    final contacts = snapshot.contacts.map(_NewsletterContact.new).toList();
    _original = {for (final contact in contacts) contact.id: contact};
    _revision = snapshot.revision;
    return contacts;
  }

  Future<void> _export() => _run(() async {
    final snapshot = await _snapshot();
    if (!mounted) return;
    await FileSaver.instance.saveFile(
      name: 'newsletter-contacts',
      bytes: Uint8List.fromList(
        utf8.encode('\uFEFF${newsletterContactsCsv(snapshot.contacts)}'),
      ),
      fileExtension: 'csv',
      mimeType: MimeType.csv,
    );
  });

  Future<void> _stageImport() async {
    final grid = _grid!;
    final imported = await showDialog<List<Map<String, String>>>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _NewsletterContactImportDialog(
        limit: _contactSaveLimit - grid.newRows.length,
      ),
    );
    if (!mounted || imported == null) return;
    final rows = [
      for (final contact in imported)
        _NewsletterContact({...contact, 'id': const Uuid().v4()})
            .toTrinaRow(context)
          ..cells[grid.firstColumnTypeId] = TrinaCell(value: 'delete'),
    ];
    grid.newRows.addAll(rows);
    grid.stateManager.appendRows(rows);
  }

  Future<void> _save() => _run(() async {
    final grid = _grid!;
    final removals = grid.deletedRows
        .map((row) => row.cells['id']!.value as String)
        .toList();
    final updates = <Map<String, dynamic>>[];
    final imports = <Map<String, dynamic>>[];
    for (final row in {
      ...grid.newRows,
      ...grid.updatedRows,
    }.difference(grid.deletedRows)) {
      final data = row.toJson();
      final firstName = _NewsletterContact.name(data['firstName']);
      final lastName = _NewsletterContact.name(data['lastName']);
      if (!_validContactName(firstName) || !_validContactName(lastName)) {
        throw const FormatException('invalidName');
      }
      final original = _original[data['id']];
      if (original == null) {
        imports.add({
          'email': data['email'],
          'consentedAt': data['consentedAt'],
          'source': data['source'],
          if (data['activityConsentedAt'] case final String date
              when date.isNotEmpty) ...{
            'activityConsentedAt': date,
            'activityConsentSource': data['activityConsentSource'],
            'activityConsentVersion': 1,
          },
          'firstName': ?firstName,
          'lastName': ?lastName,
        });
      } else if (firstName != original.data['firstName'] ||
          lastName != original.data['lastName']) {
        updates.add({
          'contactId': original.id,
          'firstName': firstName,
          'lastName': lastName,
          'previousFirstName': original.data['firstName'],
          'previousLastName': original.data['lastName'],
        });
      }
    }
    if ([
      removals.length,
      updates.length,
      imports.length,
    ].any((count) => count > _contactSaveLimit)) {
      throw const FormatException('saveLimit');
    }
    if (removals.isNotEmpty) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AppAlertDialog(
          title: Text(newsletterContactsText('remove')),
          content: Text(newsletterContactsText('confirmRemoveBatch')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(CommonStrings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(CommonStrings.save),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }
    final result = await widget.command('saveContacts', {
      'organizerRevision': _revision,
      'contacts': imports,
      'consentConfirmed': imports.isNotEmpty,
      'updates': updates,
      'removals': removals,
    });
    if (!mounted) return;
    _notice = imports.isEmpty
        ? CommonStrings.saved
        : 'NewsletterContacts.importResult'.tr(
            args: [result['added'].toString(), result['skipped'].toString()],
          );
    if ((result['activityUpdated'] as int? ?? 0) > 0) {
      _notice =
          "$_notice ${'NewsletterContacts.activityUpdated'.tr(args: [result['activityUpdated'].toString()])}";
    }
    try {
      await grid.reloadData();
    } catch (_) {
      if (!mounted) return;
      // The write succeeded. Retry the read from the grid's normal error screen.
      setState(() {
        _grid = null;
        _error = newsletterContactsText('error');
      });
    }
  });

  SingleDataGridController<_NewsletterContact> _createGrid() {
    TrinaColumn column(
      String title,
      String field,
      double width, {
      bool editable = false,
    }) => TrinaColumn(
      title: newsletterContactsText(title),
      field: field,
      width: width,
      type: TrinaColumnType.text(),
      readOnly: !editable,
      hide: field == 'id',
    );

    return SingleDataGridController(
      context: context,
      loadData: _load,
      fromPlutoJson: _NewsletterContact.new,
      firstColumnType: DataGridFirstColumn.delete,
      idColumn: 'id',
      refreshOnTabActivation: false,
      actionsExtended: DataGridActionsController(
        isAddActionPossible: () => false,
        areAllActionsEnabled: () => !_busy,
        saveAction: DataGridAction(
          name: CommonStrings.save,
          action: (_, [originalAction]) => _save(),
        ),
      ),
      headerChildren: [
        DataGridAction(
          name: newsletterContactsText('add'),
          isEnabled: () => !_busy && _grid!.newRows.length < _contactSaveLimit,
          action: (_, [originalAction]) => _stageImport(),
        ),
        DataGridAction(
          name: newsletterContactsText('export'),
          isEnabled: () => !_busy,
          afterRowCount: true,
          action: (_, [originalAction]) => _export(),
        ),
      ],
      exportOptions: ExportOptions(visible: false, fileName: ''),
      columns: [
        column('email', 'id', 0),
        column('email', 'email', 240),
        column('firstName', 'firstName', 140, editable: true),
        column('lastName', 'lastName', 140, editable: true),
        column('consentDateColumn', 'consentedAt', 160)
          ..formatter = (value) => switch (DateTime.tryParse(value as String)) {
            final date? => MaterialLocalizations.of(
              context,
            ).formatCompactDate(date.toLocal()),
            null => '',
          },
        column('consentSourceColumn', 'source', 200),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final grid = _grid ??= _createGrid();
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: AppAlertDialog(
        title: Text(newsletterContactsText('title')),
        onClose: _close,
        dismissible: !_busy,
        content: SizedBox(
          width: 940,
          height: (MediaQuery.sizeOf(context).height * .64).clamp(180.0, 540.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_notice case final notice?) Text(notice),
              if (_error case final error?)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              Expanded(
                child: FocusScope(
                  descendantsAreFocusable: !_busy,
                  child: AbsorbPointer(
                    absorbing: _busy,
                    child: SingleTableDataGrid(
                      grid,
                      key: ObjectKey(grid),
                      emptyMessage: newsletterContactsText('empty'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

const _contactSaveLimit = 100;

class _NewsletterContactImportDialog extends StatefulWidget {
  const _NewsletterContactImportDialog({required this.limit});
  final int limit;

  @override
  State<_NewsletterContactImportDialog> createState() =>
      _NewsletterContactImportDialogState();
}

class _NewsletterContactImportDialogState
    extends State<_NewsletterContactImportDialog> {
  static const _maxFileBytes = 120000;
  static const _allowedExtensions = ['csv', 'tsv'];
  final _input = TextEditingController();
  final _date = TextEditingController();
  final _source = TextEditingController();
  var _rows = <List<String>>[];
  var _columnCount = 0;
  var _hasHeader = false;
  final _columns = <_ContactColumn, int>{};
  var _busy = false;
  var _consentConfirmed = false;
  var _activityConfirmed = false;
  String? _error;
  String? _fileName;

  @override
  void dispose() {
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
    _activityConfirmed = false;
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
          !_validContactName(firstName) ||
          !_validContactName(lastName)) {
        throw FormatException('invalidRow', null, index + 1);
      }
      final rawActivityDate = valueAt(row, _ContactColumn.activityDate);
      final activitySource = valueAt(row, _ContactColumn.activitySource);
      final activityDate = rawActivityDate == null
          ? null
          : _consentDate(rawActivityDate);
      if ((rawActivityDate != null || activitySource != null) &&
          (!_activityConfirmed ||
              activityDate == null ||
              activityDate.isAfter(now) ||
              activitySource == null ||
              activitySource.runes.length > 200)) {
        throw FormatException('invalidRow', null, index + 1);
      }
      contacts.add({
        'email': email,
        'consentedAt': date.toIso8601String(),
        'source': source,
        if (activityDate != null && activitySource != null) ...{
          'activityConsentedAt': activityDate.toIso8601String(),
          'activityConsentSource': activitySource,
        },
        'firstName': ?firstName,
        'lastName': ?lastName,
      });
      if (contacts.length > widget.limit) {
        throw const FormatException('importLimit');
      }
    }
    if (contacts.isEmpty) throw const FormatException('emptyInput');
    return contacts;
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
                        _activityConfirmed = false;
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

  Future<void> _stage() async {
    final contacts = _parseContacts();
    if (utf8.encode(jsonEncode(contacts)).length > 250000) {
      throw const FormatException('invalidFile');
    }
    Navigator.pop(context, contacts);
  }

  @override
  Widget build(BuildContext context) {
    return AppAlertDialog(
      title: Text(newsletterContactsText('add')),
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
                  _activityConfirmed = false;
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
              if (_columns.containsKey(_ContactColumn.activityDate) ||
                  _columns.containsKey(_ContactColumn.activitySource))
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(newsletterContactsText('confirmActivity')),
                  value: _activityConfirmed,
                  onChanged: _busy
                      ? null
                      : (value) =>
                            setState(() => _activityConfirmed = value == true),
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
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(CommonStrings.cancel),
        ),
        FilledButton(
          onPressed: _busy || !_consentConfirmed ? null : () => _run(_stage),
          child: Text(newsletterContactsText('import')),
        ),
      ],
    );
  }
}
