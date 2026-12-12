import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/holder_models/field_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/services/utilities_all.dart';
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

    void choose(int amount) {
      controller.globalKey.currentState?.fields[name]?.didChange(
        amount == 0 ? '' : '$amount',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (currency == 'CZK' || !field.isRequired)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (currency == 'CZK')
                  for (final amount in [20, 30, 50])
                    ChoiceChip(
                      label: Text(
                        Utilities.formatPrice(
                          context,
                          amount.toDouble(),
                          currencyCode: currency,
                          decimalDigits: 0,
                        ),
                      ),
                      selected: selected == amount,
                      onSelected: (_) => choose(amount),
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
