import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/app_management/language_model.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';

class AppConfig {
  static const bool organizerLandingEnabled = true;
  static const String organizerHelpLanguage = "en";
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
  static const String supabaseAuthStorageKey = 'sb-festappticketsglobal-auth-token';
  static const String backendActivationTenantId = 'festappticketsglobal';
  static const String backendActivationManifestUrl = 'https://tickets.festapp.net/backend-activation.json';
  static const String backendActivationCanonicalManifestSha256 = '3a1ac8b7d50b65f01efbd7039304f72df4cec8dacfab1f973992db9b9a966f38';
  static const String backendActivationCanonicalSupabaseUrl = 'https://api.festapp.net';
  static const String backendActivationCanonicalAnonKey = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoiYW5vbiIsImlzcyI6InN1cGFiYXNlIiwiaWF0IjoxNzg3OTA4NjQyLCJleHAiOjE5NDU1ODg2NDJ9.uE20X1ueXZlul4F1fRfV5wXFVlGd8QKBFUHMIo1XD4M';
  static const int backendActivationCanonicalOrganizationId = 25;
  static const String backendActivationCanonicalProfileSha256 = '8a4cecc2be882a394af56441cc0651103784de62f1bb782fe0d11d372aea8f75';
  static const String clientSyncTenantId = 'festappticketsglobal';
  static const String appName = 'Festapp Tickets';
  static const String informationSectionLabel = 'information';
  static String get mapTitle => CommonStrings.map;
  static const bool showPWAInstallOption = true;
  static const bool isOwnProgramSupportedWithoutSignIn = true;
  static const bool isOwnProgramSupported = true;
  static const bool isNotificationsSupported = true;
  static const bool isWebNotificationsSupported = true;
  static const String oneSignalAppId = '';
  static const String oneSignalWebAppId = '';
  static const String pushAppGeneration = 'festappticketsglobal_v1';
  static const String effectivePushAppGeneration = String.fromEnvironment(
    'FESTAPP_PUSH_APP_GENERATION',
    defaultValue: pushAppGeneration,
  );
  static const String logoAsset = 'assets/icons/festappticketsglobal.svg';
  static const String darkLogoAsset = 'assets/icons/festappticketsglobal.dark.svg';
  static const String programLogoAsset = 'assets/icons/festappticketsglobal.svg';
  static const String loadingStyle = 'brand-outline';
  static const String defaultAdministrationRoute = NavigationPaths.admin;

  static int organization = 25;
  //setup occasion id to force occasion
  static const String? forceOccasionLink = null;
  static const bool isPublicNotificationSendingDisabled = false;
  static const bool isAllUnit = false;
  static const bool isAppSupported = bool.fromEnvironment('FESTAPP_APP_SUPPORTED', defaultValue: false);
  static const bool isWebclientSupported = true;
  static const bool webmailEnabled = false;
  static const String webmailOrigin = '';
  static const bool isContractFeatureEnabled = false;
  static const bool showBankSupportRole = false;

  static const bool platformUpdatesEnabled = false;
  static const String configuredWebLink = "https://tickets.festapp.net";
  static const bool independentWeb = bool.fromEnvironment('FESTAPP_SELF_HOSTED');
  static String get webLink => independentWeb ? Uri.base.origin : configuredWebLink;
  static const String privacyUrl = "https://tickets.festapp.net/privacy/";
  static const String privacyChoicesUrl = "https://tickets.festapp.net/privacy/choices/";
  static const String termsUrl = "https://tickets.festapp.net/terms/";
  static const String supportUrl = "https://tickets.festapp.net/support/";
  static const String deleteAccountUrl = "https://tickets.festapp.net/delete-account/";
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
