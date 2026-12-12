import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/holder_models/field_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

double? parseContribution(Object? value) {
  final text = value?.toString().trim() ?? '';
  if (!RegExp(r'^[0-9]+(?:[.,][0-9]{1,2})?$').hasMatch(text)) return null;
  final amount = double.tryParse(text.replaceAll(',', '.'));
  return amount != null && amount <= 1000000 ? amount : null;
}

class ContributionField extends StatefulWidget {
  const ContributionField({
    super.key,
    required this.field,
    required this.controller,
  });

  final FieldHolder field;
  final FormHolderController controller;

  @override
  State<ContributionField> createState() => _ContributionFieldState();
}

class _ContributionFieldState extends State<ContributionField> {
  int _chosenRate = 0;

  @override
  Widget build(BuildContext context) {
    final field = widget.field;
    final controller = widget.controller;
    final currency = controller.currencyCode ?? 'CZK';
    final name = field.id.toString();
    final selected = parseContribution(
      controller.globalKey.currentState?.fields[name]?.value ??
          field.defaultValue,
    );

    final subtotalMinor = (controller.itemsSubtotal * 100).round();
    final wholeCzk = currency == 'CZK';
    int amountFor(int rate) {
      if (rate == 0) return 0;
      if (wholeCzk) {
        final whole = (subtotalMinor * rate / 10000).round();
        return whole > 0 ? whole * 100 : 100;
      }
      return (subtotalMinor * rate / 100).round();
    }

    var maxRate = subtotalMinor > 0 ? 25 : 0;
    while (maxRate > 0 && amountFor(maxRate) > 100000000) {
      maxRate--;
    }
    final shownRate =
        _chosenRate <= maxRate && selected == amountFor(_chosenRate) / 100
        ? _chosenRate
        : 0;
    final suggestions = <(int, int)>[];
    for (final rate in [5, 10, 15]) {
      final amountMinor = rate <= maxRate ? amountFor(rate) : 0;
      if (amountMinor > 0 &&
          amountMinor <= 100000000 &&
          (suggestions.isEmpty || amountMinor != suggestions.last.$2)) {
        suggestions.add((rate, amountMinor));
      }
    }
    final formatPercent = NumberFormat.percentPattern();

    void choose(int amountMinor, [int rate = 0]) {
      final amount = amountMinor % 100 == 0
          ? amountMinor ~/ 100
          : amountMinor / 100;
      setState(() => _chosenRate = rate);
      controller.globalKey.currentState?.fields[name]?.didChange(
        amount == 0 ? '' : '$amount',
      );
    }

    String rateLabel(int rate) =>
        '${formatPercent.format(rate / 100)} · '
        '${Utilities.formatPrice(context, amountFor(rate) / 100, currencyCode: currency, decimalDigits: wholeCzk ? 0 : null)}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (maxRate > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(FormStrings.contributionBasis),
          ),
        if (suggestions.isNotEmpty || !field.isRequired)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (rate, amountMinor) in suggestions)
                  ChoiceChip(
                    label: Text(rateLabel(rate)),
                    selected: selected == amountMinor / 100,
                    onSelected: (_) => choose(amountMinor, rate),
                  ),
                if (!field.isRequired)
                  ChoiceChip(
                    label: Text(FormStrings.contributionSkip),
                    selected: selected == null || selected == 0,
                    onSelected: (_) => choose(0),
                  ),
              ],
            ),
          ),
        if (maxRate > 0)
          ExpansionTile(
            title: Text(FormStrings.contributionAdjustPercent),
            tilePadding: EdgeInsets.zero,
            children: [
              Text(rateLabel(shownRate)),
              Slider(
                value: shownRate.toDouble(),
                max: maxRate.toDouble(),
                divisions: maxRate,
                semanticFormatterCallback: (value) => rateLabel(value.round()),
                onChanged: (value) =>
                    choose(amountFor(value.round()), value.round()),
              ),
            ],
          ),
        FormBuilderTextField(
          name: name,
          initialValue: field.defaultValue?.toString(),
          keyboardType: TextInputType.numberWithOptions(decimal: !wholeCzk),
          decoration: InputDecoration(
            labelText: FormStrings.contributionAmount,
            suffixText: currency,
            helperText: field.isRequired
                ? FormStrings.contributionRequired
                : FormStrings.contributionOptional,
          ),
          onChanged: (_) => controller.updateTotalPrice?.call(),
          validator: (value) {
            if (value == null || value.trim().isEmpty) {
              return field.isRequired ? FormStrings.contributionRequired : null;
            }
            final amount = parseContribution(value);
            if (amount == null || (field.isRequired && amount == 0)) {
              return FormStrings.contributionInvalid;
            }
            if (wholeCzk && amount != amount.truncateToDouble()) {
              return FormStrings.contributionWholeCzk;
            }
            return null;
          },
        ),
      ],
    );
  }
}
