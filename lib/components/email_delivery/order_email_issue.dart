import 'package:flutter/foundation.dart';

import 'email_delivery_strings.dart';

/// The server chooses current issues; all order surfaces share this classifier.
class OrderEmailIssue {
  static final changes = ValueNotifier<int>(0);
  OrderEmailIssue(this.data);
  final Map<String, dynamic> data;
  static List<OrderEmailIssue> fromSummary(Map<String, dynamic>? summary) =>
      ((summary?['current_issues'] as List?) ?? const [])
          .map((e) => OrderEmailIssue(Map<String, dynamic>.from(e as Map)))
          .toList();
  static bool needsAttention(String state) => const {
    'expired',
    'retry_wait',
    'unknown',
    'dead',
    'bounce',
    'complaint',
    'suppressed',
    'reject',
    'rendering_failure',
    'delay',
    'post_action_failed',
    'blocked',
  }.contains(state);
  String get sourceId => data['source_message_id'].toString();
  String get messageId => data['message_id'].toString();
  String get kind => data['kind'].toString();
  String get state => data['state'].toString();
  String get originalRecipient => data['original_recipient']?.toString() ?? '';
  String get recipient {
    final current = data['recipient']?.toString().trim() ?? '';
    return current.isNotEmpty ? current : originalRecipient.trim();
  }

  /// Queue and provider acceptance are progress, not delivery failures.
  /// Keep the server's entries intact for resend/repair guards.
  bool get awaitingDelivery =>
      const {'pending', 'preparing', 'sending', 'accepted'}.contains(state) &&
      data['reason'] == null &&
      data['suppression_reason'] == null;
  bool get preparationFailed => data['reason'] == 'preparation_failed';
  bool get retryingPreparation => preparationFailed && state == 'retry_wait';
  bool get uncertain => state == 'unknown' || state == 'sending';
  bool get isFailure =>
      const {
        'bounce',
        'complaint',
        'reject',
        'rendering_failure',
        'dead',
        'suppressed',
        'post_action_failed',
      }.contains(state) &&
      data['resolution'] != 'waiting_repair' &&
      data['resolution'] != 'cancelled';
  bool blocksRecipient(String email) =>
      (data['suppression_reason'] != null ||
          state == 'complaint' ||
          state == 'suppressed') &&
      email.trim().toLowerCase() ==
          (data['recipient'] ?? originalRecipient).toString().toLowerCase();
  String? get reasonDescription =>
      switch (data['suppression_reason'] ?? data['reason']) {
        'recipient_expired' || 'capacity_expired' || 'link_expired' =>
          EmailDeliveryStrings.deliveryReason(data['reason'] as String?),
        'preparation_failed' =>
          retryingPreparation
              ? EmailDeliveryStrings.recovery('preparationRetry')
              : EmailDeliveryStrings.state('preparation_failed'),
        'complaint' => EmailDeliveryStrings.recovery('spam'),
        'hard_bounce' => EmailDeliveryStrings.recovery('hardBounce'),
        'queue_paused' => EmailDeliveryStrings.recovery('paused'),
        'queue_limit' ||
        'capacity_deferred' ||
        'recipient_deferred' ||
        'throttled' => EmailDeliveryStrings.recovery('limited'),
        'lease_expired' ||
        'sender_ambiguous' => EmailDeliveryStrings.recovery('uncertain'),
        _ => null,
      };
  bool get canResend =>
      kind != 'customer_order_change' &&
      !uncertain &&
      !retryingPreparation &&
      !const {'pending', 'preparing', 'blocked'}.contains(state) &&
      state != 'post_action_failed' &&
      data['obsolete'] != true &&
      data['resolution'] != 'cancelled' &&
      data['resolution'] != 'waiting_repair';
  String get description => _description();
  String get tooltipDescription => _description(includeRecipient: true);

  String _description({bool includeRecipient = false}) {
    final status = switch (data['resolution']) {
      'cancelled' => EmailDeliveryStrings.recovery('cancelled'),
      'waiting_repair' => EmailDeliveryStrings.recovery('waiting'),
      'stale_delivery' => EmailDeliveryStrings.recovery('staleDelivery'),
      _ => EmailDeliveryStrings.state(state),
    };
    return '${EmailDeliveryStrings.kind(kind)}${!includeRecipient || recipient.isEmpty ? '' : ' ($recipient)'}: $status';
  }
}
