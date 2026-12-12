import '../../widgets_view/email_suffix_confirmation.dart';
import 'package:fstapp/components/forms/reservation_capability_store.dart';
import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/blueprint/blueprint_seat.dart';
import 'package:festapp_core/eshop.dart';
import 'package:festapp_core/payments.dart';
import 'field_holder.dart';
import 'id_document_field_holder.dart';
import 'birth_date_field_holder.dart';
import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/_shared/person_fields_strings.dart';

import 'ticket_holder.dart';

class FormHolderController {
  final bool demoSimulation;
  String? secret;
  DateTime? reservationExpiresAt;
  bool reservationPending = false;
  ReservationCapabilityStore? capabilityStore;
  ReservationCapability? capability;
  Future<void> rememberReservation() async {
    if (demoSimulation || secret == null) return;
    capability = await capabilityStore?.remember(secret!, reservationExpiresAt);
  }

  Future<void> updateReservationSession(
      String nextSecret, DateTime? expiresAt) async {
    secret = nextSecret;
    reservationExpiresAt = expiresAt;
    if (expiresAt == null) {
      await capabilityStore?.clear(capability);
      capability = null;
    } else {
      await rememberReservation();
    }
  }

  final int? blueprintId;
  final GlobalKey<FormBuilderState> globalKey;
  final String? formKey;
  String? currencyCode;
  double itemsSubtotal = 0;

  // Keep the buyer's decision, including an explicit skip, across form pages.
  bool contributionEdited = false;
  bool _applyingContributionDefault = false;
  bool get applyingContributionDefault => _applyingContributionDefault;
  String? _lastContributionDefault;

  bool usesContributionDefault(FieldHolder field) {
    final settings = field.contributionSettings.forCurrency(currencyCode ?? 'CZK');
    // A currency with no preselection must also clear an untouched old default.
    return (settings.defaultLevel != null || _lastContributionDefault != null) &&
        !contributionEdited &&
        field.defaultValue == null &&
        globalKey.currentState?.fields[field.id.toString()]?.value ==
            _lastContributionDefault;
  }

  // Submission omits empty answers. Keep an explicit skip on refresh and
  // reprice an untouched default using the refreshed order instead.
  String? contributionForRefresh(FieldHolder field) {
    if (usesContributionDefault(field)) return null;
    final value = globalKey.currentState?.fields[field.id.toString()]?.value;
    return value?.toString() ??
        (contributionEdited ? '' : field.defaultValue?.toString());
  }

  bool syncContributionDefault(FieldHolder field, ContributionOptions options) {
    final input = globalKey.currentState?.fields[field.id.toString()];
    if (input == null || !usesContributionDefault(field)) return false;
    final minor = options.defaultAmountMinor;
    final next = minor == 0
        ? null
        : minor % 100 == 0 ? '${minor ~/ 100}' : '${minor / 100}';
    if (input.value == next) return false;
    _applyingContributionDefault = true;
    try {
      _lastContributionDefault = next;
      input.didChange(next);
    } finally {
      _applyingContributionDefault = false;
    }
    return true;
  }

  void Function()? updateTotalPrice;
  Future<List<BlueprintSeat>?> Function(List<BlueprintSeat>)?
      showSeatReservation;
  void Function(List<BlueprintSeat>?)? onCloseSeatReservation;

  FormHolderController({
    this.demoSimulation = false,
    this.secret,
    this.blueprintId,
    required this.globalKey,
    this.formKey,
    this.updateTotalPrice,
    this.showSeatReservation,
    this.onCloseSeatReservation,
  });
}

class FormHolder {
  static const String metaFields = "fields";

  FormHolderController? controller;
  final emailSuffixConfirmations = EmailSuffixSession();
  final List<FieldHolder> fields;
  final List<FormPageDefinition> pages;
  final Map<int, String> fieldPages;
  final String? formRevision;
  final pageHeadings = <String, GlobalKey>{};
  int activePage = 0;
  VoidCallback? continuePage;
  bool get hasNextPage => activePage + 1 < pages.length;
  List<FieldHolder> fieldsOnPage(int index) =>
      fields.where((field) => fieldPages[field.id] == pages[index].id).toList();
  int pageOf(int id) => pages.indexWhere((page) => page.id == fieldPages[id]);

  void restorePage(FormHolder previous) {
    if (previous.pages.isEmpty) return;
    final id = previous.pages[previous.activePage].id;
    final index = pages.indexWhere((page) => page.id == id);
    if (index >= 0) activePage = index;
  }

  final bool isCardDesign;
  final List<String> phonePrefixes;
  final String? communicationTone;
  String? paymentType;
  String? paymentMethod;
  int? paymentAmountMinor;
  String? paymentCurrency;
  String? paymentConnectionId;

  /// Checkout fields every native order submits, including waitlist offer
  /// acceptance and free orders. Like the web checkout, the client declares
  /// that it renders cash reservations and orders without a payment deadline;
  /// the server refuses those instructions to clients that do not.
  ///
  /// The method confirmed in the preview is submitted too, also a single one
  /// shown without a choice: the server never guesses among several offered
  /// methods. Free orders confirm no method and submit none. Hosted checkout
  /// supports only full payment and overrides a preview deposit choice.
  Map<String, dynamic> orderSubmissionFields(String surface) {
    final method = paymentMethod;
    final fields = <String, dynamic>{
      if (paymentType != null) 'payment_type': paymentType,
      if (method != null) 'payment_method': method,
      'client_capabilities': [
        'cash_reservations',
        'no_payment_deadline',
        'form_pages_v1',
        'product_buyer_fields_v1',
        'contribution_v1',
        'contribution_settings_v1',
        'contribution_currency_settings_v1',
      ],
      if (formRevision != null) 'form_revision': formRevision,
    };
    final hosted = paymentConnectors.getHosted(method);
    if (hosted != null) {
      fields['payment_type'] = 'full';
      fields['expected_payment_amount_minor'] = paymentAmountMinor;
      fields['expected_payment_currency'] = paymentCurrency;
      fields[hosted.orderConnectionField] = paymentConnectionId;
      fields['payment_surface'] = surface;
    }
    return fields;
  }

  TicketHolder? getTicket() =>
      fields.firstWhereOrNull((f) => f is TicketHolder) as TicketHolder?;

  FormHolder({
    required this.fields,
    required this.isCardDesign,
    this.phonePrefixes = const [],
    this.communicationTone,
    this.pages = const [],
    this.fieldPages = const {},
    this.formRevision,
  }) {
    for (final page in pages) {
      pageHeadings[page.id] = GlobalKey();
    }
  }

  factory FormHolder.fromDefinition(FormDefinition formModel) {
    // Extract and sort ticket child fields.
    final ticketChildFields =
        formModel.relatedFields
            .where(
              (f) =>
                  f.isTicketField == true &&
                  (!formModel.isWaitlist ||
                      (f.type != FormMetadata.fieldTypeProductType &&
                          f.type != FormMetadata.fieldTypeSpot &&
                          f.productTypeId == null &&
                          (f.data is! Map ||
                              f.data["product_dependent"] != true))) &&
                  !(f.type == FormMetadata.fieldTypeSpot &&
                      f.isHidden == true) &&
                  !(f.type == FormMetadata.fieldTypeProductType &&
                      f.productType?.type == ProductModel.spotType &&
                      formModel.usesSeatSelection),
            )
            .toList()
          ..sort((a, b) => (a.order ?? 0).compareTo(b.order ?? 0));

    // Process non-ticket fields.
    final otherFields = formModel.relatedFields
        .where(
          (f) =>
              f.isTicketField != true &&
              !(f.type == FormMetadata.fieldTypeContribution &&
                  (f.isHidden == true || formModel.isWaitlist)) &&
              (!formModel.isWaitlist ||
                  (f.type != FormMetadata.fieldTypeProductType &&
                      f.type != FormMetadata.fieldTypeSpot &&
                      f.productTypeId == null &&
                      (f.data is! Map ||
                          f.data["product_dependent"] != true))) &&
              !(f.type == FormMetadata.fieldTypeProductType &&
                  f.productType?.type == ProductModel.spotType &&
                  formModel.usesSeatSelection),
        )
        .map((f) => createFieldHolder(f))
        .toList();

    // Find the ticket field, if any.
    TicketHolder? ticket = otherFields.firstWhereOrNull(
        (f) => f.fieldType == FormMetadata.fieldTypeTicket) as TicketHolder?;
    if (ticket != null) {
      ticket.fields.addAll(ticketChildFields.map((f) => createFieldHolder(f)));
      ticket.offeredProductFields = List.unmodifiable(formModel.isWaitlist
          ? <OptionsFieldProductHolder>[]
          : formModel.relatedFields
              .where((field) =>
                  field.isTicketField == true &&
                  field.type == FormMetadata.fieldTypeProductType &&
                  field.isHidden != true &&
                  field.productType != null)
              .map(createFieldHolder)
              .whereType<OptionsFieldProductHolder>());

      if (formModel.registrationMode == 'regular' &&
          formModel.capacity?.remainingPublic != null) {
        ticket.maxTickets = ticket.maxTickets.clamp(
          0,
          formModel.capacity!.remainingPublic!,
        );
      }
    }
    final fieldPages = {
      for (final field in formModel.relatedFields)
        if (field.id != null && field.pageId != null) field.id!: field.pageId!,
    };
    return FormHolder(
      fields: otherFields,
      formRevision: formModel.formRevision,
      fieldPages: fieldPages,
      pages: formModel.pages
          .where(
            (page) =>
                otherFields.any((field) => fieldPages[field.id] == page.id),
          )
          .toList(),
      isCardDesign: formModel.isCardDesign,
      phonePrefixes:
          formModel.data != null && formModel.data!['phone_prefixes'] != null
          ? List<String>.from(formModel.data!['phone_prefixes'])
          : [],
      communicationTone: formModel.communicationTone,
    );
  }

  /// Creates a [FieldHolder] instance based on the provided [FormFieldDefinition].
  static FieldHolder createFieldHolder(FormFieldDefinition ffm) {
    final fieldType = ffm.type;
    if (fieldType == FormMetadata.fieldTypeTicket) {
      return TicketHolder(
        id: ffm.id!,
        fieldType: ffm.type!,
        maxTickets:
            ffm.data != null ? ffm.data[FormMetadata.metaMaxTickets] ?? 1 : 1,
        showDepositDescription: ffm.data != null
            ? ffm.data[TicketHolder.metaShowDepositDescription] ?? true
            : true,
        fields: [],
        isRequired: true,
      );
    } else if (fieldType == FormMetadata.fieldTypeSelectOne ||
        fieldType == FormMetadata.fieldTypeSelectMany) {
      // Safely extract the options list from ffm.data.
      final rawOptions =
          ffm.data is Map ? (ffm.data as Map)[FormMetadata.metaOptions] : null;
      final optionsData = rawOptions is List ? rawOptions : const [];

      // Convert each option to a FormOptionDefinition.
      List<FormOptionDefinition> formOptions =
          optionsData.mapIndexed((index, o) {
        String value = '';
        if (o is Map<String, dynamic> &&
            o.containsKey(FormOptionDefinition.metaValue)) {
          value = o[FormOptionDefinition.metaValue]?.toString() ?? '';
        }
        String description = '';
        if (o is Map<String, dynamic> &&
            o.containsKey(FormOptionDefinition.metaDescription)) {
          description =
              o[FormOptionDefinition.metaDescription]?.toString() ?? '';
        }
        return FormOptionDefinition(index.toString(), value,
            description: description);
      }).toList();

      return OptionsFieldHolder(
          id: ffm.id!,
          fieldType: ffm.type!,
          isRequired: ffm.isRequired ?? false,
          options: formOptions,
          value: ffm.data is Map
              ? (ffm.data as Map)[FormMetadata.metaDefaultValue]
              : null,
          title: ffm.title ?? "",
          description: ffm.description);
    } else if (fieldType == FormMetadata.fieldTypeProductType) {
      final selType = ffm.data?[FormMetadata.metaSelectionType]?.toString();
      final prodSelectionType =
          (selType != null && selType == FormMetadata.metaSelectionTypeMany)
              ? OptionsFieldProductSelectionType.selectMany
              : OptionsFieldProductSelectionType.selectOne;
      return OptionsFieldProductHolder(
          id: ffm.id!,
          fieldType: ffm.type!,
          selectionType: prodSelectionType,
          isRequired: ffm.isRequired ?? false,
          value: ffm.data is Map
              ? (ffm.data as Map)[FormMetadata.metaDefaultValue]
              : null,
          productOptions: ffm.productType!.products!
              .map((p) => FormOptionProductModel(
                    p.id.toString(),
                    p.title!,
                    price: p.price ?? 0,
                    currencyCode: p.currencyCode,
                    maximum: p.maximum,
                    orderedCount: p.orderedCount,
                    isDynamicallyAvailable: p.isDynamicallyAvailable,
                    data: p.data,
                    buyerFields: p.buyerFields ?? const [],
                    maxPerParticipant: p.maxPerParticipant ?? 1,
                    type: FormMetadata.fieldTypeProductType,
                    description: p.description,
                  ))
              .toList(),
          title: ffm.title ?? ffm.productType!.title ?? "",
          description: ffm.productType!.description);
    } else if (fieldType == FormMetadata.fieldTypeBirthDate) {
      // Use constants from BirthDateFieldHolder instead of hardcoded strings.
      return BirthDateFieldHolder(
        id: ffm.id!,
        fieldType: ffm.type!,
        isRequired: ffm.isRequired ?? false,
        defaultValue: ffm.data?['value'],
        title: ffm.title,
        description: ffm.description,
        maxYear: ffm.data?[BirthDateFieldHolder.metaMaxYear],
        minYear: ffm.data?[BirthDateFieldHolder.metaMinYear],
        isHard: ffm.data?[BirthDateFieldHolder.metaIsHard] ?? false,
        message: ffm.data?[BirthDateFieldHolder.metaMessage] ?? '',
      );
    } else if (fieldType == FormMetadata.fieldTypeIdDocument) {
      return IdDocumentFieldHolder(
        id: ffm.id!,
        fieldType: ffm.type!,
        isRequired: ffm.isRequired ?? false,
        title: ffm.title,
        description: ffm.description,
        showExpiryDate:
            ffm.data?[IdDocumentFieldHolder.metaShowExpiryDate] ?? false,
        expiryDateLabel:
            ffm.data?[IdDocumentFieldHolder.metaExpiryDateLabel]?.toString() ??
                PersonFieldsStrings.expiryDate,
      );
    } else {
      return FieldHolder(
        contributionSettings: fieldType == FormMetadata.fieldTypeContribution
            ? ContributionSettings.fromData(ffm.data)
            : ContributionSettings.defaults,
        isHidden: ffm.isHidden == true,
        id: ffm.id!,
        fieldType: ffm.type!,
        isRequired: ffm.isRequired ?? false,
        title: ffm.title,
        description: ffm.description,
      );
    }
  }

  Map<String, dynamic> toJson() {
    return {
      metaFields: fields.map((e) => e.toJson()).toList(),
    };
  }

  @override
  String toString() => 'FormHolder(fields: $fields)';
}
