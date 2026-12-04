import 'package:festapp_core/eshop.dart';

typedef SoldProductAnswer = ({String id, String label, Object value, String displayValue});

class OrderDataProductModel {
  final int? id;
  final int? orderItemId;
  final List<ProductBuyerField> buyerFields;
  final List<SoldProductAnswer> buyerAnswers;
  final String? type;

  /// Charged net amount from the sold snapshot.
  final double? price;
  final double? basePrice;
  final double discountAmount;
  final String? title;
  final String? typeTitle;
  final String? spotTitle;
  final String? spotGroupTitle;
  final String? currencyCode;

  OrderDataProductModel({
    this.id,
    this.orderItemId,
    this.buyerFields = const [],
    this.buyerAnswers = const [],
    this.type,
    this.price,
    this.basePrice,
    this.discountAmount = 0,
    this.title,
    this.typeTitle,
    this.spotTitle,
    this.spotGroupTitle,
    this.currencyCode,
  });

  factory OrderDataProductModel.fromJson(Map<String, dynamic> json) {
    return OrderDataProductModel(
      id: json['id'],
      orderItemId: json['order_product_ticket_id'] as int?,
      buyerFields: ProductBuyerField.readList(json['buyer_fields']),
      buyerAnswers: [
        for (final entry in json['buyer_answers'] as List? ?? const [])
          (id: entry['id'] as String, label: entry['label'] as String,
            value: entry['value'] as Object, displayValue: soldProductAnswerLabel(entry)),
      ],
      type: json['type'],
      basePrice: double.tryParse('${json['base_price']}'),
      discountAmount: double.tryParse('${json['discount_amount']}') ?? 0,
      price: json['price'] != null
          ? double.tryParse(json['price'].toString())
          : null,
      title: json['title'],
      typeTitle: json['type_title'],
      spotTitle: json['spot_title'],
      spotGroupTitle: json['spot_group_title'],
      currencyCode: json['currency_code'],
    );
  }

  @override
  String toString() {
    return title ?? "Product #$id";
  }
}
