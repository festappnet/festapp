part of 'cancellation_policy_editor.dart';

class _Scenario {
  _Scenario(this.rules, this.forms)
    : reason =
          rules.reasons.where((r) => r.id == 'withdrawal').firstOrNull?.id ??
          rules.reasons.firstOrNull?.id ??
          'other' {
    select(forms.firstOrNull);
  }

  final PolicyDraft rules;
  final List<CancellationData> forms;
  int? selected;
  DateTime? start;
  DateTime cancellation = DateTime.now().toUtc();
  String reason;
  final amounts = {'gross': '5000', 'net': '4500', 'paid': '0'};
  CancellationData? result;
  bool get firstService => rules.value('startSource') == 'first_service';

  void select(CancellationData? form) {
    selected = form?['id'] as int?;
    start = firstService ? null : DateTime.tryParse('${form?['startsAt']}');
    result = null;
  }
}

extension _Simulation on CancellationPolicyEditorState {
  Widget _dateControl(
    String label,
    DateTime? date,
    String zone,
    ValueChanged<DateTime> change,
  ) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(t(label)),
    subtitle: Text(date == null ? t('chooseTime') : _dateLabel(date, zone)),
    trailing: const Icon(Icons.calendar_today_outlined),
    onTap: () async {
      if (!OccasionTimeContext.availableLocationNames.contains(zone)) {
        _update(() => _error = 'unknownZone');
        return;
      }
      final clock = OccasionTimeContext.named(zone);
      final local = date == null ? clock.now() : clock.atInstant(date);
      final day = await showDatePicker(
        context: context,
        initialDate: local,
        firstDate: DateTime(1900),
        lastDate: DateTime(2200),
      );
      if (!mounted || day == null) return;
      final time = await showTimePicker(
        context: context,
        initialTime: TimeOfDay.fromDateTime(local),
      );
      if (!mounted || time == null) return;
      final choices = clock.instantsForWallTime(
        DateTime.utc(day.year, day.month, day.day, time.hour, time.minute),
      );
      if (choices.length != 1) {
        _update(() => _error = 'invalidTime');
        return;
      }
      change(choices.single);
    },
  );

  void _simulate() {
    if (_showDraft && _validated() == null) return;
    final rules = _shown;
    _scenario = _Scenario(rules, _assigned(rules));
    _go(_Page.simulation);
  }

  Future<void> _calculate() async {
    final s = _scenario!;
    if (_form.currentState?.validate() != true) return;
    if (s.start == null) {
      _update(() => _error = 'modelHelpDate');
      return;
    }
    final currency = s.rules.currency;
    await _run(() async {
      final result = await _api.simulate(
        unit: _unit,
        rules: {
          ...(_contextual ? _anchoredRules(s.rules) : s.rules.toJson(_profile)),
          'collectionCurrency': currency,
        },
        startsAt: s.start!,
        effectiveAt: s.cancellation,
        reason: s.reason,
        lines: [
          {
            'currency': currency,
            for (final key in ['gross', 'net'])
              key: s.amounts[key]!.replaceAll(',', '.'),
          },
        ],
        movements: [
          {
            'kind': 'income',
            'currency': currency,
            'amount': s.amounts['paid']!.replaceAll(',', '.'),
          },
        ],
      );
      if (!mounted) return;
      s.result = result;
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }, 'calculationError');
  }

  List<Widget> _simulation() {
    final s = _scenario!;
    final r = s.rules;
    void change(VoidCallback update) => _update(() {
      s.result = null;
      _error = null;
      update();
    });
    return [
      Text(t('simulate'), style: _text.titleLarge),
      Text('${r.value('name')} · ${_source()}'),
      Text(t('simulationHelp'), style: _text.bodySmall),
      if (s.result case final result?) ...[
        _heading('breakdown'),
        ..._result(s, result),
      ],
      if (s.forms.isNotEmpty)
        DropdownButtonFormField<int>(
          isExpanded: true,
          initialValue: s.selected ?? 0,
          decoration: InputDecoration(labelText: t('form')),
          items: [
            for (final f in s.forms)
              DropdownMenuItem(
                value: f['id'] as int,
                child: Text(_formFull(f), overflow: TextOverflow.ellipsis),
              ),
            DropdownMenuItem(value: 0, child: Text(t('customModel'))),
          ],
          onChanged: (v) => change(
            () => s.select(s.forms.where((f) => f['id'] == v).firstOrNull),
          ),
        ),
      if (s.start == null) Text(t('modelHelpDate')),
      _dateControl(
        s.firstService ? 'firstServiceDate' : 'modelStart',
        s.start,
        r.zone,
        (v) => change(() => s.start = v),
      ),
      _dateControl(
        'modelCancel',
        s.cancellation,
        r.zone,
        (v) => change(() => s.cancellation = v),
      ),
      if (r.reasons.isNotEmpty)
        DropdownButtonFormField<String>(
          isExpanded: true,
          initialValue: s.reason,
          decoration: InputDecoration(labelText: t('reason')),
          items: [
            for (final reason in r.reasons)
              DropdownMenuItem(
                value: reason.id,
                child: Text(_reason(reason), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (v) => change(() => s.reason = v!),
        ),
      Form(
        key: _form,
        child: Column(
          children: [
            for (final key in s.amounts.keys)
              TextFormField(
                initialValue: s.amounts[key],
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: '${t(key)} (${r.currency})',
                  errorMaxLines: 3,
                ),
                validator: (v) {
                  if (!RegExp(r'^\d{1,9}([,.]\d{1,2})?$').hasMatch(v ?? '')) {
                    return t('number');
                  }
                  final gross = num.tryParse(
                    s.amounts['gross']!.replaceAll(',', '.'),
                  );
                  if (key == 'net' &&
                      gross != null &&
                      num.parse(v!.replaceAll(',', '.')) > gross) {
                    return t('invalidDiscount');
                  }
                  return null;
                },
                onChanged: (v) => change(() => s.amounts[key] = v),
              ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _result(_Scenario s, CancellationData data) {
    final r = s.rules;
    final currency = r.currency;
    final balance = num.tryParse('${data['balance']}');
    final reason = r.reasons.where((v) => v.id == s.reason).firstOrNull;
    final basis = r.value('basis');
    final band = data['band'] as Map?;
    return [
      if (data['days'] != null) _row(t('days'), '${data['days']}'),
      if (data['status'] == 'waiting_rate')
        _message(t('waitingRate'))
      else if (data['fee'] == null || balance == null)
        _message(
          '${t('review')} · ${t(reason?.method != 'bands'
              ? 'reviewReason'
              : !s.cancellation.isBefore(s.start!)
              ? 'atStart'
              : band == null
              ? 'reviewGap'
              : 'reviewDay')}',
        )
      else ...[
        _row(t(basis), '${_number(s.amounts[basis])} $currency'),
        _row(
          t('fee'),
          [
            if (band != null) _fee(PolicyBand(CancellationData.from(band)), r),
            '${_number(data['fee'])} $currency',
          ].join(' · '),
        ),
        _row(
          t('paid'),
          '${_number(data['paid'] ?? s.amounts['paid'])} $currency',
        ),
        _message(
          balance == 0
              ? t('even')
              : '${t(balance.isNegative ? 'modelRefund' : 'modelDue')} · ${_number(balance.abs())} $currency',
        ),
      ],
      if (const {'fallback', 'previous'}.contains(data['fx']?['mode']))
        _row(
          t(data['fx']['mode'] == 'previous' ? 'previousFixing' : 'fallback'),
          '${data['fx']['fixingOn']} · ${data['fx']['ageDays']} ${t('dayUnit')}',
        ),
      if (r.fields['simulationOnly'] == true) Text(t('modelHelp')),
    ];
  }
}
