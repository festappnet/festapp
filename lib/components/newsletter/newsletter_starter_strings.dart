import 'package:easy_localization/easy_localization.dart';

enum NewsletterStarter {
  invitation,
  sales,
  reminder,
  thanks;

  String get label => 'NewsletterStarters.$name.label'.tr();
  String get subject => 'NewsletterStarters.$name.subject'.tr();
  String get body => 'NewsletterStarters.$name.body'.tr();
}

abstract final class NewsletterStarterStrings {
  static String get choose => 'NewsletterStarters.choose'.tr();
  static String get apply => 'NewsletterStarters.apply'.tr();
  static String get replace => 'NewsletterStarters.replace'.tr();
  static String get warning => 'NewsletterStarters.warning'.tr();
  static String get footer => 'NewsletterStarters.footer'.tr();

  static String preview(String text, String? title) => text
      .replaceAll('{{greeting}}', 'NewsletterStarters.exampleGreeting'.tr())
      .replaceAll(
        '{{occasionTitle}}',
        title?.trim().isNotEmpty == true
            ? title!
            : '[${'EmailTemplates.subs.occasionTitle'.tr()}]',
      );
}
