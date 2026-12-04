enum ProductBuyerFieldType {
  text,
  select,
  selectMany;

  String get wireName => this == selectMany ? 'select_many' : name;

  static ProductBuyerFieldType fromWire(String value) =>
      value == 'select_many' ? selectMany : values.byName(value);
}

class ProductBuyerChoice {
  const ProductBuyerChoice({required this.id, required this.label});

  final String id;
  final String label;

  factory ProductBuyerChoice.fromJson(Map<String, dynamic> json) =>
      ProductBuyerChoice(
        id: json['id'] as String,
        label: json['label'] as String,
      );

  Map<String, dynamic> toJson() => {'id': id, 'label': label};
}

/// A descriptive question about one purchased product. Choices carry no price
/// or inventory of their own.
class ProductBuyerField {
  ProductBuyerField({
    required this.id,
    required this.type,
    required this.label,
    required this.required,
    List<ProductBuyerChoice> options = const [],
  }) : options = List.unmodifiable(options);

  static const maxFields = 8;
  static const maxOptions = 32;
  static const maxLabelLength = 120;
  static const maxNoteLength = 500;

  final String id;
  final ProductBuyerFieldType type;
  final String label;
  final bool required;
  final List<ProductBuyerChoice> options;

  factory ProductBuyerField.fromJson(Map<String, dynamic> json) =>
      ProductBuyerField(
        id: json['id'] as String,
        type: ProductBuyerFieldType.fromWire(json['type'] as String),
        label: json['label'] as String,
        required: json['required'] as bool,
        options: (json['options'] as List? ?? const [])
            .map(
              (option) => ProductBuyerChoice.fromJson(
                (option as Map).cast<String, dynamic>(),
              ),
            )
            .toList(),
      );

  static List<ProductBuyerField> readList(Object? json) =>
      (json as List? ?? const [])
          .map(
            (field) => ProductBuyerField.fromJson(
              (field as Map).cast<String, dynamic>(),
            ),
          )
          .toList();

  String displayAnswer(Object answer) {
    if (answer is List) {
      return options.where((option) => answer.contains(option.id))
          .map((option) => option.label).join(', ');
    }
    return options.where((option) => option.id == answer).firstOrNull?.label
        ?? answer.toString();
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.wireName,
    'label': label,
    'required': required,
    if (type != ProductBuyerFieldType.text)
      'options': options.map((option) => option.toJson()).toList(),
  };
}

String soldProductAnswerLabel(Map answer) =>
    (answer['optionLabels'] as List?)?.join(', ') ??
    (answer['optionLabel'] ?? answer['value']).toString();
