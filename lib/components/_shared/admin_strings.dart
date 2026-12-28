import 'package:easy_localization/easy_localization.dart';

/// Contains all the strings for the Admin-facing panels and components.
class AdministrationStrings {
  // Existing Strings
  static String get findUnitHint =>
      'Administration.findUnitHint'.tr(); // "Find unit..."
  static String get newUnitButton =>
      'Administration.newUnitButton'.tr(); // "New unit"
  static String get addOrganizationFavorite =>
      'Administration.addOrganizationFavorite'.tr();
  static String get removeOrganizationFavorite =>
      'Administration.removeOrganizationFavorite'.tr();
  static String get findOccasionHint =>
      'Administration.findOccasionHint'.tr(); // "Find occasion..."
  static String get newOccasionButton =>
      'Administration.newOccasionButton'.tr(); // "New occasion"
  static String get viewApp => 'Administration.viewApp'.tr(); // "View App"
  static String get reservations =>
      'Administration.reservations'.tr(); // "Reservations"
  static String get oneSignalSecretManagedServerSide =>
      'Administration.oneSignalSecretManagedServerSide'.tr();
  static String get webAnalytics => 'Administration.webAnalytics'.tr();
  static String get analyticsVisits => 'Administration.analyticsVisits'.tr();
  static String get analyticsCoverage =>
      'Administration.analyticsCoverage'.tr();
  static String get analyticsPages => 'Administration.analyticsPages'.tr();
  static String get organizationSettings =>
      'Administration.organizationSettings'.tr();
  static String get platformAdministrators =>
      'Administration.platformAdministrators'.tr();
  static String get platformAdministratorHidden =>
      'Administration.platformAdministratorHidden'.tr();
  static String get platformAdministratorsLoadError =>
      'Administration.platformAdministratorsLoadError'.tr();
  static String get platformAdministratorsEmpty =>
      'Administration.platformAdministratorsEmpty'.tr();
  static String get platformAdministratorSelect =>
      'Administration.platformAdministratorSelect'.tr();
  static String get platformAdministratorUnavailable =>
      'Administration.platformAdministratorUnavailable'.tr();
  static String get platformAdministratorUnnamed =>
      'Administration.platformAdministratorUnnamed'.tr();
  static String get openCloudflareAnalytics =>
      'Administration.openCloudflareAnalytics'.tr();

  static String get googleLoginEnabled =>
      'Administration.googleLoginEnabled'.tr();
  static String get googleLoginDescription =>
      'Administration.googleLoginDescription'.tr();

  static String get buyerEmailTitle => 'Administration.buyerEmailTitle'.tr();
  static String get buyerEmailActive => 'Administration.buyerEmailActive'.tr();
  static String get buyerEmailInactive =>
      'Administration.buyerEmailInactive'.tr();
  static String get buyerEmailUnknown =>
      'Administration.buyerEmailUnknown'.tr();

  // New Strings for Occasion Creation
  static String get myFestival =>
      'Administration.myFestival'.tr(); // "myfestival"
  static String get addNewEventTitle =>
      'Administration.addNewEventTitle'.tr(); // "Add New Event"
  static String get titleLabel => 'Administration.titleLabel'.tr(); // "Title"
  static String get linkLabel => 'Administration.linkLabel'.tr(); // "Link"
  static String get eventAvailableAt => 'Administration.eventAvailableAt'
      .tr(); // "This event will be available at"
  static String get cancelButton =>
      'Administration.cancelButton'.tr(); // "Cancel"
  static String get createButton =>
      'Administration.createButton'.tr(); // "Create"
  static String get linkIsRequiredError =>
      'Administration.linkIsRequiredError'.tr(); // "Link is required"
  static String get invalidCharactersError =>
      'Administration.invalidCharactersError'.tr(); // "Invalid characters"
  static String get linkInUseError =>
      'Administration.linkInUseError'.tr(); // "Link already in use"
}
