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
  }, 'backfillPreviewError');

  Future<void> _applyBackfill() => _run(() async {
    final b = _backfill;
    if (!b.ready) return;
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
    return [
      _button('back', back),
      if (b.stalePolicy)
        _button('refresh', () async {
          if (await canLeave() && mounted) await _load(profile: _profile);
        }, primary: true)
      else if (b.result == null) ...[
        _button('backfillPreview', b.from == null ? null : _previewBackfill),
        _button(
          'backfillApply',
          b.ready ? _applyBackfill : null,
          primary: true,
        ),
      ],
    ];
  }

  List<Widget> _backfillSection() {
    final b = _backfill;
    final rules = _effective!;
    final from = b.from;
    final counts = b.result ?? b.preview;
    return [
      Text(t('backfill'), style: _text.titleLarge),
      const SizedBox(height: 8),
      Text(
        "${rules.value('name')} · v${_data!['effectiveVersion']} · ${t(_mode(rules))}",
        style: _text.titleSmall,
      ),
      const SizedBox(height: 12),
      if (b.result == null) Text(t('backfillHelp')),
      ListTile(
        key: const ValueKey('policy-backfillFrom'),
        contentPadding: EdgeInsets.zero,
        title: Text(t('backfillFrom')),
        subtitle: Text(
          "${from == null ? t('backfillPick') : DateFormat.yMd(_locale).format(from)} · ${rules.zone}",
        ),
        trailing: b.result == null
            ? const Icon(Icons.calendar_today_outlined)
            : null,
        onTap: b.result == null && !b.stalePolicy ? _pickBackfillDate : null,
      ),
      if (counts != null) ...[
        Semantics(
          liveRegion: true,
          child: _row(
            t(b.result == null ? 'backfillEligible' : 'backfillApplied'),
            _number(counts[b.result == null ? 'eligible' : 'applied']),
            emphasize: true,
          ),
        ),
        _row(t('backfillReview'), _number(counts['needsReview'])),
        _row(t('backfillSkipped'), _number(b.preview!['skipped'])),
        if (counts['needsReview'] > 0) _message(t('backfillReviewHelp')),
        if (b.result == null && !b.eligible) _message(t('backfillEmpty')),
      ],
      if (b.result == null && b.eligible) ...[
        const SizedBox(height: 16),
        Text(t('backfillAgreement')),
        const SizedBox(height: 12),
        TextFormField(
          key: const ValueKey('policy-backfillEvidence'),
          initialValue: b.evidence,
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
      const SizedBox(height: 8),
      Text(t('backfillEffects'), style: _text.bodySmall),
    ];
  }
}
