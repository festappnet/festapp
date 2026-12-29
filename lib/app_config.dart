import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/app_management/language_model.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';

class AppConfig {
  static const bool organizerLandingEnabled = false;
  static const String organizerHelpLanguage = "";
  static const int maxTicketsPerOrder = 20;
  // The web build enables the optional step-by-step creation menu.
  static const bool occasionSetupEnabled =
      bool.fromEnvironment('FESTAPP_OCCASION_SETUP');
  static const String supabaseUrl = 'https://kjdpmixlnhntmxjedpxh.supabase.co';
  static const String anonKey = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImtqZHBtaXhsbmhudG14amVkcHhoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3MDE5NDI5NzEsImV4cCI6MjAxNzUxODk3MX0.06nTXCL-i1GxLckfEyCNlVVwt62QTzKUezqmsYSR_MI';
  static const String effectiveSupabaseUrl = String.fromEnvironment(
    'FESTAPP_SUPABASE_URL',
    defaultValue: supabaseUrl,
  );
  static const String effectiveSupabaseAnonKey = String.fromEnvironment(
    'FESTAPP_SUPABASE_ANON_KEY',
    defaultValue: anonKey,
  );
  static const String supabaseAuthStorageKey = 'sb-kjdpmixlnhntmxjedpxh-auth-token';
  static const String backendActivationTenantId = 'festapp';
  static const String backendActivationManifestUrl = 'https://live.festapp.net/backend-activation.json';
  static const String backendActivationCanonicalManifestSha256 = '15298165a25a6739f6a53b516552be2ac0faff6362edfb5b9893e5f4a80dd4aa';
  static const String backendActivationCanonicalSupabaseUrl = 'https://api.festapp.net';
  static const String backendActivationCanonicalAnonKey = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoiYW5vbiIsImlzcyI6InN1cGFiYXNlIiwiaWF0IjoxNzg3OTA4NjQyLCJleHAiOjE5NDU1ODg2NDJ9.uE20X1ueXZlul4F1fRfV5wXFVlGd8QKBFUHMIo1XD4M';
  static const int backendActivationCanonicalOrganizationId = 1;
  static const String backendActivationCanonicalProfileSha256 = '56c1b82dbff2aa967268c98d95acddd3d156004d6339c19f9b85b0ae49490e4f';
  static const String clientSyncTenantId = 'festapp';
  static const String appName = 'Festapp';
  static const String informationSectionLabel = 'information';
  static String get mapTitle => CommonStrings.map;
  static const bool showPWAInstallOption = true;
  static const bool isOwnProgramSupportedWithoutSignIn = true;
  static const bool isOwnProgramSupported = true;
  static const bool isNotificationsSupported = true;
  static const bool isWebNotificationsSupported = true;
  static const String oneSignalAppId = '73f77f22-961a-4ded-9647-e33a7ac14f90';
  static const String oneSignalWebAppId = '73f77f22-961a-4ded-9647-e33a7ac14f90';
  static const String pushAppGeneration = 'festapp_cutover_v1';
  static const String effectivePushAppGeneration = String.fromEnvironment(
    'FESTAPP_PUSH_APP_GENERATION',
    defaultValue: pushAppGeneration,
  );
  static const String logoAsset = 'assets/icons/fstapplogo.svg';
  static const String darkLogoAsset = 'assets/icons/fstapplogo.dark.svg';
  static const String programLogoAsset = 'assets/icons/fstapplogo.svg';
  static const String loadingStyle = 'spinner';
  static const String defaultAdministrationRoute = NavigationPaths.admin;

  static int organization = 1;
  //setup occasion id to force occasion
  static const String? forceOccasionLink = null;
  static const bool isPublicNotificationSendingDisabled = false;
  static const bool isAllUnit = false;
  static const bool isAppSupported = bool.fromEnvironment('FESTAPP_APP_SUPPORTED', defaultValue: true);
  static const bool isWebclientSupported = true;
  static const bool webmailEnabled = true;
  static const String webmailOrigin = 'https://mail.festapp.net';
  static const bool isContractFeatureEnabled = false;
  static const bool showBankSupportRole = false;

  static const bool platformUpdatesEnabled = false;
  static const String configuredWebLink = "https://live.festapp.net";
  static const bool independentWeb = bool.fromEnvironment('FESTAPP_SELF_HOSTED');
  static String get webLink => independentWeb ? Uri.base.origin : configuredWebLink;
  static const String privacyUrl = "https://live.festapp.net/privacy/";
  static const String privacyChoicesUrl = "https://live.festapp.net/privacy/choices/";
  static const String termsUrl = "https://live.festapp.net/terms/";
  static const String supportUrl = "https://live.festapp.net/support/";
  static const String deleteAccountUrl = "https://live.festapp.net/delete-account/";
  static const String syncHeadOrigin = "https://sync.festapp.net";
  static const String syncAssetOrigin = "https://assets.festapp.net";
  static const String imageApiUrl = 'https://image-api.festapp.net';
  static const String imageProjectId = 'default';
  static bool isProLicense = true;
  static const int imagesMaxWidth = 780;
  static const int imagesMaxBytes = 800000;

  static const int daySplitHour = 4;

  static const bool areAllVolunteersApprovers = false;

  static const bool isFeedbackEnabled = true;
  static const String feedbackEmail = "info@festapp.net";

  static bool isNotificationsCurrentlySupported() {
    if (kIsWeb) {
      return isNotificationsSupported &&
          isWebNotificationsSupported &&
          oneSignalWebAppId.isNotEmpty;
    }
    return isNotificationsSupported && oneSignalAppId.isNotEmpty;
  }

  static const String? legacyAutoLanguage = null;

  static List<LanguageModel> availableLanguages() => [
        LanguageModel(const Locale("cs"), "Čeština"),
        LanguageModel(const Locale("en"), "English"),
      ];

  /// This is the single definition place for the prefix structure.
  /// It combines the organization ID and the separator (e.g., "2+").
  static String get _prefixBase => "$organization+";

  static String getUserPrefix(String email) {
    return "$_prefixBase$email";
  }

  static String removeUserPrefix(String emailWithPrefix) {
    if (emailWithPrefix.startsWith(_prefixBase)) {
      return emailWithPrefix.substring(_prefixBase.length);
    }
    return emailWithPrefix;
  }

  static List<String> compatibleUrls() => [AppConfig.webLink];
}
