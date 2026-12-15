import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timezone/timezone.dart' as tz;

import 'cancellation_api.dart';
import 'cancellation_strings.dart';

class CancellationPolicyEditor extends StatefulWidget {
  const CancellationPolicyEditor({
    super.key,
    required this.unit,
    this.api,
    this.organization = false,
  });

  final int unit;
  final CancellationApi? api;
  final bool organization;

  @override
  State<CancellationPolicyEditor> createState() =>
      _CancellationPolicyEditorState();
}

class _CancellationPolicyEditorState extends State<CancellationPolicyEditor> {
  late final _api = widget.api ?? CancellationApi(Supabase.instance.client);
  final _form = GlobalKey<FormState>();
  final _bands = <CancellationData>[];
  final _reasons = <CancellationData>[];
  final _selectedForms = <int>{};
  List<CancellationData> _forms = [];
  static const _newProfile = '00000000-0000-0000-0000-000000000000';
  int? _version, _profileVersion;
  String? _inherited;
  int _draftVersion = 0;
  List<CancellationData> _profiles = [];
  String _profile = _newProfile;
  bool _loading = true;
  bool _busy = false;
  bool _overlap = false;
  bool _simulationOnly = false;
  bool _showBreakdown = false;
  String _name = '', _terms = '', _zone = 'Europe/Prague';
  String _scope = 'disabled',
      _basis = 'net',
      _currency = 'CZK',
      _collection = 'CZK';
  String _start = 'occasion', _due = '14', _fallback = '0';
  String _fxMode = 'cnb',
      _fixingDate = '',
      _fixedRate = '',
      _fixingEvidence = '',
      _refundDue = '14';
  bool _allowFallback = false;
  DateTime _effective = DateTime.now();
  DateTime? _publishedEffective;

  String t(String key) => CancellationStrings.text(context, key);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({String? profile}) async {
    setState(() => _loading = true);
    final data = await ExceptionHandler.guard(
      context,
      futureFunction: () => _api.policy(
        widget.unit,
        profile: profile,
        organization: widget.organization,
      ),
    );
    if (!mounted) return;
    if (data != null) {
      final rules =
          ((data['draftRules'] ?? data['rules']) as Map?)
              ?.cast<String, dynamic>() ??
          {};
      final reasons =
          (rules['reasons'] as Map?) ??
          {
            'withdrawal': 'bands',
            'nonpayment': 'review',
            'organizer': 'review',
            'extraordinary': 'review',
            'no_show': 'review',
            'other': 'review',
          };
      _version = data['version'] as int;
      _profileVersion = data['profileVersion'] as int?;
      _inherited = data['inherited'] as String?;
      _draftVersion = data['draftVersion'] as int? ?? 0;
      _profile = data['profile'] as String? ?? _newProfile;
      _profiles = (data['profiles'] as List? ?? [])
          .map((p) => CancellationData.from(p as Map))
          .toList();
      _effective =
          DateTime.tryParse(data['draftEffectiveAt']?.toString() ?? '')
              ?.toLocal() ??
          DateTime.now();
      _name = rules['name'] as String? ?? '';
      _terms = rules['terms'] as String? ?? '';
      _scope =
          rules['scope'] as String? ??
          (widget.organization ? 'disabled' : 'inherit');
      _zone = rules['timezone'] as String? ?? _zone;
      _basis = rules['basis'] as String? ?? 'net';
      _currency = rules['currency'] as String? ?? 'CZK';
      _collection = rules['collectionCurrency'] as String? ?? _currency;
      _start = rules['startSource'] as String? ?? 'occasion';
      _due = (rules['dueDays'] ?? 14).toString();
      _refundDue = (rules['refundDueDays'] ?? rules['dueDays'] ?? 14)
          .toString();
      _fxMode = rules['fxMode'] as String? ?? 'cnb';
      _fixingDate = rules['fixingDate'] as String? ?? '';
      _fixedRate = rules['fixedRate']?.toString() ?? '';
      _fixingEvidence = rules['fixingEvidence'] as String? ?? '';
      _fallback = (rules['fallbackDays'] ?? 0).toString();
      _allowFallback = _fallback != '0';
      _simulationOnly = rules['simulationOnly'] == true;
      _showBreakdown = rules['showBreakdown'] == true;
      _publishedEffective = DateTime.tryParse(
        data['effectiveAt']?.toString() ?? '',
      );
      _forms = (data['forms'] as List? ?? [])
          .map((value) => CancellationData.from(value as Map))
          .toList();
      _selectedForms
        ..clear()
        ..addAll((rules['formIds'] as List? ?? []).cast<int>());
      _reasons
        ..clear()
        ..addAll(
          reasons.entries.map(
            (entry) => {'name': entry.key, 'method': entry.value},
          ),
        );
      _bands
        ..clear()
        ..addAll(
          (rules['bands'] as List? ?? []).map(
            (value) => CancellationData.from(value as Map),
          ),
        );
    }
    setState(() => _loading = false);
  }

  String? _number(String? input, {int limit = 99999, bool decimal = false}) {
    final raw = input?.trim().replaceAll(',', '.') ?? '';
    final valid = (decimal ? RegExp(r'^\d+(\.\d{1,2})?$') : RegExp(r'^\d+$'))
        .hasMatch(raw);
    final value = num.tryParse(raw);
    return valid && value != null && value <= limit ? null : t('number');
  }

  CancellationData? _validatedRules() {
    if (_form.currentState?.validate() != true) return null;
    final sorted =
        _bands
            .map(
              (band) => {
                ...band,
                'from': int.parse(band['from'].toString()),
                'to': int.parse(band['to'].toString()),
                if (band['method'] == 'percent' || band['method'] == 'fixed')
                  'value': num.parse(
                    band['value'].toString().replaceAll(',', '.'),
                  ),
              },
            )
            .toList()
          ..sort((a, b) => (a['from'] as int).compareTo(b['from'] as int));
    var last = -1;
    var overlap = false;
    for (final band in sorted) {
      final from = band['from'] as int;
      final to = band['to'] as int;
      overlap |= from <= last || to < from;
      last = to;
    }
    setState(() => _overlap = overlap);
    if (overlap) return null;
    return {
      'profileId': _profile,
      'name': _name.trim(),
      'terms': _terms.trim(),
      'scope': _scope,
      'formIds': _selectedForms.toList()..sort(),
      'basis': _basis,
      'timezone': _zone.trim(),
      'currency': _currency,
      'collectionCurrency': _collection,
      'startSource': _start,
      'dueDays': int.parse(_due),
      'refundDueDays': int.parse(_refundDue),
      'fxMode': _fxMode,
      if (_fxMode != 'cnb') 'fixingDate': _fixingDate.trim(),
      if (_fxMode == 'contract')
        'fixedRate': num.parse(_fixedRate.trim().replaceAll(',', '.')),
      if (_fxMode == 'contract') 'fixingEvidence': _fixingEvidence.trim(),
      'fallbackDays': _allowFallback ? int.parse(_fallback) : 0,
      'simulationOnly': _simulationOnly,
      'showBreakdown': _showBreakdown,
      'bands': sorted,
      'reasons': {
        for (final reason in _reasons)
          reason['name'].toString().trim(): reason['method'],
      },
    };
  }

  Future<void> _publish({bool draft = false}) async {
    final rules = _validatedRules();
    if (rules == null || _scope == 'forms' && _selectedForms.isEmpty) return;
    setState(() => _busy = true);
    final data = await ExceptionHandler.guard(
      context,
      futureFunction: () => draft
          ? _api.savePolicyDraft(
              widget.unit,
              _version!,
              _effective,
              rules,
              expectedDraft: _draftVersion,
              organization: widget.organization,
            )
          : _api.publish(
              widget.unit,
              _version!,
              _effective,
              rules,
              expectedDraft: _draftVersion,
              organization: widget.organization,
            ),
      showAsDialog: true,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (data != null) {
        _version = data['version'] as int;
        _profileVersion = data['profileVersion'] as int?;
        _draftVersion = data['draftVersion'] as int? ?? 0;
        _profile = data['profile'] as String? ?? _profile;
        _profiles = (data['profiles'] as List? ?? [])
            .map((p) => CancellationData.from(p as Map))
            .toList();
        _publishedEffective = DateTime.tryParse(
          data['effectiveAt']?.toString() ?? '',
        );
      }
    });
  }

  Future<void> _pickEffective() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _effective,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date != null && mounted) {
      final now = DateTime.now();
      final zone = tz.timeZoneDatabase.locations[_zone] ?? tz.local;
      final selectedDay = tz.TZDateTime(zone, date.year, date.month, date.day);
      final today = tz.TZDateTime.from(now, zone);
      final sameDay =
          today.year == date.year &&
          today.month == date.month &&
          today.day == date.day;
      setState(() => _effective = sameDay ? now : selectedDay);
    }
  }

  Future<void> _simulate() async {
    final rules = _validatedRules();
    if (rules == null) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _PolicySimulator(
        api: _api,
        unit: widget.unit,
        rules: rules,
        organization: widget.organization,
      ),
    );
  }

  Widget _choice(
    String key,
    String value,
    List<String> options,
    ValueChanged<String> change, {
    bool literal = false,
  }) => DropdownButtonFormField<String>(
    initialValue: value,
    isExpanded: true,
    decoration: InputDecoration(labelText: t(key)),
    items: options
        .map(
          (option) => DropdownMenuItem(
            value: option,
            child: Text(
              literal ? option : t(option),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        )
        .toList(),
    onChanged: _busy ? null : (next) => setState(() => change(next!)),
  );

  Widget _field(
    String key,
    String initial,
    ValueChanged<String> change, {
    String? Function(String?)? validate,
    bool number = false,
    int? length,
  }) => TextFormField(
    initialValue: initial,
    enabled: !_busy,
    decoration: InputDecoration(labelText: t(key)),
    maxLength: length,
    keyboardType: number
        ? const TextInputType.numberWithOptions(decimal: true)
        : null,
    validator: validate,
    onChanged: change,
  );

  Widget _band(CancellationData band) {
    final method = band['method'] as String;
    return Padding(
      key: ObjectKey(band),
      padding: const EdgeInsets.only(top: 8, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(),
          Row(
            children: [
              Expanded(
                child: _field(
                  'from',
                  band['from'].toString(),
                  (v) => band['from'] = v,
                  validate: _number,
                  number: true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _field(
                  'to',
                  band['to'].toString(),
                  (v) => band['to'] = v,
                  validate: _number,
                  number: true,
                ),
              ),
              IconButton(
                onPressed: _busy
                    ? null
                    : () => setState(() => _bands.remove(band)),
                tooltip: t('removeBand'),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
          _choice('method', method, const [
            'percent',
            'fixed',
            'zero',
            'review',
          ], (v) => band['method'] = v),
          if (method == 'percent' || method == 'fixed')
            _field(
              'value',
              (band['value'] ?? 0).toString(),
              (v) => band['value'] = v,
              validate: (v) => _number(
                v,
                decimal: true,
                limit: method == 'percent' ? 100 : 999999999,
              ),
              number: true,
            ),
          if (method == 'fixed') ...[
            _choice(
              'currency',
              band['currency'] as String? ?? _currency,
              const ['CZK', 'EUR'],
              (v) => band['currency'] = v,
              literal: true,
            ),
            _choice('per', band['per'] as String? ?? 'ticket', const [
              'ticket',
              'order',
            ], (v) => band['per'] = v),
          ],
        ],
      ),
    );
  }

  Widget _reason(CancellationData reason) {
    final name = reason['name'] as String;
    final builtIn =
        const [
          'withdrawal',
          'nonpayment',
          'organizer',
          'extraordinary',
          'no_show',
          'other',
        ].contains(name) &&
        reason['custom'] != true;
    return Column(
      key: ObjectKey(reason),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (builtIn)
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(t(name)))
        else
          _field(
            'reason',
            name,
            (v) => reason['name'] = v,
            length: 100,
            validate: (v) =>
                v == null || v.trim().isEmpty ? t('required') : null,
          ),
        Row(
          children: [
            Expanded(
              child: _choice('method', reason['method'] as String, const [
                'bands',
                'zero',
                'review',
              ], (v) => reason['method'] = v),
            ),
            IconButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _reasons.remove(reason)),
              tooltip: t('removeReason'),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_version == null)
      return Column(
        children: [
          Text(t('loadError')),
          TextButton(onPressed: _load, child: Text(t('refresh'))),
        ],
      );
    final locale = Localizations.localeOf(context).toLanguageTag();
    final date = DateFormat.yMd(locale);
    return Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_profiles.isNotEmpty)
            DropdownButtonFormField<String>(
              key: ValueKey(_profile),
              initialValue: _profile,
              isExpanded: true,
              decoration: InputDecoration(labelText: t('policies')),
              items: [
                DropdownMenuItem(
                  value: _newProfile,
                  child: Text(t('newPolicy')),
                ),
                for (final profile in _profiles)
                  DropdownMenuItem(
                    value: profile['id'] as String,
                    child: Text(profile['name'].toString()),
                  ),
              ],
              onChanged: _busy ? null : (value) => _load(profile: value),
            ),
          Text(
            _profileVersion == null
                ? t('unpublished')
                : '${t('published')} $_profileVersion · ${date.format(_publishedEffective!.toLocal())}',
          ),
          if (_draftVersion > 0) Text(t('draftSaved')),
          if (_scope == 'inherit' && _inherited != null) Text(_inherited!),
          _field(
            'name',
            _name,
            (v) => _name = v,
            length: 120,
            validate: (v) =>
                v == null || v.trim().isEmpty ? t('required') : null,
          ),
          _choice(
            'scope',
            _scope,
            widget.organization
                ? const ['disabled', 'unit']
                : const ['inherit', 'disabled', 'unit', 'forms'],
            (v) => _scope = v,
          ),
          if (_scope == 'forms')
            ..._forms.map(
              (form) => CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(form['label']?.toString() ?? '#${form['id']}'),
                value: _selectedForms.contains(form['id']),
                onChanged: _busy
                    ? null
                    : (value) => setState(() {
                        final id = form['id'] as int;
                        if (value == true) {
                          _selectedForms.add(id);
                        } else {
                          _selectedForms.remove(id);
                        }
                      }),
              ),
            ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('effective')),
            subtitle: Text(date.format(_effective.toLocal())),
            trailing: const Icon(Icons.calendar_today_outlined),
            onTap: _busy ? null : _pickEffective,
          ),
          const SizedBox(height: 12),
          Text(t('bands'), style: Theme.of(context).textTheme.titleMedium),
          Text(t('bandHelp')),
          _choice('basis', _basis, const ['gross', 'net'], (v) => _basis = v),
          ..._bands.map(_band),
          if (_overlap)
            Text(
              t('overlap'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: _busy
                  ? null
                  : () => setState(
                      () => _bands.add({
                        'from': 0,
                        'to': 0,
                        'method': 'percent',
                        'value': 0,
                        'per': 'ticket',
                        'currency': _currency,
                      }),
                    ),
              icon: const Icon(Icons.add),
              label: Text(t('addBand')),
            ),
          ),
          ExpansionTile(
            maintainState: true,
            tilePadding: EdgeInsets.zero,
            title: Text(t('advanced')),
            children: [
              _field('terms', _terms, (v) => _terms = v, length: 200),
              _choice('when', _start, const [
                'occasion',
                'first_service',
              ], (v) => _start = v),
              _field(
                'timezone',
                _zone,
                (v) => _zone = v,
                validate: (v) =>
                    tz.timeZoneDatabase.locations.containsKey(v?.trim())
                    ? null
                    : t('required'),
              ),
              _choice(
                'settlementCurrency',
                _currency,
                const ['CZK', 'EUR'],
                (v) => _currency = v,
                literal: true,
              ),
              _choice(
                'collectionCurrency',
                _collection,
                const ['CZK', 'EUR'],
                (v) => _collection = v,
                literal: true,
              ),
              _field(
                'dueDays',
                _due,
                (v) => _due = v,
                number: true,
                validate: (v) => _number(v, limit: 999),
              ),
              _field(
                'refundDueDays',
                _refundDue,
                (v) => _refundDue = v,
                number: true,
                validate: (v) => _number(v, limit: 999),
              ),
              _choice('fxMode', _fxMode, const [
                'cnb',
                'contract',
                'historical',
              ], (v) => _fxMode = v),
              if (_fxMode != 'cnb')
                _field(
                  'fixingDate',
                  _fixingDate,
                  (v) => _fixingDate = v,
                  validate: (v) {
                    final input = v?.trim() ?? '';
                    final date = DateTime.tryParse(input);
                    if (date == null ||
                        !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(input) ||
                        !date.toIso8601String().startsWith(input)) {
                      return t('required');
                    }
                    return null;
                  },
                ),
              if (_fxMode == 'contract') ...[
                _field(
                  'fixedRate',
                  _fixedRate,
                  (v) => _fixedRate = v,
                  number: true,
                  validate: (v) =>
                      (num.tryParse((v ?? '').replaceAll(',', '.')) ?? 0) <=
                              0 ||
                          !RegExp(r'^\d{1,7}([.,]\d{1,6})?$').hasMatch(v ?? '')
                      ? t('number')
                      : null,
                ),
                _field(
                  'fixingEvidence',
                  _fixingEvidence,
                  (v) => _fixingEvidence = v,
                  validate: (v) =>
                      (v ?? '').trim().isEmpty ? t('required') : null,
                  length: 1000,
                ),
              ],
              if (_fxMode == 'cnb')
                _choice(
                  'fallbackMode',
                  _allowFallback ? 'fallback' : 'wait',
                  const ['wait', 'fallback'],
                  (v) {
                    _allowFallback = v == 'fallback';
                    if (_allowFallback && _fallback == '0') _fallback = '3';
                  },
                ),
              if (_fxMode == 'cnb' && _allowFallback)
                _field(
                  'fallbackDays',
                  _fallback,
                  (v) => _fallback = v,
                  number: true,
                  validate: (v) => _number(v, limit: 99),
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(t('customerBreakdown')),
                value: _showBreakdown,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _showBreakdown = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(t('simulationOnly')),
                value: _simulationOnly,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _simulationOnly = v),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  t('reasons'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              ..._reasons.map(_reason),
              TextButton.icon(
                onPressed: _busy
                    ? null
                    : () => setState(
                        () => _reasons.add({
                          'name': '',
                          'method': 'review',
                          'custom': true,
                        }),
                      ),
                icon: const Icon(Icons.add),
                label: Text(t('addReason')),
              ),
            ],
          ),
          if (_busy) const LinearProgressIndicator(),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              OutlinedButton(
                onPressed: _busy ? null : _simulate,
                child: Text(t('simulate')),
              ),
              TextButton(
                onPressed: _busy ? null : () => _publish(draft: true),
                child: Text(t('saveDraft')),
              ),
              FilledButton(
                onPressed: _busy || _scope == 'forms' && _selectedForms.isEmpty
                    ? null
                    : _publish,
                child: Text(t('publish')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PolicySimulator extends StatefulWidget {
  const _PolicySimulator({
    required this.api,
    required this.unit,
    required this.rules,
    required this.organization,
  });
  final CancellationApi api;
  final int unit;
  final CancellationData rules;
  final bool organization;

  @override
  State<_PolicySimulator> createState() => _PolicySimulatorState();
}

class _PolicySimulatorState extends State<_PolicySimulator> {
  final _key = GlobalKey<FormState>();
  final _start = TextEditingController(
    text: DateTime.now()
        .add(const Duration(days: 30))
        .toIso8601String()
        .substring(0, 10),
  );
  final _days = TextEditingController(text: '30');
  final _gross = TextEditingController(text: '2000');
  final _net = TextEditingController(text: '1500');
  final _paid = TextEditingController(text: '1500');
  CancellationData? _result;
  bool _busy = false;
  String t(String key) => CancellationStrings.text(context, key);
  late String _reason =
      (widget.rules['reasons'] as Map).keys.firstOrNull?.toString() ??
      'withdrawal';
  late final String _currency = widget.rules['currency'] as String;

  @override
  void dispose() {
    _start.dispose();
    _days.dispose();
    _gross.dispose();
    _net.dispose();
    _paid.dispose();
    super.dispose();
  }

  Future<void> _calculate() async {
    if (_key.currentState?.validate() != true) return;
    final date = DateTime.parse(_start.text);
    final zone = tz.getLocation(widget.rules['timezone'] as String);
    final start = tz.TZDateTime(zone, date.year, date.month, date.day, 18);
    final effective = tz.TZDateTime(
      zone,
      date.year,
      date.month,
      date.day - int.parse(_days.text),
      12,
    );
    setState(() => _busy = true);
    final result = await ExceptionHandler.guard(
      context,
      futureFunction: () => widget.api.simulate(
        unit: widget.unit,
        organization: widget.organization,
        rules: widget.rules,
        startsAt: start,
        effectiveAt: effective,
        reason: _reason,
        lines: [
          {
            'currency': _currency,
            'gross': _gross.text.replaceAll(',', '.'),
            'net': _net.text.replaceAll(',', '.'),
          },
        ],
        movements: [
          {
            'kind': 'income',
            'currency': _currency,
            'amount': _paid.text.replaceAll(',', '.'),
          },
        ],
      ),
    );
    if (mounted)
      setState(() {
        _result = result;
        _busy = false;
      });
  }

  @override
  Widget build(BuildContext context) {
    return AppAlertDialog(
      title: Text(t('simulate')),
      scrollable: true,
      onClose: () => Navigator.pop(context),
      content: Form(
        key: _key,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              controller: _start,
              decoration: InputDecoration(
                labelText: t('modelStart'),
                hintText: '2027-01-15',
              ),
              validator: (v) =>
                  DateTime.tryParse(v ?? '') == null ? t('required') : null,
            ),
            TextFormField(
              controller: _days,
              decoration: InputDecoration(labelText: t('days')),
              keyboardType: TextInputType.number,
              validator: (v) =>
                  int.tryParse(v ?? '') == null ? t('number') : null,
            ),
            for (final entry in [
              ('gross', _gross),
              ('net', _net),
              ('paid', _paid),
            ])
              TextFormField(
                controller: entry.$2,
                decoration: InputDecoration(
                  labelText: '${t(entry.$1)} ($_currency)',
                ),
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                validator: (v) =>
                    !RegExp(r'^\d{1,9}([,.]\d{1,2})?$').hasMatch(v ?? '')
                    ? t('number')
                    : null,
              ),
            if ((widget.rules['reasons'] as Map).isNotEmpty)
              DropdownButtonFormField<String>(
                initialValue: _reason,
                isExpanded: true,
                decoration: InputDecoration(labelText: t('reason')),
                items: (widget.rules['reasons'] as Map).keys
                    .cast<String>()
                    .map(
                      (key) => DropdownMenuItem(
                        value: key,
                        child: Text(
                          const [
                                'withdrawal',
                                'nonpayment',
                                'organizer',
                                'extraordinary',
                                'no_show',
                                'other',
                              ].contains(key)
                              ? t(key)
                              : key,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (v) => setState(() => _reason = v!),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (_result case final data?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  data['fee'] == null
                      ? t('reviewStatus')
                      : '${t('fee')} ${data['fee']} $_currency',
                ),
                subtitle: data['balance'] == null
                    ? null
                    : Text('${t('proposal')} ${data['balance']} $_currency'),
              ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: _busy ? null : _calculate,
          child: Text(t('check')),
        ),
      ],
    );
  }
}
