part of 'cancellation_policy_editor.dart';

class _Backfill {
  DateTime? from;
  String evidence = '';
  CancellationData? preview, result;
  bool stalePolicy = false;
  bool get eligible => (preview?['eligible'] as int? ?? 0) > 0;
  bool get ready =>
      eligible &&
      evidence.isNotEmpty &&
      (preview?['confirmation'] as String? ?? '').isNotEmpty;
}

extension _BackfillSection on CancellationPolicyEditorState {
  Future<void> _pickBackfillDate() async {
    final zone = _effective!.zone;
    if (!OccasionTimeContext.availableLocationNames.contains(zone)) {
      _update(() => _error = 'unknownZone');
      return;
    }
    final now = OccasionTimeContext.named(zone).now();
    final today = DateTime(now.year, now.month, now.day);
    final day = await showDatePicker(
      context: context,
      helpText: t('backfillFrom'),
      currentDate: today,
      initialDate: _backfill.from ?? today,
      firstDate: DateTime(1900),
      lastDate: today,
    );
    if (!mounted || day == null || day == _backfill.from) return;
    _update(() {
      _backfill.from = day;
      _backfill.evidence = '';
      _backfill.preview = null;
      _error = null;
    });
  }

  Future<void> _previewBackfill() => _run(() async {
    final b = _backfill;
    b.preview = await _api.previewBackfill(
      _unit,
      _profile,
      _data!['effectiveVersion'] as int,
      b.from!,
    );
    if (mounted) _go(_Page.backfill);
  }, 'backfillPreviewError');

  Future<void> _applyBackfill() => _run(() async {
    final b = _backfill;
    if (!b.ready) return;
    FocusScope.of(context).unfocus();
    b.result = await _api.applyBackfill(
      _unit,
      _profile,
      _data!['effectiveVersion'] as int,
      b.from!,
      evidence: b.evidence,
      confirmation: b.preview!['confirmation'] as String,
    );
    if (mounted) _go(_Page.backfill);
  }, 'backfillApplyError');

  List<Widget> _backfillActions(VoidCallback back) {
    final b = _backfill;
    if (b.result != null) return [_button('done', back, primary: true)];
    return [
      _button('back', back),
      if (b.stalePolicy)
        _button('refresh', () async {
          if (await canLeave() && mounted) await _load(profile: _profile);
        }, primary: true)
      else if (!b.eligible)
        _button(
          'backfillPreview',
          b.from == null ? null : _previewBackfill,
          primary: true,
          label: _busy ? t('backfillLoading') : null,
        )
      else
        _button(
          'backfillApply',
          b.ready ? _applyBackfill : null,
          primary: true,
          label: _busy ? t('backfillSaving') : null,
        ),
    ];
  }

  Widget _backfillScope(PolicyDraft rules) {
    final ids = rules.formIds;
    String eventLabel() {
      final id = rules.fields['occasionId'] ?? widget.occasion;
      if (id == null) return t('eventSource');
      final title = _forms
          .where((f) => f['occasionId'] == id)
          .firstOrNull?['occasionTitle']
          ?.toString()
          .trim();
      final name = title == null || title.isEmpty ? '#$id' : title;
      return "${t('eventSource')} · $name";
    }

    return switch (rules.value('scope')) {
      'unit' => Text(t('backfillUnit')),
      'occasion' => Text(eventLabel()),
      _ when ids.length == 1 => Text(
        "${t('formSource')} · ${_formFull(_formById(ids.single))}",
      ),
      _ => ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: Text("${t('forms')} (${_number(ids.length)})"),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final id in ids)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(_formFull(_formById(id))),
            ),
        ],
      ),
    };
  }

  Widget _backfillPeriod(PolicyDraft rules) {
    final b = _backfill;
    final from = b.from;
    final editable = b.result == null && !b.stalePolicy && !_busy;
    final value = from == null
        ? t('backfillPick')
        : "${DateFormat.yMMMd(_locale).format(from)} · ${t('backfillUntil')}";
    return OutlinedButton(
      key: const ValueKey('policy-backfillFrom'),
      onPressed: editable ? _pickBackfillDate : null,
      style: OutlinedButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        padding: const EdgeInsets.all(16),
        side: BorderSide(
          color: from == null ? _colors.primary : _colors.outlineVariant,
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.calendar_today_outlined, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t('backfillFrom'), style: _text.bodyMedium),
                const SizedBox(height: 4),
                Text(
                  value,
                  style: _text.titleMedium?.copyWith(
                    color: editable ? _colors.primary : _colors.onSurface,
                  ),
                ),
                Text(rules.zone, style: _text.bodySmall),
              ],
            ),
          ),
          if (editable) const Icon(Icons.chevron_right),
        ],
      ),
    );
  }

  Widget _backfillImpact(CancellationData counts) {
    final b = _backfill;
    final complete = b.result != null;
    Widget count(String label, dynamic number, {bool primary = false}) {
      final value = _number(number);
      return MergeSemantics(
        child: Row(
          children: [
            Expanded(
              flex: 2,
              child: Text(
                t(label),
                style: primary ? _text.titleMedium : _text.bodyMedium,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.end,
                style: primary
                    ? _text.headlineSmall?.copyWith(
                        color: _colors.primary,
                        fontWeight: FontWeight.bold,
                      )
                    : _text.titleMedium,
              ),
            ),
          ],
        ),
      );
    }

    return Semantics(
      liveRegion: true,
      child: Container(
        decoration: BoxDecoration(
          color: _colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
        ),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            count(
              complete ? 'backfillApplied' : 'backfillEligible',
              counts[complete ? 'applied' : 'eligible'],
              primary: true,
            ),
            if (b.eligible) ...[
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: count('backfillReview', counts['needsReview']),
              ),
            ],
            const Divider(height: 24),
            count('backfillSkipped', b.preview!['skipped']),
            if (counts['needsReview'] > 0) ...[
              const SizedBox(height: 12),
              Text(t('backfillReviewHelp'), style: _text.bodySmall),
            ],
          ],
        ),
      ),
    );
  }

  List<Widget> _backfillSection() {
    final b = _backfill;
    final rules = _effective!;
    final counts = b.result ?? b.preview;
    final confirming = b.result == null && b.eligible;
    return [
      if (widget.onBackfillChanged == null) ...[
        Semantics(
          header: true,
          child: Text(t('backfill'), style: _text.titleLarge),
        ),
        const SizedBox(height: 12),
      ],
      Text(
        "${rules.value('name')} · v${_data!['effectiveVersion']} · ${t(_mode(rules))}",
        style: _text.titleSmall,
      ),
      const SizedBox(height: 4),
      _backfillScope(rules),
      const Divider(height: 32),
      Semantics(
        liveRegion: true,
        header: true,
        child: Text(
          t(
            b.result != null
                ? 'backfillComplete'
                : confirming
                ? 'backfillConfirmStep'
                : 'backfillDateStep',
          ),
          style: _text.titleMedium?.copyWith(color: _colors.primary),
        ),
      ),
      if (counts == null && !b.stalePolicy) ...[
        const SizedBox(height: 8),
        Text(t('backfillHelp')),
      ],
      const SizedBox(height: 12),
      _backfillPeriod(rules),
      if (counts != null) ...[
        const SizedBox(height: 16),
        _backfillImpact(counts),
        if (!b.eligible) _message(t('backfillEmpty')),
      ],
      if (confirming) ...[
        const SizedBox(height: 20),
        Text(t('backfillAgreement')),
        const SizedBox(height: 12),
        TextFormField(
          key: const ValueKey('policy-backfillEvidence'),
          initialValue: b.evidence,
          readOnly: _busy,
          minLines: 2,
          maxLines: 4,
          maxLength: 2000,
          decoration: InputDecoration(
            labelText: t('evidence'),
            hintText: t('backfillExample'),
            hintMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
          onChanged: (value) => _update(() => b.evidence = value.trim()),
        ),
      ],
      const SizedBox(height: 16),
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 18, color: _colors.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(child: Text(t('backfillEffects'), style: _text.bodySmall)),
        ],
      ),
    ];
  }
}
