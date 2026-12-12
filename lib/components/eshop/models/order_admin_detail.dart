import 'package:collection/collection.dart';
import 'package:festapp_core/forms.dart';

import 'order_model.dart';
import 'order_data_product_model.dart';

Map<String, dynamic> detailMap(dynamic value) =>
    value is Map ? Map<String, dynamic>.from(value) : {};
List<Map<String, dynamic>> detailRows(dynamic value) =>
    (value as List? ?? const []).map(detailMap).toList();

typedef OrderContributionEdit = ({
  double amount,
  String currency,
  String revision,
});

typedef OrderProductBuyerEdit = ({
  OrderDataProductModel product,
  String revision,
});

/// Admin read contract: snapshots, live identities and geometry stay separate.
class OrderAdminDetail {
  OrderAdminDetail(this.json);
  final Map<String, dynamic> json;
  Map<String, dynamic> get order => detailMap(json['order']);
  OrderModel get model => OrderModel.fromJson({
    ...order,
    if (json['waitlistSummary'] != null)
      'waitlistSummary': json['waitlistSummary'],
  });
  OrderProductBuyerEdit? productBuyerEdit(int ticketId, int? itemId) {
    final revision = json['orderRevision'] as String?;
    if (!canWrite || revision == null || itemId == null) return null;
    final ticket = tickets.firstWhereOrNull(
      (ticket) => ticket['id'] == ticketId,
    );
    if (ticket == null ||
        !detailRows(ticket['items']).any(
          (item) => item['id'] == itemId && item['canEditBuyerAnswers'] == true,
        ))
      return null;
    final snapshot = detailRows(ticket['snapshot']?['products'])
        .firstWhereOrNull(
          (product) => product['order_product_ticket_id'] == itemId,
        );
    if (snapshot == null) return null;
    final product = OrderDataProductModel.fromJson(snapshot);
    if (product.buyerFields.isEmpty) return null;
    return (product: product, revision: revision);
  }

  OrderContributionEdit? get contributionEdit {
    if (!canWrite || json['capabilities']?['editContribution'] != true) {
      return null;
    }
    final contribution = detailMap(order['data']?['contribution']);
    final amount = contribution['amount'];
    final currency = contribution['currency'];
    final revision = json['orderRevision'];
    if (amount is! num ||
        amount <= 0 ||
        currency is! String ||
        revision is! String) {
      return null;
    }
    return (amount: amount.toDouble(), currency: currency, revision: revision);
  }

  Map<String, dynamic> get payment => detailMap(json['payment']);
  Map<String, dynamic> get bankPaymentDetails =>
      detailMap(json['bankPaymentDetails']);
  Map<String, dynamic> get emailSummary => detailMap(json['emailSummary']);
  List<Map<String, dynamic>> get tickets => detailRows(json['tickets']);
  List<Map<String, dynamic>> get places => detailRows(json['places']);
  List<Map<String, dynamic>> get plans => detailRows(json['plans']);
  List<FormFieldDefinition> get fields =>
      detailRows(json['fields']).map(FormFieldDefinition.fromJson).toList();
  String get placementFingerprint => json['placementFingerprint'] as String;
  bool get canWrite => json['capabilities']?['write'] == true;
}
