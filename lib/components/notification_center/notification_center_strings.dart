import 'package:easy_localization/easy_localization.dart';

class NotificationCenterStrings {
  static String text(String key) => 'NotificationCenter.$key'.tr();
  static String get title => text('title');
  static String emailHelp(int windowSeconds) =>
      'NotificationCenter.emailHelp'.tr(
        namedArgs: {'minutes': '${Duration(seconds: windowSeconds).inMinutes}'},
      );
  static String kind(String kind) =>
      const {
        'occasion_joined',
        'event_capacity_full',
        'form_opened',
        'form_closed',
        'customer_order_request',
        'ticket_resale_payout',
        'order_created',
        'waitlist_registered',
        'order_cancelled',
        'offer_accepted',
        'offer_declined',
        'offer_expired',
        'capacity_warning',
        'capacity_full',
        'capacity_reopened',
        'bank_problem',
        'email_problem',
        'payment_problem',
        'provider_problem',
        'order_payment_received',
      }.contains(kind)
      ? text('kinds.$kind')
      : title;
  static String status(String status) =>
      const {
        'membership_active',
        'membership_left',
        'active',
        'recovered',
        'resolved',
        'problem',
        'ordered',
        'paid',
        'sent',
        'storno',
        'cancelled',
        'waiting',
        'waitlisted',
        'offered',
        'accepted',
        'declined',
        'expired',
        'pending',
        'preparing_payment',
        'used',
      }.contains(status)
      ? text('states.$status')
      : '';
  static String reason(String value) =>
      const {
        'manual',
        'schedule_start',
        'schedule_end',
        'schedule_changed',
        'complaint',
        'bounce',
        'reject',
        'rendering_failure',
        'provider_rendering_failed',
        'preparation_failed',
        'sending_failed',
        'send_outcome_unknown',
        'dead',
        'suppressed',
        'delayed',
        'recipient_deferred',
        'capacity_deferred',
        'recipient_expired',
        'capacity_expired',
        'link_expired',
        'post_action_failed',
        'fio_token_invalid_or_inactive',
        'fio_receiving_account_mismatch',
        'bank_sync_retry_required',
        'transport_unavailable',
        'stale_health',
        'provider_restricted',
        'provider_access_revoked',
        'provider_unavailable',
      }.contains(value)
      ? text('reasons.$value')
      : text('needsAttention');
  static String activities(String kind, int count, {String? locale}) {
    String form(String key) => 'NotificationCenter.activityCounts.$kind.$key'
        .tr(namedArgs: {'count': '$count'});
    return Intl.plural(
      count,
      locale: locale,
      one: form('one'),
      few: form('few'),
      many: form('many'),
      other: form('other'),
    );
  }

  static String orders(int count, {String? locale}) =>
      _count('orders', count, locale);
  static String others(int count, {String? locale}) =>
      _count('others', count, locale);
  static String _count(String key, int count, String? locale) {
    String form(String category) =>
        'NotificationCenter.$key.$category'.tr(namedArgs: {'count': '$count'});
    return Intl.plural(
      count,
      locale: locale,
      one: form('one'),
      few: form('few'),
      many: form('many'),
      other: form('other'),
    );
  }

  static String daysAgo(int count, {String? locale}) {
    String form(String key) =>
        'NotificationCenter.daysAgo.$key'.tr(namedArgs: {'count': '$count'});
    return Intl.plural(
      count,
      locale: locale,
      one: form('one'),
      few: form('few'),
      many: form('many'),
      other: form('other'),
    );
  }

  static String places(int count, {String? locale}) {
    String form(String key) =>
        'NotificationCenter.places.$key'.tr(namedArgs: {'count': '$count'});
    // Keep Czech/Slovak few and Polish/Ukrainian many forms even when the
    // app's EasyLocalization default ignores those plural categories.
    return Intl.plural(
      count,
      locale: locale,
      one: form('one'),
      few: form('few'),
      many: form('many'),
      other: form('other'),
    );
  }

  static String capacity(int remaining, int limit) =>
      'NotificationCenter.capacity'.tr(
        namedArgs: {'remaining': '$remaining', 'limit': '$limit'},
      );
  static String held(int count) =>
      'NotificationCenter.heldForWaiting'.tr(namedArgs: {'count': '$count'});
}
