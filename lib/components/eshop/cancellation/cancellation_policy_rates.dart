part of 'cancellation_policy_editor.dart';

extension _Rates on CancellationPolicyEditorState {
  Widget _rates(PolicyDraft rules) {
    final bands = rules.bands;
    final selected = bands.contains(_selectedBand)
        ? _selectedBand
        : bands.where((band) => band.priced).firstOrNull ?? bands.firstOrNull;
    final gaps = rules.gaps.where((gap) => gap.lower! <= 99999);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _choice('basis', ['gross', 'net']),
        const SizedBox(height: 8),
        Text(t('bandHelp'), style: _text.bodyMedium),
        const SizedBox(height: 16),
        if (bands.isNotEmpty)
          LayoutBuilder(
            builder: (context, bounds) {
              Widget listItem(int index) {
                final band = bands[index];
                final active = selected == band;
                final sharedDay = _overlapDay(band);
                return ListTile(
                  key: ValueKey('policy-band-$index'),
                  selected: active,
                  selectedColor: _colors.onSecondaryContainer,
                  selectedTileColor: _colors.secondaryContainer,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                  title: Text(_range(band, rules)),
                  subtitle: Text(
                    sharedDay == null
                        ? _bandValue(band)
                        : '${t('day')} $sharedDay ${t('inTwo')}',
                    style: _text.bodyMedium?.copyWith(
                      color: sharedDay == null ? null : _colors.error,
                    ),
                  ),
                  trailing: Icon(active ? Icons.check : Icons.chevron_right),
                  onTap: () => _update(() {
                    if (band != selected) {
                      _selectedBand = band;
                      _splitting = null;
                    }
                  }),
                );
              }

              return bounds.maxWidth >= 680
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 238,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 420),
                            child: ListView.builder(
                              primary: false,
                              shrinkWrap: true,
                              itemCount: bands.length,
                              itemBuilder: (_, index) => listItem(index),
                            ),
                          ),
                        ),
                        const SizedBox(width: 20),
                        Expanded(child: _band(selected!)),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var index = 0; index < bands.length; index++) ...[
                          listItem(index),
                          if (selected == bands[index]) _band(bands[index]),
                          const SizedBox(height: 4),
                        ],
                      ],
                    );
            },
          ),
        if (gaps.isNotEmpty) ...[
          const SizedBox(height: 20),
          Text(t('uncoveredBands'), style: _text.titleSmall),
          for (final gap in gaps)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_range(gap, rules)),
              subtitle: Text(t('review')),
              trailing: bands.length >= 50
                  ? null
                  : TextButton(
                      onPressed: () => _change(() {
                        bands.add(gap);
                        bands.sort((a, b) => b.lower!.compareTo(a.lower!));
                        _selectedBand = gap;
                        _splitting = null;
                      }),
                      child: Text(t('fillGap')),
                    ),
            ),
        ],
      ],
    );
  }

  int? _overlapDay(PolicyBand band) {
    for (final other in _draft.bands) {
      final day = band.overlap(other);
      if (day != null) return day;
    }
    return null;
  }

  String _bandValue(PolicyBand band) =>
      band.validValue ? _fee(band, _draft) : t('number');

  Widget _daySlider(PolicyBand band) {
    const largestDay = 365;
    final lower = band.lower;
    final upper = band.upper;
    if (!band.validBounds) return const SizedBox.shrink();
    final lastBoundary = upper ?? lower!;
    if (lastBoundary > largestDay) {
      return Text(t('sliderLimits'), style: _text.bodySmall);
    }
    final lastDay =
        _dragDayLimit ??
        (lastBoundary <= 90
            ? 90
            : lastBoundary <= 180
            ? 180
            : largestDay);
    String days(double value) => '${value.round()} ${t('dayUnit')}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectionContainer.disabled(
          child: Semantics(
            label: t('bandBoundaries'),
            child: upper == null
                ? Slider(
                    key: const ValueKey('policy-day-slider'),
                    min: 0,
                    max: lastDay.toDouble(),
                    divisions: lastDay,
                    value: lower!.toDouble(),
                    label: days(lower.toDouble()),
                    semanticFormatterCallback: days,
                    onChanged: (value) =>
                        _change(() => band.from = value.round().toString()),
                    onChangeStart: (_) => _dragDayLimit = lastDay,
                    onChangeEnd: (_) => _update(() => _dragDayLimit = null),
                  )
                : RangeSlider(
                    key: const ValueKey('policy-day-range'),
                    min: 0,
                    max: lastDay.toDouble(),
                    divisions: lastDay,
                    values: RangeValues(lower!.toDouble(), upper.toDouble()),
                    labels: RangeLabels(
                      days(lower.toDouble()),
                      days(upper.toDouble()),
                    ),
                    semanticFormatterCallback: days,
                    onChanged: (value) => _change(() {
                      band.from = value.start.round().toString();
                      band.to = value.end.round().toString();
                    }),
                    onChangeStart: (_) => _dragDayLimit = lastDay,
                    onChangeEnd: (_) => _update(() => _dragDayLimit = null),
                  ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(days(0), style: _text.bodySmall),
              Text(days(lastDay.toDouble()), style: _text.bodySmall),
            ],
          ),
        ),
      ],
    );
  }

  Widget _rateInput(PolicyBand band) {
    final currency = band.currency ?? _draft.currency;
    final percent = band.method == 'percent';
    String percentage(double value) => '${_number(value)} %';
    final rate = double.tryParse(band.amount.replaceAll(',', '.')) ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (percent)
          SelectionContainer.disabled(
            child: Semantics(
              label: t('percent'),
              child: Slider(
                key: const ValueKey('policy-percent-slider'),
                max: 100,
                divisions: 100,
                value: rate.isFinite ? rate.clamp(0, 100).toDouble() : 0,
                label: _bandValue(band),
                semanticFormatterCallback: percentage,
                onChanged: (value) =>
                    _change(() => band.amount = value.round().toString()),
              ),
            ),
          ),
        _RateNumber(
          label: t('value'),
          value: band.amount,
          suffix: percent ? '%' : currency,
          decimal: true,
          error: band.validValue ? null : t('number'),
          onChanged: (value) => _change(() => band.amount = value),
        ),
      ],
    );
  }

  Widget _band(PolicyBand b) {
    final bands = _draft.bands;
    final other = bands.where((v) => b.overlap(v) != null).firstOrNull;
    final shiftLower = other != null && b.lower! > other.lower!;
    final move = other == null
        ? null
        : shiftLower
        ? other.upper == null
              ? null
              : other.upper! + 1
        : other.lower! - 1;
    final shift =
        move != null &&
        move >= 0 &&
        move <= 99999 &&
        (shiftLower ? b.upper == null || move <= b.upper! : move >= b.lower!);
    final splitAt = int.tryParse(_split);
    final validSplit =
        b.validBounds &&
        splitAt != null &&
        splitAt > b.lower! &&
        splitAt <= 99999 &&
        (b.upper == null || splitAt <= b.upper!);
    return Material(
      key: ObjectKey(b),
      color: _colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: _colors.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(_range(b, _draft), style: _text.titleMedium),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: t('removeBand'),
                  onPressed: () => _change(() => bands.remove(b)),
                ),
              ],
            ),
            _daySlider(b),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _RateNumber(
                    label: t('from'),
                    value: b.from,
                    onChanged: (v) => _change(() => b.from = v),
                  ),
                ),
                const SizedBox(width: 8),
                if (b.to != null)
                  Expanded(
                    child: _RateNumber(
                      label: t('to'),
                      value: b.to!,
                      onChanged: (v) => _change(() => b.to = v),
                    ),
                  ),
              ],
            ),
            if (b.upper != null && b.upper! >= 9999)
              Text(t('convertEnd'), style: _text.bodySmall),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: b.to == null,
              title: Text(t('openEnd')),
              onChanged: (v) => _change(() => b.to = v == true ? null : b.from),
            ),
            if (other != null) ...[
              _message(
                '${t('day')} ${b.overlap(other)} ${t('inTwo')}',
                warning: true,
              ),
              if (shift && b.validValue)
                TextButton(
                  onPressed: () => _change(() {
                    if (shiftLower) {
                      b.from = move.toString();
                    } else {
                      b.to = move.toString();
                    }
                  }),
                  child: Text('${t('shift')} $move'),
                ),
            ],
            _choice(
              'method',
              ['percent', 'fixed', 'zero', 'review'],
              value: b.method,
              change: (v) => b.method = v,
            ),
            if (b.priced) _rateInput(b),
            if (b.method == 'fixed') ...[
              _choice(
                'currency',
                ['CZK', 'EUR'],
                value: b.currency ?? _draft.currency,
                change: (v) => b.currency = v,
                literal: true,
              ),
              _choice(
                'per',
                ['ticket', 'order'],
                value: b.per,
                change: (v) => b.per = v,
              ),
            ],
            if (_splitting == b) ...[
              TextField(
                key: ObjectKey(b),
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: t('splitAt'),
                  errorMaxLines: 4,
                  errorText: _split.isEmpty || validSplit
                      ? null
                      : t('invalidSplit'),
                ),
                onChanged: (v) => _update(() => _split = v),
              ),
              Wrap(
                children: [
                  _button('cancel', () => _update(() => _splitting = null)),
                  _button(
                    'split',
                    !validSplit || !b.validValue
                        ? null
                        : () => _change(() {
                            final original = b.toJson(_draft.currency);
                            final earlier = PolicyBand({
                              ...original,
                              'from': splitAt,
                            });
                            bands.replaceRange(
                              bands.indexOf(b),
                              bands.indexOf(b) + 1,
                              [
                                earlier,
                                PolicyBand({...original, 'to': splitAt - 1}),
                              ],
                            );
                            _selectedBand = earlier;
                            _splitting = null;
                          }),
                  ),
                ],
              ),
            ] else if (b.validBounds &&
                b.validValue &&
                b.lower! < 99999 &&
                b.lower != b.upper &&
                bands.length < 50)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: _button(
                  'splitBand',
                  () => _update(() {
                    _splitting = b;
                    _split = '';
                  }),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RateNumber extends StatefulWidget {
  const _RateNumber({
    required this.label,
    required this.value,
    required this.onChanged,
    this.suffix,
    this.error,
    this.decimal = false,
  });

  final String label, value;
  final ValueChanged<String> onChanged;
  final String? suffix, error;
  final bool decimal;

  @override
  State<_RateNumber> createState() => _RateNumberState();
}

class _RateNumberState extends State<_RateNumber> {
  late final _controller = TextEditingController(text: widget.value);

  @override
  void didUpdateWidget(covariant _RateNumber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_controller.text != widget.value) {
      _controller.value = TextEditingValue(
        text: widget.value,
        selection: TextSelection.collapsed(offset: widget.value.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextFormField(
    controller: _controller,
    keyboardType: TextInputType.numberWithOptions(decimal: widget.decimal),
    decoration: InputDecoration(
      border: const OutlineInputBorder(),
      labelText: widget.label,
      suffixText: widget.suffix,
      errorText: widget.error,
      errorMaxLines: 4,
    ),
    onChanged: widget.onChanged,
  );
}
