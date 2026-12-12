import '../../payments.dart';

abstract final class FormMetadata {
  static const String fieldTypeName = "name";
  static const String fieldTypeSurname = "surname";
  static const String fieldTypeCity = "city";
  static const String fieldTypeEmail = "email";
  static const String fieldTypePhone = "phone";
  static const String fieldTypeSex = "sex";
  static const String fieldTypeBirthYear = "birth_year";
  static const String fieldTypeNote = "note";
  static const String fieldTypeSpot = "spot";
  static const String fieldTypeText = "text";
  static const String fieldTypeSelectOne = "select_one";
  static const String fieldTypeSelectMany = "select_many";
  static const String fieldTypeProductType = "product_type";
  static const String fieldTypeBirthDate = "birth_date";
  static const String fieldTypeIdDocument = "id_document";
  static const String fieldTypeAddress = "address";
  static const String fieldTypeNationality = "nationality";
  static const String isGroupFeatureField = "is_group_feature";

  static const String fieldTypeContribution = "contribution";
  static const String fieldTypeTicket = "ticket";

  static const String optionDelimiter = " | ";

  static const String metaMaxTickets = "max_tickets";
  static const String metaSelectionType = "selection_type";
  static const String metaSelectionTypeMany = "select_many";
  static const String metaSelectionTypeOne = "select_one";
  static const String maxTickets = "max_tickets";

  static const String metaOptions = "options";
  static const String metaFields = "fields";
  static const String metaType = "type";
  static const String metaLabel = "label";
  static const String metaOptionsType = "optionsType";
  static const String metaSecret = "secret";
  static const String metaForm = "form";
  static const String metaEmpty = "---";
  static const String metaProducts = "products";
  static const String metaShowPaymentQrInEmail = 'show_payment_qr_in_email';
  static bool showPaymentQrInEmail(Map? data) =>
      data?[metaShowPaymentQrInEmail] != false;
  static const String metaNewsletter = 'newsletter';
  static bool isNewsletterPrivacyUrl(String? value) =>
      value != null &&
      value.length <= 2048 &&
      RegExp(
        r'^https://[A-Za-z0-9][A-Za-z0-9.-]*(?::[0-9]+)?(?:[/?#][^\s\x00-\x1f\x7f]*)?$',
      ).hasMatch(value) &&
      Uri.tryParse(value)?.hasAuthority == true;

  static String? newsletterPrivacyUrl(Map? data) {
    final newsletter = data?[metaNewsletter];
    final url = newsletter is Map ? newsletter['privacy_url'] : null;
    return newsletter is Map &&
            newsletter['enabled'] == true &&
            url is String &&
            isNewsletterPrivacyUrl(url)
        ? url
        : null;
  }

  static const String metaCommunicationTone = "communication_tone";
  static const String metaReplyTo = "reply_to";
  static const String metaDefaultValue = "default_value";

  /// Wire projection only. SQL owns merge, validation and lifecycle flags.
  /// Missing known settings become explicit resets; unrelated metadata is never
  /// sent back by current editors. Null section resets preserve server-only keys.
  static const authoringSettings = <String, List<String>?>{
    'is_reminder_enabled': null,
    'reminder_interval_seconds': null,
    'communication_tone': null,
    metaShowPaymentQrInEmail: null,
    'variable_symbol': ['type', 'starting_number'],
    'payment_message': ['type'],
    'payments': [
      'bankEnabled',
      'providerConnections',
      'cashEnabled',
      'cashInstructions',
    ],
    'payment_deadline': ['mode'],
    'analytics': ['enabled', 'purchase_timing'],
    'waitlist': ['show_count'],
    metaNewsletter: ['enabled', 'privacy_url'],
    'design': [
      'embed_inherit_style',
      'is_card_design',
      'primary_color',
      'secondary_color',
      'background_mode',
      'theme_mode',
      'font_family',
      'countdown_style',
      'presale_header',
    ],
    'sale_opening_notifications': ['enabled', 'collection_paused'],
    'schedule': [
      'start_time',
      'end_time',
      'enable_countdown',
      'countdown_title',
    ],
  };

  static Map<String, dynamic> authoringSettingsSnapshot(
    Map<String, dynamic>? data,
  ) {
    final result = <String, dynamic>{};
    for (final entry in authoringSettings.entries) {
      if ((entry.key == metaShowPaymentQrInEmail ||
              entry.key == metaNewsletter) &&
          data?.containsKey(entry.key) != true) {
        continue;
      }
      final value = entry.key == 'payments'
          ? FormPaymentConfiguration.fromJson(
              data?['payments'] as Map?,
            ).toJson()
          : data?[entry.key];
      if (entry.value == null || value == null) {
        result[entry.key] = value;
      } else {
        result[entry.key] = {
          for (final key in entry.value!) key: (value as Map)[key],
        };
      }
    }
    return result;
  }

  static const List<String> nonEditableFields = [
    fieldTypeContribution,
    fieldTypeSex,
    fieldTypeBirthYear,
    fieldTypeBirthDate,
    fieldTypeIdDocument,
    fieldTypeSelectMany,
    fieldTypeNote,
    fieldTypeSpot,
    fieldTypeProductType,
    fieldTypeTicket,
  ];

  static const List<String> personalInfoFields = [
    fieldTypeName,
    fieldTypeSurname,
    fieldTypeCity,
    fieldTypeAddress,
    fieldTypeEmail,
    fieldTypePhone,
    fieldTypeSex,
    fieldTypeBirthYear,
    fieldTypeBirthDate,
    fieldTypeIdDocument,
    fieldTypeNationality,
  ];

  static bool isAlwaysRequired(String? type) {
    return const [fieldTypeEmail, fieldTypeTicket].contains(type);
  }
}
