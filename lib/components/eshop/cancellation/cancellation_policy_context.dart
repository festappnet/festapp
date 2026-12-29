part of 'cancellation_policy_editor.dart';

/// The target comes from the settings page. A copied policy can supply the
/// rates and wording, but never its original profile or other assignments.
extension _PolicyContext on CancellationPolicyEditorState {
  String get _ownScope => widget.form == null ? 'occasion' : 'forms';

  String _contextMode(PolicyDraft rules) => switch (rules.value('scope')) {
    'inherit' =>
      rules.value('inheritFrom') == 'unit' ? 'inheritOrganizer' : 'inherit',
    'disabled' => 'disabled',
    _ => 'own',
  };

  String _contextChoiceKey(String mode) => switch (mode) {
    'inherit' => widget.form == null ? 'inheritUnit' : 'inheritEvent',
    'inheritOrganizer' => 'inheritUnit',
    'disabled' => 'withoutPolicy',
    _ => widget.form == null ? 'ownEvent' : 'ownForm',
  };

  CancellationData _target(String mode) => {
    'scope': switch (mode) {
      'own' => _ownScope,
      'inheritOrganizer' => 'inherit',
      _ => mode,
    },
    if (mode == 'inheritOrganizer') 'inheritFrom': 'unit',
    'occasionId': widget.occasion,
    'formIds': [if (widget.form != null) widget.form!],
  };

  PolicyDraft _contextBase(CancellationData data) {
    final effectiveRules = data['effectiveRules'] as Map?;
    final mode =
        widget.form != null &&
            data['mode'] == 'inherit' &&
            effectiveRules?['inheritFrom'] == 'unit'
        ? 'inheritOrganizer'
        : data['mode'] as String;
    final rules = data['currentRules'] as Map?;
    return PolicyDraft({
      if (mode == 'own' && rules != null) ...CancellationData.from(rules),
      if (rules?['timezone'] != null) 'timezone': rules!['timezone'],
      ..._target(mode),
      if (mode != 'own' || rules == null) 'name': t(_contextChoiceKey(mode)),
    });
  }

  CancellationData _anchoredRules(PolicyDraft draft) => {
    ...(draft.toJson(_profile)..remove('inheritFrom')),
    ..._target(_contextMode(draft)),
  };

  void _selectMode(String? mode) {
    if (mode == null || mode == _contextMode(_shown)) return;
    if (!_showDraft) _edit(_Page.overview);
    _change(() {
      if (_contextMode(_draft) == 'own') _ownDraft = _draft;
      if (mode == 'own' && _ownDraft != null) {
        _draft = _ownDraft!;
        return;
      }
      final seed = _data!['inheritedRules'] as Map?;
      final copy = mode == 'own' && seed != null && seed['scope'] != 'disabled';
      _draft = PolicyDraft({
        if (copy) ...CancellationData.from(seed),
        ..._target(mode),
        if (!copy) 'name': t(_contextChoiceKey(mode)),
        if (!copy) 'timezone': _draft.zone,
      });
    });
  }

  String _resolved(Object? summary) {
    if (summary is! Map) return t('withoutPolicy');
    final source = switch (summary['source']) {
      'unit' => t('unitSource'),
      'occasion' => t('eventSource'),
      'form' => t('formSource'),
      _ => null,
    };
    return [
      ?source,
      if (summary['scope'] == 'disabled')
        t('withoutPolicy')
      else
        summary['name'] ?? t('noPolicy'),
      if (summary['version'] != null) 'v${summary['version']}',
    ].join(' · ');
  }

  List<Widget> _contextStatus() {
    final current = _data!['current'] as Map?;
    final organizationRulesMissing =
        current == null && _contextMode(_effective!) == 'inheritOrganizer';
    final since = DateTime.tryParse('${current?['effectiveAt']}');
    final zone = _effective!.zone;
    final rows = <Widget>[
      KeyedSubtree(
        key: const ValueKey('policy-context-current'),
        child: _row(
          t('nowUsing'),
          [
            if (organizationRulesMissing)
              t('organizationRulesMissing')
            else
              _resolved(current),
            if (since != null) '${t('since')} ${_dateLabel(since, zone)}',
          ].join('\n'),
          emphasize: true,
        ),
      ),
    ];
    var previous = current?['version'];
    for (final change in policyRows(_data!['transitions'])) {
      final next = change['current'] as Map?;
      final parentOnly = previous == next?['version'];
      rows.add(
        _row(
          '${t(parentOnly ? 'parentScheduled' : 'scheduled')} ${_dateLabel(DateTime.tryParse('${change['effectiveAt']}'), zone)}',
          _resolved(parentOnly ? change['inherited'] : next),
        ),
      );
      previous = next?['version'];
    }
    return rows;
  }

  Future<void> _openOrganizerSettings() async {
    if (!await canLeave() || !mounted) return;
    await widget.onOpenOrganizer!(_unit);
    if (mounted) await _load();
  }

  List<Widget> _contextChoices(PolicyDraft rules) {
    final mode = _contextMode(rules);
    final readOnly = !_showDraft && _hasDraft;
    final organizationRulesMissing = widget.form == null
        ? _data!['inherited'] == null
        : _data!.containsKey('organizer') && _data!['organizer'] == null;
    final inherited =
        _data![mode == 'inheritOrganizer' ? 'organizerRules' : 'inheritedRules']
            as Map?;
    return [
      if (readOnly)
        _row(t('scope'), t(_contextChoiceKey(mode)))
      else
        RadioGroup<String>(
          groupValue: mode,
          onChanged: _selectMode,
          child: Column(
            children: [
              for (final option in [
                'inherit',
                if (widget.form != null && _data!.containsKey('organizer'))
                  'inheritOrganizer',
                'own',
                'disabled',
              ])
                RadioListTile<String>(
                  key: ValueKey('policy-mode-$option'),
                  contentPadding: EdgeInsets.zero,
                  value: option,
                  title: Text(t(_contextChoiceKey(option))),
                  subtitle: Text(switch (option) {
                    'inherit' =>
                      widget.form == null && organizationRulesMissing
                          ? t('organizationRulesMissing')
                          : [
                              _resolved(_data!['inherited']),
                              if (widget.form != null) t('eventPolicyLocation'),
                            ].join('\n'),
                    'inheritOrganizer' =>
                      _data!['organizer'] == null
                          ? t('organizationRulesMissing')
                          : _resolved(_data!['organizer']),
                    'own' => t(
                      widget.form == null ? 'ownEventHelp' : 'ownFormHelp',
                    ),
                    _ => t('withoutPolicyHelp'),
                  }),
                ),
            ],
          ),
        ),
      if (organizationRulesMissing && widget.onOpenOrganizer != null)
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: _button('openOrganizerSettings', _openOrganizerSettings),
        ),
      if ((mode == 'inherit' || mode == 'inheritOrganizer') &&
          inherited != null &&
          inherited['scope'] != 'disabled')
        _inheritedDetails(PolicyDraft(CancellationData.from(inherited))),
      if (_showDraft && mode != 'own')
        _dateControl(
          'effective',
          _date,
          rules.zone,
          (value) => _change(() => _date = value),
        ),
    ];
  }

  Widget _inheritedDetails(PolicyDraft rules) {
    final bands = [...rules.bands, ...rules.gaps]
      ..sort((a, b) => b.lower!.compareTo(a.lower!));
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(t('inheritedDetails')),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          t(
            rules.value('startSource') == 'occasion'
                ? 'beforeOccasion'
                : 'beforeService',
          ),
        ),
        for (final band in bands) _scheduleRow(rules, band),
        _scheduleRow(rules),
        _row(t('basis'), t(rules.value('basis'))),
        for (final reason in rules.reasons)
          _row(
            _reason(reason),
            t(reason.method == 'bands' ? 'useBands' : reason.method),
          ),
        _row(t('mode'), t(_mode(rules))),
        if (rules.value('terms').isNotEmpty)
          _row(t('terms'), rules.value('terms')),
      ],
    );
  }
}
