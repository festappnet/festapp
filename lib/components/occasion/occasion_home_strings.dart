import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/app_config.dart';

/// Localized strings for the occasion home page and its navigation tabs.
/// Keys live under the "OccasionHome" namespace in assets/translations/*.json.
class OccasionHomeStrings {
  static String get home => 'OccasionHome.home'.tr(); // "Home"
  static String get news => 'OccasionHome.news'.tr(); // "News"
  static bool get usesPrayersSection =>
      AppConfig.backendActivationTenantId == 'hvezdamorska';
  static String get prayers => 'OccasionHome.prayers'.tr();
  static String get more =>
      usesPrayersSection ? prayers : 'OccasionHome.more'.tr();
  static String get addToSchedule =>
      'OccasionHome.addToSchedule'.tr(); // "Add To Schedule"
}
