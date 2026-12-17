part of 'cancellation_policy_editor.dart';

extension _Sections on CancellationPolicyEditorState {
  TextTheme get _text => Theme.of(context).textTheme;
  ColorScheme get _colors => Theme.of(context).colorScheme;

  String _dateLabel(DateTime? date, String zone) {
    if (date == null) return t('dateMissing');
    if (!OccasionTimeContext.availableLocationNames.contains(zone)) {
      return t('unknownZone');
    }
    final clock = OccasionTimeContext.named(zone);
    final local = clock.atInstant(date);
    return '${DateFormat.yMd(_locale).add_jm().format(local)} · $zone';
  }

  String _range(PolicyBand b, PolicyDraft rules) {
    if (!b.validBounds && !(b.lower == 100000 && b.to == null)) {
      return t('invalidRange');
    }
    if (b.lower == 0 && b.to == null)
      return t(
        rules.fields['startSource'] == 'occasion'
            ? 'untilStart'
            : 'untilService',
      );
    if (b.to == null && b.lower == 1) return t('oneOrMore');
    if (b.to == null) return '${b.from} ${t('orMore')}';
    if (b.lower == 0) {
      return '0-${b.to} ${t('dayUnit')} · ${t(rules.fields['startSource'] == 'occasion' ? 'untilStart' : 'untilService')}';
    }
    if (b.lower == b.upper) {
      return b.lower == 1 ? t('oneDay') : '${b.from} ${t('dayUnit')}';
    }
    return '${b.from}-${b.to} ${t('dayUnit')}';
  }

  String _number(dynamic raw) => formatExactDisplayNumber(
    raw.toString().replaceAll(',', '.'),
    locale: _locale,
  );
  String _fee(PolicyBand b, PolicyDraft rules) => switch (b.method) {
    'percent' => '${_number(b.amount)} %',
    'fixed' =>
      '${_number(b.amount)} ${b.currency ?? rules.currency} · ${t(b.per)}',
    _ => t(b.method),
  };

  String _reason(PolicyReason r) => r.label.trim().isNotEmpty
      ? r.label.trim()
      : CancellationStrings.reasonLabel(context, r.id);
  String _mode(PolicyDraft rules) => rules.value('scope') == 'disabled'
      ? 'disabled'
      : rules.financeEnabled
      ? 'staffMode'
      : 'modelOnly';
  String _source() {
    if (_showDraft) return t(_dirty ? 'unsaved' : 'draft');
    if (_scheduledIndex != null) {
      final item = _scheduled[_scheduledIndex!];
      return '${t('scheduled')} ${_dateLabel(DateTime.tryParse('${item['effectiveAt']}'), _shown.zone)} · v${item['version']}';
    }
    if (_effective == null) {
      return '${t('published')} ${_data?['profileVersion']} · ${t('notVerified')}';
    }
    return '${t('since')} ${_dateLabel(_effectiveSince, _effective!.zone)} · v${_data?['effectiveVersion']}';
  }

  Widget _message(String message, {bool warning = false}) => Container(
    margin: const EdgeInsets.symmetric(vertical: 6),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: warning ? _colors.errorContainer : _colors.secondaryContainer,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(
      message,
      semanticsLabel: message,
      style: _text.bodyMedium?.copyWith(
        color: warning
            ? _colors.onErrorContainer
            : _colors.onSecondaryContainer,
      ),
    ),
  );

  Widget _row(String name, String value, {bool emphasize = false}) => Container(
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: _colors.outlineVariant)),
    ),
    child: LayoutBuilder(
      builder: (context, box) {
        final narrow =
            box.maxWidth < MediaQuery.textScalerOf(context).scale(350);
        final label = Text(name, style: _text.bodyMedium);
        final detail = Text(
          value,
          textAlign: narrow ? TextAlign.start : TextAlign.end,
          style: _text.titleSmall?.copyWith(
            color: emphasize ? _colors.primary : null,
          ),
        );
        return narrow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [label, detail],
              )
            : Row(
                children: [
                  Expanded(flex: 5, child: label),
                  const SizedBox(width: 8),
                  Expanded(flex: 4, child: detail),
                ],
              );
      },
    ),
  );

  Widget _scheduleRow(PolicyDraft rules, [PolicyBand? band]) {
    final review = band == null || band.method == 'review';
    final fraction = band != null && band.method == 'percent' && band.validValue
        ? double.parse(band.amount.replaceAll(',', '.')) / 100
        : null;
    final period = Text(
      band == null ? t('atStart') : _range(band, rules),
      style: _text.bodyMedium,
    );
    final fee = Text(
      band == null ? t('review') : _fee(band, rules),
      style: review
          ? _text.bodyMedium?.copyWith(color: _colors.onSurfaceVariant)
          : _text.titleMedium?.copyWith(color: _colors.primary),
    );
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: LayoutBuilder(
          builder: (context, box) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (box.maxWidth <
                  MediaQuery.textScalerOf(context).scale(350)) ...[
                period,
                const SizedBox(height: 4),
                fee,
              ] else
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(child: period),
                    const SizedBox(width: 16),
                    Flexible(child: fee),
                  ],
                ),
              if (fraction != null) ...[
                const SizedBox(height: 6),
                ExcludeSemantics(
                  child: LinearProgressIndicator(
                    value: fraction,
                    minHeight: 5,
                    color: _colors.primary,
                    backgroundColor: _colors.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _heading(String name, [String? edit, _Page? page]) => Padding(
    padding: const EdgeInsets.only(top: 18, bottom: 6),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        Text(t(name), style: _text.titleMedium),
        if (edit != null && (_showDraft || !_hasDraft))
          _button(edit, () => _edit(page!)),
      ],
    ),
  );

  String _formName(CancellationData form) =>
      (form['formLabel'] ?? form['label'] ?? '#${form['id']}').toString();
  String _formFull(CancellationData f) => [
    if (f['occasionTitle'] != null) f['occasionTitle'],
    _formName(f),
  ].join(' · ');
  CancellationData _formById(int id) =>
      _forms.firstWhere((f) => f['id'] == id, orElse: () => {'id': id});
  List<CancellationData> _assigned(PolicyDraft r) => r.limited
      ? [for (final id in r.formIds) _formById(id)]
      : const {'unit', 'occasion'}.contains(r.value('scope'))
      ? _forms
      : [];

  Widget _formRow(CancellationData f, {bool select = false}) {
    final id = f['id'] as int;
    final map = _data?['currentByForm'] as Map?;
    final current = map?['$id'] as Map?;
    final date = DateTime.tryParse('${f['startsAt']}');
    final title = Text(_formName(f), style: _text.titleSmall);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (select)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: title,
            value: _draft.formIds.contains(id),
            onChanged: (checked) => _change(() {
              if (checked == true) {
                _draft.formIds.add(id);
              } else {
                _draft.formIds.remove(id);
              }
            }),
          )
        else
          title,
        if (f['occasionTitle'] != null && f['occasionTitle'] != _formName(f))
          Text(f['occasionTitle'].toString()),
        Text(_dateLabel(date, _shown.zone), style: _text.bodySmall),
        if (map?.containsKey('$id') != true)
          Text(t('notVerified'), style: _text.bodySmall)
        else if (_showDraft ||
            _scheduledIndex != null ||
            current?['profile'] != _profile)
          Text(
            '${t('nowUsing')} · ${current?['name'] ?? t('noPolicy')}',
            style: _text.bodySmall,
          ),
        if (widget.onOpenForm != null &&
            f['canOpenEditor'] == true &&
            (f['occasionLink'] as String? ?? '').isNotEmpty &&
            (f['formLink'] as String? ?? '').isNotEmpty)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: ValueKey('policy-form-$id'),
              icon: const Icon(Icons.open_in_new, size: 16),
              label: Text(t('openForm')),
              onPressed: () async {
                if (_dirty) {
                  final saved = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AppAlertDialog(
                      title: Text(t('unsaved')),
                      content: Text(t('leaveHelp')),
                      onClose: () => Navigator.pop(ctx),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: Text(t('stay')),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(t('saveDraft')),
                        ),
                      ],
                    ),
                  );
                  if (saved != true || !mounted) return;
                  await _save();
                  if (!mounted || _dirty) return;
                }
                await _run(() async {
                  final fresh = await _api.policy(_unit, profile: _profile);
                  if (!mounted) return;
                  final target = policyRows(fresh['forms'])
                      .where((v) => v['id'] == id && v['canOpenEditor'] == true)
                      .firstOrNull;
                  if (target == null) {
                    _error = 'loadError';
                    return;
                  }
                  await widget.onOpenForm!(target);
                  if (!mounted) return;
                  final updated = await _api.policy(_unit, profile: _profile);
                  if (!mounted) return;
                  // Refresh metadata without adopting a new write token for
                  // rules the editor has never displayed.
                  _forms = policyRows(updated['forms']);
                  _conflict =
                      _data?['version'] != updated['version'] ||
                      _data?['draftVersion'] != updated['draftVersion'];
                  _data = {
                    ..._data!,
                    'currentByForm': updated['currentByForm'],
                  };
                  _go(_Page.overview);
                }, 'loadError');
              },
            ),
          ),
        const SizedBox(height: 8),
      ],
    );
  }

  List<Widget> _overview() {
    final r = _shown;
    final rates = [...r.bands, ...r.gaps]
      ..sort((a, b) => b.lower!.compareTo(a.lower!));
    // A finite final review band followed by an uncovered period has
    // the same outcome on both sides. Collapse that outcome for reading
    // only. Editing and the publication diff retain the original limit.
    if (rates.length > 1 &&
        rates.first.to == null &&
        rates.first.method == 'review' &&
        rates[1].method == 'review' &&
        rates[1].upper != null &&
        rates[1].upper! + 1 == rates.first.lower) {
      rates.replaceRange(0, 2, [
        PolicyBand({'from': rates[1].lower, 'to': null, 'method': 'review'}),
      ]);
    }
    final selected = _assigned(r);
    final available = <String, String>{
      newPolicyProfile: t('newPolicy'),
      for (final p in _profiles)
        p['id'] as String:
            '${p['name']}${(p['draftVersion'] ?? 0) > 0 ? ' · ${t('draft')}' : ''}',
    };
    return [
      if (_contextual) ..._contextStatus(),
      if (!_contextual && _profiles.isNotEmpty)
        DropdownButtonFormField<String>(
          key: ValueKey((_profile, _selection)),
          initialValue: available.containsKey(_profile) ? _profile : null,
          isExpanded: true,
          decoration: InputDecoration(labelText: t('policies')),
          items: [
            for (final entry in available.entries)
              DropdownMenuItem(
                value: entry.key,
                child: Text(entry.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (value) async {
            if (value == null || value == _profile) return;
            if (await canLeave() && mounted) await _load(profile: value);
            if (mounted) _update(() => _selection++);
          },
        ),
      if (_empty) ...[
        const SizedBox(height: 24),
        Text(t('empty')),
        const SizedBox(height: 12),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: _button('create', () => _edit(_Page.details), primary: true),
        ),
      ] else ...[
        const SizedBox(height: 12),
        if (!_contextual ||
            (_showDraft || _scheduledIndex != null) && _contextMode(r) == 'own')
          Text(
            _hasStoredProfile ? _displayName : r.value('name'),
            style: _text.titleLarge,
          ),
        if (!_contextual || _showDraft || _scheduledIndex != null)
          Text(_source(), style: _text.bodySmall),
        Wrap(
          spacing: 6,
          children: [
            if (_hasStoredProfile && (!_contextual || _contextMode(r) == 'own'))
              _button('renamePolicy', _dirty ? null : _rename),
            if (_showDraft || _scheduledIndex != null)
              if (_effective != null ||
                  _scheduled.isEmpty && _published != null)
                _button('viewEffective', () {
                  _showDraft = false;
                  _scheduledIndex = null;
                  _go(_Page.overview);
                }),
            if (!_showDraft && _hasDraft)
              _button('viewDraft', () => _edit(_Page.overview)),
            for (final (i, s) in _scheduled.indexed)
              if (_scheduledIndex != i)
                _button(
                  'viewScheduled',
                  () {
                    _showDraft = false;
                    _scheduledIndex = i;
                    _go(_Page.overview);
                  },
                  identity: _scheduled.length == 1
                      ? null
                      : ValueKey('policy-viewScheduled-${s['version']}'),
                  label: _scheduled.length == 1
                      ? null
                      : '${t('viewScheduled')} · v${s['version']}',
                ),
          ],
        ),
        if (_contextual) ..._contextChoices(r),
        if (!_contextual || _contextMode(r) == 'own') ...[
          _message(
            '${t(_mode(r))}\n${t(switch (_mode(r)) {
              'disabled' => 'disabledHelp',
              'modelOnly' => 'modelHelp',
              _ => 'staffHelp',
            })}',
          ),
          if (!_contextual) ...[
            _heading('assignment', 'editScope', _Page.scope),
            if (r.value('scope') != 'forms' || selected.isEmpty)
              Text(t(r.scopeChoice)),
            if (selected.length <= 3)
              ...selected.map((f) => _formRow(f))
            else
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('${t('forms')} · ${selected.length}'),
                children: [for (final f in selected) _formRow(f)],
              ),
          ],
          if (!_showDraft &&
              _scheduledIndex == null &&
              _effective != null &&
              _profile != newPolicyProfile &&
              _data?['effectiveVersion'] is int &&
              (!_contextual ||
                  (_data?['current'] as Map?)?['profile'] == _profile) &&
              const {'unit', 'occasion', 'forms'}.contains(r.value('scope')))
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: _button('backfill', () {
                _backfill = _Backfill();
                _go(_Page.backfill);
              }),
            ),
          _heading('bands', 'editRates', _Page.rates),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: _colors.surfaceContainerLow,
              border: Border.all(color: _colors.outlineVariant),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t(
                    r.value('startSource') == 'occasion'
                        ? 'beforeOccasion'
                        : 'beforeService',
                  ),
                  style: _text.labelLarge?.copyWith(
                    color: _colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                for (final band in rates) _scheduleRow(r, band),
                _scheduleRow(r),
                Divider(height: 16, color: _colors.outlineVariant),
                Text(
                  '${t('basis')} · ${t(r.value('basis'))}. ${t('partialHelp')}',
                  style: _text.bodySmall?.copyWith(
                    color: _colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          _heading('reasons', 'editReasons', _Page.reasons),
          for (final reason in r.reasons)
            _row(
              _reason(reason),
              t(reason.method == 'bands' ? 'useBands' : reason.method),
            ),
          const SizedBox(height: 8),
          Text(t('nonpaymentHint'), style: _text.bodySmall),
          _heading('finance', 'editFinance', _Page.finance),
          for (final entry in _financeSummary(r).entries)
            _row(t(entry.key), entry.value),
          _heading('details', 'editDetails', _Page.details),
          if (_showDraft) _row(t('effective'), _dateLabel(_date, r.zone)),
          if (r.value('terms').isNotEmpty) _row(t('terms'), r.value('terms')),
        ],
      ],
    ];
  }

  Map<String, String> _financeSummary(PolicyDraft r) => {
    'mode': t(_mode(r)),
    'testOrderCurrency': r.currency,
    'dueDays': r.value('dueDays'),
    'refundDueDays': r.value('refundDueDays'),
    'fxMode': t(r.value('fxMode')),
    if (r.value('fxMode') != 'cnb')
      'fixingDate': DateFormat.yMd(_locale)
          .format(DateTime.parse(r.value('fixingDate'))),
    if (r.value('fxMode') == 'contract') ...{
      'fixedRate': _number(r.value('fixedRate')),
      'fixingEvidence': r.value('fixingEvidence'),
    },
    if (r.value('fxMode') == 'cnb')
      'fallbackMode': r.value('fallbackDays') == '0'
          ? t('wait')
          : '${t('fallback')} · ${r.value('fallbackDays')} ${t('dayUnit')}',
    'customerBreakdown': t(r.fields['showBreakdown'] == true ? 'yes' : 'no'),
    'when': t(r.value('startSource')),
    'timezone': r.zone,
  };

  Map<String, String> _summary(PolicyDraft? r) => r == null
      ? {}
      : {
          if (_contextual) t('scope'): t(_contextChoiceKey(_contextMode(r))),
          if (!_contextual || _contextMode(r) == 'own') ...{
            if (!_hasStoredProfile) t('name'): r.value('name'),
            t('unpaidReservationFree'): t(
              r.fields['unpaidReservationFree'] == true ? 'yes' : 'no',
            ),
            if (!_contextual)
              t('scope'): [
                t(r.scopeChoice),
                if (r.limited)
                  for (final id in r.formIds) _formFull(_formById(id)),
              ].join(' · '),
            t('basis'): t(r.value('basis')),
            for (final b in r.bands) _range(b, r): _fee(b, r),
            for (final reason in r.reasons)
              '${t('reason')} · ${_reason(reason)}': t(
                reason.method == 'bands' ? 'useBands' : reason.method,
              ),
            for (final entry in _financeSummary(r).entries)
              t(entry.key): entry.value,
            t('terms'): r.value('terms'),
          },
        };

  PolicyDraft? _beforePublication() {
    var previous = _data?.containsKey('effectiveRules') == true
        ? _effective
        : _effective ?? _published;
    DateTime? latest;
    for (final item in _scheduled) {
      final starts = DateTime.tryParse(item['effectiveAt'].toString());
      if (starts == null ||
          starts.isAfter(_date) ||
          latest != null && !starts.isAfter(latest)) {
        continue;
      }
      latest = starts;
      previous = PolicyDraft(CancellationData.from(item['rules'] as Map));
    }
    return previous;
  }

  String _assignmentName(Object? raw) {
    if (raw is! Map) return t('noPolicy');
    final name = raw['name'];
    return raw['scope'] == 'disabled'
        ? '${name ?? t('noPolicy')} · ${t('disabled')}'
        : name?.toString() ?? t('noPolicy');
  }

  List<Widget> _comparison() {
    final compare = _page == _Page.compare;
    final latest = _remote?['draftRules'] ?? _remote?['rules'];
    final previous = compare
        ? latest == null
              ? null
              : PolicyDraft(CancellationData.from(latest as Map))
        : _beforePublication();
    final before = _summary(previous);
    final after = _summary(_draft);
    final changed = {
      ...before.keys,
      ...after.keys,
    }.where((key) => (before[key] ?? '') != (after[key] ?? ''));
    return [
      Text(t(compare ? 'compare' : 'changes'), style: _text.titleLarge),
      if (compare) Text(t('compareHelp')) else Text(t('newBookings')),
      _row(t('effective'), _dateLabel(_date, _draft.zone)),
      if (_draft.financeEnabled && previous?.financeEnabled != true)
        _message(t('activating')),
      if (!compare)
        for (final item in _scheduled)
          if (DateTime.tryParse(item['effectiveAt'].toString())
              case final date?)
            if (!_date.isAfter(date))
              _row(t('replacesScheduled'), _dateLabel(date, _draft.zone)),
      if (changed.isEmpty) Text(t('unchanged')),
      for (final key in changed)
        _row(
          key,
          '${before[key] ?? '−'} → ${after[key] ?? '−'}',
          emphasize: true,
        ),
      if (!compare) ...[
        _heading('changeImpact'),
        if (policyRows(_impact?['assignments']).isEmpty) Text(t('unchanged')),
        for (final a in policyRows(_impact?['assignments'])) ...[
          _row(
            _formFull(_formById(a['formId'] as int)),
            '${_assignmentName(a['before'])} → ${_assignmentName(a['after'])}',
          ),
          if (a['transitionAt'] != null)
            Text(
              _dateLabel(
                DateTime.tryParse(a['transitionAt'].toString()),
                _draft.zone,
              ),
            ),
          if (a['conflict'] == true)
            _message(t('assignmentConflict'), warning: true)
          else if (!_contextual &&
              a['before']?['scope'] == 'unit' &&
              a['after']?['scope'] == 'forms')
            Text(t('exceptions')),
        ],
        if (_conflicting)
          CheckboxListTile(
            key: const ValueKey('policy-confirmAssignment'),
            value: _accepted,
            onChanged: (value) => _update(() => _accepted = value == true),
            title: Text(t('acceptAssignment')),
          ),
      ],
    ];
  }

  String? _problem(_Page page) {
    final r = _draft;
    switch (page) {
      case _Page.details:
        if (r.value('name').trim().isEmpty) return 'required';
      case _Page.scope:
        if (!_contextual &&
            r.limited &&
            (r.formIds.isEmpty ||
                r.formIds.any((id) => !_forms.any((f) => f['id'] == id)))) {
          return 'selectForm';
        }
      case _Page.rates:
        if (r.bands.any((b) => !b.validBounds)) return 'invalidRange';
        if (r.bands.any((b) => !b.validValue)) return 'number';
        if (r.bands.any(
          (b) => r.bands.any((other) => b.overlap(other) != null),
        ))
          return 'overlap';
      case _Page.reasons:
        if (r.reasons.any((r) => r.id.trim().isEmpty)) return 'required';
        if (r.reasons.any(r.duplicate) ||
            r.reasons.map(_reason).toSet().length != r.reasons.length) {
          return 'duplicateReason';
        }
      case _Page.finance:
        if (!OccasionTimeContext.availableLocationNames.contains(r.zone)) {
          return 'unknownZone';
        }
        if ([
              'dueDays',
              'refundDueDays',
            ].any((k) => !RegExp(r'^\d{1,3}$').hasMatch(r.value(k))) ||
            !RegExp(r'^\d{1,2}$').hasMatch(r.value('fallbackDays'))) {
          return 'number';
        }
        if (r.value('fxMode') != 'cnb') {
          final date = r.value('fixingDate');
          if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date) ||
              DateTime.tryParse(date)?.toIso8601String().startsWith(date) !=
                  true) {
            return 'fixingDate';
          }
          if (r.value('fxMode') == 'contract') {
            final rate = r.value('fixedRate').replaceAll(',', '.');
            if (!RegExp(r'^\d{1,7}(\.\d{1,6})?$').hasMatch(rate) ||
                num.parse(rate) <= 0) {
              return 'number';
            }
            if (r.value('fixingEvidence').trim().isEmpty) return 'required';
          }
        }
      default:
        break;
    }
    return null;
  }

  Widget _field(
    String key, {
    String? value,
    ValueChanged<String>? change,
    bool numeric = false,
    int? length,
    String? error,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: TextFormField(
      key: ValueKey(key),
      initialValue: value ?? _draft.value(key),
      keyboardType: numeric
          ? const TextInputType.numberWithOptions(decimal: true)
          : null,
      maxLength: length,
      decoration: InputDecoration(
        labelText: t(key),
        errorText: error,
        errorMaxLines: 4,
      ),
      onChanged: (v) => _change(() {
        if (change != null) {
          change(v);
        } else {
          _draft.fields[key] = v;
        }
      }),
    ),
  );

  Widget _choice(
    String key,
    List<String> options, {
    String? value,
    ValueChanged<String>? change,
    String? label,
    bool literal = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: DropdownButtonFormField<String>(
      key: ValueKey((key, value ?? _draft.value(key))),
      isExpanded: true,
      initialValue: value ?? _draft.value(key),
      decoration: InputDecoration(labelText: t(label ?? key)),
      items: [
        for (final option in options)
          DropdownMenuItem(
            value: option,
            child: Text(
              literal ? option : t(option == 'bands' ? 'useBands' : option),
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (v) => _change(() {
        if (change != null) {
          change(v!);
        } else {
          _draft.fields[key] = v;
        }
      }),
    ),
  );

  List<Widget> _section() {
    final r = _draft;
    final visible =
        [
          ..._forms,
          for (final id in r.formIds)
            if (!_forms.any((f) => f['id'] == id)) {'id': id},
        ]..sort(
          (a, b) => (r.formIds.contains(b['id']) ? 1 : 0).compareTo(
            r.formIds.contains(a['id']) ? 1 : 0,
          ),
        );
    final filtered = visible.where(
      (f) => _formFull(f).toLowerCase().contains(_search.toLowerCase()),
    );
    final title = switch (_page) {
      _Page.details => 'details',
      _Page.rates => 'bands',
      _Page.scope => 'assignment',
      _Page.finance => 'finance',
      _ => 'reasons',
    };
    return [
      Text(t(title), style: _text.titleLarge),
      Text(t(_dirty ? 'unsaved' : 'draft'), style: _text.bodySmall),
      const SizedBox(height: 8),
      if (_page == _Page.details) ...[
        if (!_contextual && _published == null && _data?['draftRules'] == null)
          Text(t('newHelp')),
        if (!_hasStoredProfile) _field('name', length: 120),
        _field('terms', length: 200),
        _dateControl(
          'effective',
          _date,
          r.zone,
          (value) => _change(() => _date = value),
        ),
      ],
      if (_page == _Page.rates) _rates(r),
      if (_page == _Page.scope) ...[
        _choice(
          'scope',
          ['disabledUnit', 'disabledForms', 'unit', 'forms'],
          value: r.scopeChoice,
          change: r.setScope,
        ),
        if (r.limited) ...[
          Text('${t('selected')} · ${r.formIds.length}'),
          TextField(
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              labelText: t('searchForms'),
            ),
            onChanged: (v) => _update(() => _search = v.trim()),
          ),
          if (filtered.isEmpty) Text(t('noForms')),
          for (final form in filtered)
            KeyedSubtree(
              key: ValueKey(form['id']),
              child: _formRow(form, select: true),
            ),
        ],
      ],
      if (_page == _Page.reasons) ...[
        Text(t('nonpaymentHint')),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(t('unpaidReservationFree')),
          subtitle: Text(t('unpaidReservationFreeHelp')),
          value: r.fields['unpaidReservationFree'] == true,
          onChanged: (value) =>
              _change(() => r.fields['unpaidReservationFree'] = value),
        ),
        for (final reason in r.reasons)
          Column(
            key: ObjectKey(reason),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Divider(height: 24),
              if (PolicyReason.defaults.containsKey(reason.key))
                Text(_reason(reason), style: _text.titleSmall)
              else
                _field(
                  'reasonName',
                  value: _reason(reason),
                  change: (v) => reason.label = v,
                  length: 100,
                  error: r.duplicate(reason) ? t('duplicateReason') : null,
                ),
              Row(
                children: [
                  Expanded(
                    child: _choice(
                      'method',
                      ['bands', 'zero', 'review'],
                      value: reason.method,
                      change: (v) => reason.method = v,
                    ),
                  ),
                  IconButton(
                    tooltip: t('removeReason'),
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _change(() => r.reasons.remove(reason)),
                  ),
                ],
              ),
            ],
          ),
        _button(
          'addReason',
          () => _change(() => r.reasons.add(PolicyReason(null, 'review', ''))),
        ),
      ],
      if (_page == _Page.finance) ...[
        _choice(
          'mode',
          ['modelOnly', 'staffMode'],
          value: _mode(r),
          change: (v) => r.fields['simulationOnly'] = v == 'modelOnly',
        ),
        Text(t(r.fields['simulationOnly'] == true ? 'modelHelp' : 'staffHelp')),
        _choice('startSource', ['occasion', 'first_service'], label: 'when'),
        _field('timezone'),
        _choice(
          'currency',
          ['CZK', 'EUR'],
          literal: true,
          label: 'testOrderCurrency',
        ),
        Text(t('orderCurrencyHelp')),
        _field('dueDays', numeric: true),
        _field('refundDueDays', numeric: true),
        _choice('fxMode', ['cnb', 'contract', 'historical']),
        if (r.value('fxMode') != 'cnb') _field('fixingDate'),
        if (r.value('fxMode') == 'contract') ...[
          _field('fixedRate', numeric: true),
          _field('fixingEvidence', length: 1000),
        ],
        if (r.value('fxMode') == 'cnb') ...[
          _choice(
            'fallbackMode',
            ['wait', 'fallback'],
            value: r.value('fallbackDays') == '0' ? 'wait' : 'fallback',
            change: (v) => r.fields['fallbackDays'] = v == 'wait' ? 0 : 3,
          ),
          if (r.value('fallbackDays') != '0')
            _field('fallbackDays', numeric: true),
        ],
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(t('customerBreakdown')),
          value: r.fields['showBreakdown'] == true,
          onChanged: (v) => _change(() => r.fields['showBreakdown'] = v),
        ),
      ],
    ];
  }
}
