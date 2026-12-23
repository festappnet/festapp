import 'package:easy_localization/easy_localization.dart';

import '../features/feature_service.dart';

class BuyerEmailStrings {
  static String get marketingNewsletterHint =>
      'BuyerEmail.marketingNewsletterHint'.tr();
  static String get newsletterSettings => 'BuyerEmail.newsletterSettings'.tr();

  static String _text(String key) => 'BuyerEmail.$key'.tr();
  static String get open => FeatureService.usesTicketTerminology()
      ? _text('open')
      : _text('openRegistrants');
  static String? get registrationAudience =>
      FeatureService.usesTicketTerminology()
      ? null
      : _text('registrationAudience');
  static String get includeWaitlist => _text('includeWaitlist');
  static String get newMessage => _text('newMessage');
  static String get editMessage => _text('editMessage');
  static String get noRecipients => _text('noRecipients');
  static String get unavailable => _text('unavailable');
  static String get verificationRequired => _text('verificationRequired');
  static String get subject => _text('subject');
  static String get body => _text('body');
  static String heading(String occasionTitle) =>
      'BuyerEmail.defaultHeading'.tr(namedArgs: {'occasion': occasionTitle});
  static String get previewTitle => _text('previewTitle');
  static String get preview => _text('preview');
  static String get send => _text('send');
  static String get test => _text('test');
  static String get testUnavailable => _text('testUnavailable');
  static String get history => _text('history');
  static String get historyDetail => _text('historyDetail');
  static String get sentMessage => _text('sentMessage');
  static String get sentMessageUnavailable => _text('sentMessageUnavailable');
  static String get historyRecipientsUnavailable =>
      _text('historyRecipientsUnavailable');
  static String get older => _text('older');
  static String get refresh => _text('refresh');
  static String get purpose => _text('purpose');
  static String get queued => _text('queued');
  static String get emptyHistory => _text('emptyHistory');
  static String get denied => _text('denied');
  static String get changed => _text('changed');
  static String get limit => _text('limit');
  static String get invalid => _text('invalid');
  static String get unknown => _text('unknown');
  static String get error => _text('error');
  static String get recover => _text('recover');
  static String get retry => _text('retry');
  static String get notFound => _text('notFound');
  static String get editRecipients => _text('editRecipients');
  static String get hideRecipients => _text('hideRecipients');
  static String get findRecipient => _text('findRecipient');
  static String get selectAllRecipients => _text('selectAllRecipients');
  static String get excludeAllRecipients => _text('excludeAllRecipients');
  static String get noMatchingRecipients => _text('noMatchingRecipients');
  static String excluded(int count) =>
      'BuyerEmail.excluded'.tr(args: [count.toString()]);
  static String recipients(int count) =>
      'BuyerEmail.recipients'.tr(args: [count.toString()]);
  static String missing(int count) =>
      'BuyerEmail.missing'.tr(args: [count.toString()]);
  static String suppressed(int count) =>
      'BuyerEmail.suppressed'.tr(args: [count.toString()]);
  static String confirm(int count, {String? locale}) {
    final category = Intl.plural(
      count,
      locale: locale,
      one: 'one',
      few: 'few',
      many: 'many',
      other: 'other',
    );
    return 'BuyerEmail.confirm.$category'.tr(namedArgs: {'count': '$count'});
  }

  static String replyTo(String address) =>
      'BuyerEmail.replyTo'.tr(args: [address]);
  static String result(String kind, Object count) =>
      'BuyerEmail.results.$kind'.tr(args: [count.toString()]);
}
