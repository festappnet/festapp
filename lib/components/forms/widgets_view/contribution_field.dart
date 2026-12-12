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

class ContributionField extends StatelessWidget {
  const ContributionField({
    super.key,
    required this.field,
    required this.controller,
  });

  final FieldHolder field;
  final FormHolderController controller;

  @override
  Widget build(BuildContext context) {
    final currency = controller.currencyCode ?? 'CZK';
    final name = field.id.toString();
    final selected = parseContribution(
      controller.globalKey.currentState?.fields[name]?.value ??
          field.defaultValue,
    );

    final subtotalMinor = (controller.itemsSubtotal * 100).round();
    final suggestions = <(int, int)>[];
    for (final rate in [5, 10, 15]) {
      final amountMinor = (subtotalMinor * rate / 100).round();
      if (amountMinor > 0 &&
          amountMinor <= 100000000 &&
          (suggestions.isEmpty || amountMinor != suggestions.last.$2)) {
        suggestions.add((rate, amountMinor));
      }
    }
    final formatPercent = NumberFormat.percentPattern();

    void choose(num amount) {
      controller.globalKey.currentState?.fields[name]?.didChange(
        amount == 0 ? '' : '$amount',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (suggestions.isNotEmpty)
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
                    label: Text(
                      '${formatPercent.format(rate / 100)} · '
                      '${Utilities.formatPrice(context, amountMinor / 100, currencyCode: currency, decimalDigits: null)}',
                    ),
                    selected: selected == amountMinor / 100,
                    onSelected: (_) => choose(
                      amountMinor % 100 == 0
                          ? amountMinor ~/ 100
                          : amountMinor / 100,
                    ),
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
        FormBuilderTextField(
          name: name,
          initialValue: field.defaultValue?.toString(),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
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
            return null;
          },
        ),
      ],
    );
  }
}
