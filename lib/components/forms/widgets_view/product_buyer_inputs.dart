import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';
import 'package:festapp_core/forms.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:material_ui/material_ui.dart';

String productBuyerText(String key) => 'ProductBuyerFields.$key'.tr();

class ProductBuyerInputs extends StatelessWidget {
  const ProductBuyerInputs({
    super.key,
    required this.scope,
    required this.fields,
    this.quantityLimit = 1,
    this.answers = const {},
  });

  final String scope;
  final List<ProductBuyerField> fields;
  final int quantityLimit;
  final Map<String, Object> answers;

  static String scopeFor(Object fieldId, Object productId) =>
      'product:$fieldId:$productId';

  static Map<String, Object> readAnswers(
    FormBuilderState? form,
    String scope,
    List<ProductBuyerField> fields,
  ) {
    final answers = <String, Object>{};
    for (final field in fields) {
      final value = form?.fields['$scope:answer:${field.id}']?.value;
      if (field.type == ProductBuyerFieldType.selectMany && value is List) {
        final selected = [
          for (final option in field.options)
            if (value.contains(option.id)) option.id,
        ];
        if (selected.isNotEmpty) answers[field.id] = selected;
      } else if (value is String && value.trim().isNotEmpty) {
        answers[field.id] = value.trim();
      }
    }
    return answers;
  }

  static int readQuantity(FormBuilderState? form, String scope) =>
      form?.fields['$scope:quantity']?.value as int? ?? 1;

  static Map<String, Object> valuesForRefresh(
    FormBuilderState? previous,
    String scope, {
    required List<ProductBuyerField> previousFields,
    required List<ProductBuyerField> fields,
    int quantityLimit = 1,
  }) {
    final previousTypes = {
      for (final field in previousFields) field.id: field.type,
    };
    final values = <String, Object>{};
    for (final field in fields) {
      if (previousTypes[field.id] != field.type) continue;
      final name = '$scope:answer:${field.id}';
      final value = previous?.fields[name]?.value;
      switch (field.type) {
        case ProductBuyerFieldType.text:
          if (value is String) values[name] = value;
        case ProductBuyerFieldType.select:
          if (value is String &&
              field.options.any((option) => option.id == value)) {
            values[name] = value;
          }
        case ProductBuyerFieldType.selectMany:
          if (value is List) {
            values[name] = [
              for (final option in field.options)
                if (value.contains(option.id)) option.id,
            ];
          }
      }
    }
    if (quantityLimit > 1) {
      values['$scope:quantity'] = readQuantity(
        previous,
        scope,
      ).clamp(1, quantityLimit);
    }
    return values;
  }

  static List<Widget> selectedProducts(
    int fieldId,
    Iterable<FormOptionDefinition> selected,
  ) => [
    for (final product in selected.whereType<FormOptionProductModel>())
      if (product.isAvailable &&
          (product.buyerFields.isNotEmpty || product.maxPerParticipant > 1))
        Padding(
          key: ValueKey(scopeFor(fieldId, product.id)),
          padding: const EdgeInsetsDirectional.only(top: 8, start: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(product.title),
              ProductBuyerInputs(
                scope: scopeFor(fieldId, product.id),
                fields: product.buyerFields,
                quantityLimit: product.maxPerParticipant,
              ),
            ],
          ),
        ),
  ];

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final field in fields)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: _answer(field),
        ),
      if (quantityLimit > 1)
        FormBuilderField<int>(
          name: '$scope:quantity',
          initialValue: 1,
          builder: (field) {
            final state =
                field as FormBuilderFieldState<FormBuilderField<int>, int>;
            final quantity = (field.value ?? 1).clamp(1, quantityLimit);
            final label = productBuyerText('quantity');
            return InputDecorator(
              decoration: InputDecoration(
                labelText: label,
                floatingLabelBehavior: FloatingLabelBehavior.always,
                helperText: fields.isEmpty
                    ? null
                    : productBuyerText('quantityAnswersHint'),
                helperMaxLines: 3,
                enabled: state.enabled,
              ),
              child: Row(
                children: [
                  IconButton.outlined(
                    tooltip: productBuyerText('removeUnit'),
                    onPressed: state.enabled && quantity > 1
                        ? () => field.didChange(quantity - 1)
                        : null,
                    icon: const Icon(Icons.remove),
                  ),
                  SizedBox(
                    width: 48,
                    child: Semantics(
                      liveRegion: true,
                      label: '$label: $quantity',
                      excludeSemantics: true,
                      child: Text('$quantity', textAlign: TextAlign.center),
                    ),
                  ),
                  IconButton.outlined(
                    tooltip: productBuyerText('addUnit'),
                    onPressed: state.enabled && quantity < quantityLimit
                        ? () => field.didChange(quantity + 1)
                        : null,
                    icon: const Icon(Icons.add),
                  ),
                ],
              ),
            );
          },
        ),
    ],
  );

  Widget _answer(ProductBuyerField field) {
    final name = '$scope:answer:${field.id}';
    final label = field.required ? '${field.label} *' : field.label;
    String? validate(String? value) {
      if (field.required && (value == null || value.trim().isEmpty)) {
        return CommonStrings.fieldCannotBeEmpty;
      }
      if ((value ?? '').trim().runes.length > ProductBuyerField.maxNoteLength &&
          field.type == ProductBuyerFieldType.text) {
        return productBuyerText('answerInvalid');
      }
      return null;
    }

    if (field.type == ProductBuyerFieldType.selectMany) {
      final current = answers[field.id];
      return FormBuilderCheckboxGroup<String>(
        name: name,
        initialValue: current is List
            ? current.whereType<String>().toList()
            : const [],
        decoration: InputDecoration(labelText: label),
        orientation: OptionsOrientation.vertical,
        validator: (selected) => field.required && (selected?.isEmpty ?? true)
            ? CommonStrings.fieldCannotBeEmpty
            : null,
        options: [
          for (final option in field.options)
            FormBuilderFieldOption(value: option.id, child: Text(option.label)),
        ],
      );
    }
    if (field.type == ProductBuyerFieldType.text) {
      return FormBuilderTextField(
        name: name,
        initialValue: answers[field.id] as String?,
        decoration: InputDecoration(labelText: label),
        validator: validate,
        minLines: 2,
        maxLines: 4,
      );
    }
    return FormBuilderDropdown<String>(
      name: name,
      initialValue: answers[field.id] as String? ?? '',
      decoration: InputDecoration(labelText: label),
      validator: validate,
      items: [
        DropdownMenuItem(value: '', child: Text(productBuyerText('choose'))),
        for (final option in field.options)
          DropdownMenuItem(value: option.id, child: Text(option.label)),
      ],
    );
  }
}
