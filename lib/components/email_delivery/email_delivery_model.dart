import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';
import 'package:trina_grid/trina_grid.dart';
import 'package:fstapp/components/single_data_grid/pluto_abstract.dart';
import 'package:fstapp/services/time_helper.dart';

import 'email_delivery_strings.dart';

/// Redacted reporting metadata. Delivery history has no write operations.
class EmailDeliveryModel implements ITrinaRowModel {
  static const reference = 'email_model';
  static const _stateTimestampFields = {
    'accepted': 'accepted_at',
    'delivery': 'delivered_at',
    'open': 'opened_at',
    'click': 'clicked_at',
    'bounce': 'bounced_at',
    'complaint': 'complained_at',
  };
  @override
  final Object id;
  final String messageId;
  final String? recipient;
  final int? orderId;
  final String? orderSymbol;
  final DateTime? createdAt;
  final DateTime? stateAt;
  final String kind;
  final String state;
  final String? lastError;
  final Map<String, dynamic>? delivery;
  final bool hasDeliveryEvidence;
  final bool opened;
  final bool clicked;
  final bool trackingEnabled;

  /// Superseded schedules are audit records, not emails sent to the customer.
  bool get isSupersededReminderPlan =>
      kind == 'order_reminder' &&
      state == 'cancelled' &&
      lastError == 'reminder_superseded' &&
      !hasDeliveryEvidence;

  EmailDeliveryModel.fromJson(Map<String, dynamic> json)
    : delivery = (json['delivery'] as Map?)?.cast<String, dynamic>(),
      lastError = json['last_error'] as String?,
      hasDeliveryEvidence = const [
        'accepted_at',
        'delivered_at',
        'opened_at',
        'clicked_at',
        'bounced_at',
        'complained_at',
      ].any((key) => json[key] != null),
      recipient = json['recipient'] as String?,
      opened = json['opened_at'] != null,
      clicked = json['clicked_at'] != null,
      trackingEnabled = json['tracking_policy'] != 'disabled',
      id = switch (json['id']) {
        final num id => id.toInt(),
        final String id => id,
        _ => throw const FormatException('Invalid email delivery identifier'),
      },
      messageId = json['message_id'] as String? ?? '',
      orderId = (json['order_id'] as num?)?.toInt(),
      orderSymbol = json['order_symbol'] as String?,
      createdAt = switch (json['created_at']) {
        final String timestamp => DateTime.tryParse(timestamp),
        _ => null,
      },
      stateAt = switch (json['delivery']?['state_at'] ??
          json['state_at'] ??
          json[_stateTimestampFields[json['state']]]) {
        final String timestamp => DateTime.tryParse(timestamp),
        _ => null,
      },
      kind = json['customer_change'] == true
          ? 'customer_order_change'
          : json['message_kind'] as String,
      state = json['state'] as String;

  static EmailDeliveryModel fromPlutoJson(Map<String, dynamic> json) =>
      json[reference] as EmailDeliveryModel;

  /// Drain the authorized keyset pages before applying the standard grid's
  /// local sorting/filtering, so a filter never silently covers only one page.
  static Future<List<EmailDeliveryModel>> loadHistory(
    Future<dynamic> Function(String, Map<String, dynamic>) read,
    Map<String, dynamic> scope,
  ) async {
    final rows = <EmailDeliveryModel>[];
    int? before;
    while (true) {
      final result = await read('get_email_delivery_page', {
        ...scope,
        'p_limit': 100,
        if (before != null) 'p_before': before,
      });
      if (result is! List) throw const FormatException('Invalid email history');
      final page = result
          .map(
            (row) => EmailDeliveryModel.fromJson(
              Map<String, dynamic>.from(row as Map),
            ),
          )
          .toList();
      int? previous = before;
      for (final row in page) {
        final id = row.id as int;
        if (previous != null && id >= previous) {
          throw const FormatException('Email history cursor did not advance');
        }
        previous = id;
      }
      rows.addAll(page);
      if (page.length < 100) return rows;
      before = previous;
    }
  }

  @override
  TrinaRow toTrinaRow(BuildContext context) => TrinaRow(
    cells: {
      'id': TrinaCell(value: id),
      EshopColumnIds.ORDER_SYMBOL: TrinaCell(value: orderSymbol ?? ''),
      'state_at': TrinaCell(
        value: stateAt == null
            ? ''
            : DateFormat('yyyy-MM-dd HH:mm').format(stateAt!.toOccasionTime()),
      ),
      'recipient': TrinaCell(value: recipient ?? ''),
      'activity': TrinaCell(
        value: [
          if (opened) EmailDeliveryStrings.state('open'),
          if (clicked) EmailDeliveryStrings.state('click'),
          if (!opened && !clicked)
            EmailDeliveryStrings.state(
              trackingEnabled ? 'not_observed' : 'tracking_disabled',
            ),
        ].join(' · '),
      ),
      'kind': TrinaCell(value: EmailDeliveryStrings.kind(kind)),
      'state': TrinaCell(value: EmailDeliveryStrings.state(state)),
      'detail': TrinaCell(value: ''),
      reference: TrinaCell(value: this),
    },
  );

  @override
  Future<void> deleteMethod(BuildContext context) async =>
      throw UnsupportedError('Email history is read-only');
  @override
  Future<void> updateMethod(BuildContext context) async =>
      throw UnsupportedError('Email history is read-only');
  @override
  String toBasicString() => '$id';
}
