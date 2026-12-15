import 'dart:ui' as ui;

import 'package:festapp_core/forms.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/holder_models/field_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:material_ui/material_ui.dart';

class ContributionField extends StatefulWidget {
  const ContributionField({
    super.key,
    required this.field,
    required this.controller,
    this.onLevelChanged,
  });

  final FieldHolder field;
  final FormHolderController controller;
  final ValueChanged<int?>? onLevelChanged;

  @override
  State<ContributionField> createState() => _ContributionFieldState();
}

class _ContributionFieldState extends State<ContributionField> {
  int _chosenRate = 0;
  bool _editing = false;
  final _amount = TextEditingController();
  final _amountFocus = FocusNode();

  @override
  void dispose() {
    _amount.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final field = widget.field;
    final controller = widget.controller;
    final currency = controller.currencyCode ?? 'CZK';
    final name = field.id.toString();
    final rawAmount =
        controller.globalKey.currentState?.fields[name]?.value ??
        field.defaultValue;
    final selected = parseContribution(rawAmount);
    final options = ContributionOptions(
      field.contributionSettings,
      (controller.itemsSubtotal * 100).round(),
      currency,
    );
    final settings = options.settings;
    if (controller.usesContributionDefault(field)) {
      // The form session handles subtotal changes. On first mount the field
      // is only registered after this build, including in the live preview.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            controller != widget.controller ||
            field != widget.field) {
          return;
        }
        if (controller.syncContributionDefault(
          field,
          ContributionOptions(
            field.contributionSettings,
            (controller.itemsSubtotal * 100).round(),
            controller.currencyCode ?? 'CZK',
          ),
        )) {
          setState(() {});
          controller.updateTotalPrice?.call();
        }
      });
    }
    final wholeCzk = currency == 'CZK';
    final unavailable = !settings.allowCustom && !options.available;
    String? validate(String? value) {
      if (value == null || value.trim().isEmpty) {
        if (!field.isRequired) return null;
        if (unavailable) return FormStrings.contributionUnavailable;
        return settings.allowCustom
            ? FormStrings.contributionRequired
            : FormStrings.contributionRestricted;
      }
      final amount = parseContribution(value);
      if (amount == null || (field.isRequired && amount == 0)) {
        return FormStrings.contributionInvalid;
      }
      if (wholeCzk && amount != amount.truncateToDouble()) {
        return FormStrings.contributionWholeCzk;
      }
      if (!options.accepts((amount * 100).round())) {
        return FormStrings.contributionRestricted;
      }
      return null;
    }

    void changed(String? _) {
      if (controller.applyingContributionDefault) return;
      controller.contributionEdited = true;
      setState(() {});
      controller.updateTotalPrice?.call();
    }

    final invalid =
        (rawAmount?.toString().trim().isNotEmpty ?? false) &&
        validate(rawAmount.toString()) != null;
    final selectedMinor = ((selected ?? 0) * 100).round();
    final maxRate = options.sliderMax;
    final chosenRate =
        selectedMinor > 0 && controller.usesContributionDefault(field)
        ? settings.defaultLevel ?? 0
        : _chosenRate;
    final shownRate = invalid
        ? 0
        : options.sliderPosition(selectedMinor, chosenRate);
    final suggestions = options.levels.toList();
    final amountFor = options.amountFor;
    final hasChoices = maxRate > 0 || suggestions.isNotEmpty;
    final showInput =
        settings.allowCustom && (_editing || !hasChoices || invalid);
    final points = suggestions
        .where((level) => level < maxRate && settings.isPoint(level))
        .toList();
    // Complete a short regular percentage scale without adding preset buttons.
    final regular =
        settings.percent &&
        points.length >= 2 &&
        maxRate % points.first == 0 &&
        maxRate ~/ points.first <= 5 &&
        points.indexed.every(
          (entry) => entry.$2 == (entry.$1 + 1) * points.first,
        );
    final scaleLevels = [
      0,
      if (regular)
        for (var level = points.first; level < maxRate; level += points.first)
          level
      else
        ...points,
      maxRate,
    ];
    final exactChoice =
        chosenRate > 0 && amountFor(chosenRate) == selectedMinor;
    final selectedLevel = invalid
        ? null
        : suggestions
              .where(
                (level) =>
                    amountFor(level) == selectedMinor &&
                    (!exactChoice || level == chosenRate),
              )
              .firstOrNull;
    final note = invalid ? null : options.impactFor(selectedMinor);
    final sliderLabel = settings.percent
        ? FormStrings.contributionPercent
        : FormStrings.contributionFixedAmount;
    final formatPercent = NumberFormat.percentPattern();

    void choose(int amountMinor, [int rate = 0]) {
      final amount = amountMinor % 100 == 0
          ? amountMinor ~/ 100
          : amountMinor / 100;
      _amountFocus.unfocus();
      _editing = false;
      _chosenRate = rate;
      widget.onLevelChanged?.call(rate);
      controller.globalKey.currentState?.fields[name]?.didChange(
        amount == 0 ? '' : '$amount',
      );
    }

    String price(double amount) => Utilities.formatPrice(
      context,
      amount,
      currencyCode: currency,
      decimalDigits: wholeCzk ? 0 : null,
    );
    String rateLabel(int rate) => settings.percent
        ? '${formatPercent.format(rate / 100)} · ${price(amountFor(rate) / 100)}'
        : price(amountFor(rate) / 100);
    final currentLabel =
        selected != null && selected != amountFor(shownRate) / 100
        ? price(selected)
        : rateLabel(shownRate);

    final exactRate = chosenRate > 0 && amountFor(chosenRate) == selectedMinor
        ? chosenRate
        : selectedLevel ??
              (amountFor(shownRate) == selectedMinor ? shownRate : 0);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final amountStyle = theme.textTheme.headlineMedium?.copyWith(
      color: selectedMinor > 0 ? colors.primary : colors.onSurfaceVariant,
      fontWeight: FontWeight.bold,
    );

    String label(int level) => settings.percent
        ? formatPercent.format(level / 100)
        : price(amountFor(level) / 100);
    final priceStyle = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );

    Widget presets() => LayoutBuilder(
      builder: (context, constraints) {
        Widget button(int level) => Semantics(
          selected: selectedLevel == level,
          label: rateLabel(level),
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              textStyle: theme.textTheme.labelLarge,
              minimumSize: const Size(0, 54),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              backgroundColor: selectedLevel == level
                  ? colors.primary.withValues(alpha: .1)
                  : null,
              foregroundColor: selectedLevel == level
                  ? colors.primary
                  : colors.onSurface,
              side: selectedLevel == level
                  ? BorderSide(color: colors.primary, width: 2)
                  : BorderSide(color: colors.outlineVariant),
            ),
            onPressed: () => choose(amountFor(level), level),
            child: ExcludeSemantics(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label(level), textAlign: TextAlign.center),
                  if (settings.percent)
                    Text(
                      price(amountFor(level) / 100),
                      style: priceStyle,
                      textAlign: TextAlign.center,
                    ),
                ],
              ),
            ),
          ),
        );

        final available = constraints.maxWidth;
        final scale = MediaQuery.textScalerOf(context);
        final minimum = scale.scale(settings.percent ? 72 : 88);
        final count = ((available + 8) / (minimum + 8)).floor().clamp(
          1,
          suggestions.length == 4 ? 2 : 3,
        );
        final width = (available - 8 * (count - 1)) / count;
        return Padding(
          padding: const EdgeInsets.only(top: 14, bottom: 8),
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final level in suggestions)
                SizedBox(width: width, child: button(level)),
            ],
          ),
        );
      },
    );

    return FormBuilderField<String>(
      name: name,
      initialValue: field.defaultValue?.toString(),
      autovalidateMode: AutovalidateMode.onUserInteraction,
      onChanged: changed,
      validator: validate,
      builder: (state) {
        void startEditing() {
          setState(() => _editing = true);
          _amountFocus.requestFocus();
          // A tap on the end of the track can update the amount and end
          // the gesture in one frame. Select the newly rendered amount.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_editing) return;
            _amount.selection = TextSelection(
              baseOffset: 0,
              extentOffset: _amount.text.length,
            );
          });
        }

        void toggleEditing() {
          if (!showInput) return startEditing();
          if (!state.validate()) return;
          _amountFocus.unfocus();
          setState(() => _editing = false);
        }

        void commitSlider(double value) {
          if (settings.allowCustom && value.round() == maxRate) startEditing();
        }

        final text = state.value ?? '';
        if (_amount.text != text) {
          _amount.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            if (showInput)
              TextField(
                controller: _amount,
                textAlign: TextAlign.center,
                focusNode: _amountFocus,
                style: amountStyle,
                keyboardType: TextInputType.numberWithOptions(
                  decimal: !wholeCzk,
                ),
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: FormStrings.contributionAmount,
                  suffixText: currency,
                  errorText: state.errorText,
                  errorMaxLines: 3,
                ),
                onChanged: (value) {
                  _editing = true;
                  _chosenRate = 0;
                  widget.onLevelChanged?.call(null);
                  state.didChange(value);
                },
                onSubmitted: (_) {
                  if (hasChoices) toggleEditing();
                },
              )
            else if (hasChoices)
              Column(
                children: [
                  Text(
                    price(selected ?? 0),
                    style: amountStyle,
                    textAlign: TextAlign.center,
                  ),
                  if (settings.percent && (exactRate > 0 || selectedMinor == 0))
                    Tooltip(
                      message: FormStrings.contributionBasis,
                      child: Text(
                        FormStrings.contributionRateOf(
                          formatPercent.format(exactRate / 100),
                          price(controller.itemsSubtotal),
                        ),
                        style: theme.textTheme.bodySmall,
                        textAlign: TextAlign.center,
                      ),
                    ),
                ],
              ),
            if (maxRate > 0) ...[
              Semantics(
                label: sliderLabel,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 24,
                    activeTrackColor: colors.primary,
                    inactiveTrackColor: colors.primary.withValues(alpha: .15),
                    tickMarkShape: SliderTickMarkShape.noTickMark,
                    thumbColor: Colors.white,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 16,
                      elevation: 3,
                    ),
                    trackShape: _ContributionTrack(scaleLevels, maxRate),
                  ),
                  child: CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.end): () {
                        choose(amountFor(maxRate), maxRate);
                        commitSlider(maxRate.toDouble());
                      },
                    },
                    child: Slider(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 8,
                      ),
                      value: shownRate.toDouble(),
                      max: maxRate.toDouble(),
                      divisions: maxRate ~/ settings.step,
                      semanticFormatterCallback: (value) =>
                          value.round() == shownRate && !invalid
                          ? currentLabel
                          : rateLabel(value.round()),
                      onChanged: (value) =>
                          choose(amountFor(value.round()), value.round()),
                      onChangeEnd: commitSlider,
                    ),
                  ),
                ),
              ),
              ExcludeSemantics(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final fullScale =
                        regular &&
                        constraints.maxWidth >=
                            MediaQuery.textScalerOf(context).scale(208);
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (final level
                            in fullScale ? scaleLevels : [0, maxRate])
                          if (settings.percent)
                            SizedBox(
                              width: 32,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(label(level), style: priceStyle),
                              ),
                            )
                          else
                            Flexible(
                              child: Text(
                                label(level),
                                style: priceStyle,
                                textAlign: level == 0
                                    ? TextAlign.start
                                    : TextAlign.end,
                              ),
                            ),
                      ],
                    );
                  },
                ),
              ),
            ],
            if (suggestions.isNotEmpty) presets(),
            if (note != null)
              Semantics(
                liveRegion: true,
                child: Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 12),
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: .07),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Text(note, textAlign: TextAlign.center),
                ),
              ),
            if (!showInput && (state.hasError || unavailable))
              Text(
                state.errorText ?? FormStrings.contributionUnavailable,
                style: state.hasError ? TextStyle(color: colors.error) : null,
              ),
            if (settings.allowCustom && hasChoices ||
                !field.isRequired && !unavailable)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 8),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  children: [
                    if (settings.allowCustom && hasChoices)
                      TextButton(
                        onPressed: toggleEditing,
                        child: Text(
                          showInput
                              ? FormStrings.contributionDone
                              : FormStrings.contributionCustom,
                        ),
                      ),
                    if (!field.isRequired)
                      TextButton(
                        onPressed: () => choose(0),
                        style: TextButton.styleFrom(
                          foregroundColor: colors.onSurfaceVariant,
                        ),
                        child: Text(FormStrings.contributionSkip),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Paint the scale beneath the native thumb. The slider
/// continues to use every configured division for dragging and keyboard input.
class _ContributionTrack extends RoundedRectSliderTrackShape {
  const _ContributionTrack(this.levels, this.maximum);

  final List<int> levels;
  final int maximum;

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required ui.TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
    double additionalActiveTrackHeight = 0,
  }) {
    super.paint(
      context,
      offset,
      parentBox: parentBox,
      sliderTheme: sliderTheme,
      enableAnimation: enableAnimation,
      textDirection: textDirection,
      thumbCenter: thumbCenter,
      secondaryOffset: secondaryOffset,
      isDiscrete: isDiscrete,
      isEnabled: isEnabled,
      additionalActiveTrackHeight: additionalActiveTrackHeight,
    );
    final rect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isDiscrete: isDiscrete,
      isEnabled: isEnabled,
    );
    final rtl = textDirection == ui.TextDirection.rtl;
    final paint = Paint();
    for (final level in levels) {
      final fraction = rtl ? 1 - level / maximum : level / maximum;
      final x =
          rect.left + rect.height / 2 + fraction * (rect.width - rect.height);
      final filled = rtl ? x > thumbCenter.dx : x < thumbCenter.dx;
      paint.color = (filled ? Colors.white : sliderTheme.activeTrackColor!)
          .withValues(alpha: .65);
      context.canvas.drawCircle(Offset(x, rect.center.dy), 3, paint);
    }
  }
}
