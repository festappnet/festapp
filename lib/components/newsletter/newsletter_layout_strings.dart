import 'package:easy_localization/easy_localization.dart';

enum NewsletterLayout {
  classic(0),
  featured(1),
  gallery(3);

  const NewsletterLayout(this.imageLimit);
  final int imageLimit;
  String get label => 'NewsletterLayouts.$name'.tr();
}

abstract final class NewsletterLayoutStrings {
  static String get layout => 'NewsletterLayouts.layout'.tr();
  static String get removePhotos => 'NewsletterLayouts.removePhotos'.tr();
  static String get warning => 'NewsletterLayouts.warning'.tr();
  static String get alt => 'NewsletterLayouts.alt'.tr();
  static String get action => 'NewsletterLayouts.action'.tr();
  static String get label => 'NewsletterLayouts.label'.tr();
  static String get url => 'NewsletterLayouts.url'.tr();
  static String get invalidAction => 'NewsletterLayouts.invalidAction'.tr();
  static String get invalidImage => 'NewsletterLayouts.invalidImage'.tr();
  static String get footer => 'NewsletterLayouts.footer'.tr();
}
