import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:festapp_core/eshop.dart';

import '../form_save_patch.dart';

import 'package:uuid/uuid.dart';

import 'form_field_draft.dart';
import 'form_bundle.dart';

/// Owned by one editor/session. Child drafts are detached from definition;
/// freeze is the sole boundary that assembles a complete immutable definition.
class FormEditorDraft {
  FormDefinition definition;
  bool customerPolicyDirty = false;
  Map<String, dynamic>? paymentMethodPolicy;
  int aggregateVersion;
  Map<String, dynamic>? _saveBaseline;

  void acceptSaveBaseline() {
    _saveBaseline = FormSavePatch.snapshot({
      ...toEditedJson(),
      'bank_account': definition.bankAccountId,
    });
  }

  bool accepts(FormSavePatch patch) {
    final baseline = _saveBaseline;
    return baseline != null && patch.canApplyTo(baseline);
  }

  bool get hasHeaderEdit =>
      _saveBaseline == null || definition.header != _saveBaseline!['header'];
  bool get hasClosedHeaderEdit =>
      _saveBaseline == null ||
      definition.headerOff != _saveBaseline!['header_off'];
  bool get hasCountdownTitleEdit =>
      _saveBaseline == null ||
      definition.countdownTitle !=
          _saveBaseline!['settings']['schedule']?[FormDefinition
              .metaCountdownTitle];

  bool get hasStructuralEdits {
    final baseline = _saveBaseline;
    return baseline == null ||
        FormSavePatch.structureChanged(baseline, toEditedJson());
  }

  FormSavePatch savePatch({required bool replacePaymentSelection}) {
    final baseline = _saveBaseline;
    if (baseline == null) throw StateError('Form editor snapshot required');
    return FormSavePatch(
      baseline,
      toEditedJson(),
      replacePaymentSelection: replacePaymentSelection,
    );
  }

  Map<String, int> _productVersions = {};
  Map<String, int> _productTypeVersions = {};
  void _captureProductVersions() => captureProductCatalog(
    relatedFields
        .map((field) => field.definition.productType)
        .whereType<ProductTypeModel>(),
  );
  void captureProductCatalog(Iterable<ProductTypeModel> types) {
    for (final type in types) {
      if (type.id != null) {
        _productTypeVersions.putIfAbsent(
          type.id.toString(),
          () => type.aggregateVersion,
        );
      }
      for (final product in type.products ?? const <ProductModel>[]) {
        if (product.id != null) {
          _productVersions.putIfAbsent(
            product.id.toString(),
            () => product.aggregateVersion,
          );
        }
      }
    }
  }

  void acceptProductVersions(Map<String, dynamic> saved) {
    _productVersions = (saved['product_versions'] as Map).map(
      (id, version) => MapEntry(id.toString(), (version as num).toInt()),
    );
    _productTypeVersions = (saved['product_type_versions'] as Map).map(
      (id, version) => MapEntry(id.toString(), (version as num).toInt()),
    );
  }

  OccasionModel? occasionModel;
  final DateTime? occasionEndTime;
  BankAccountModel? bankAccount;
  List<BankAccountModel>? availableBankAccounts;
  List<FormFieldDraft> relatedFields;
  final Set<int> deletedFieldIds = {};
  final Set<int> deletedProductIds = {};
  FormEditorDraft({
    this.aggregateVersion = 0,
    int? participantCapacity,
    bool waitlistEnabled = false,
    bool showRemainingCapacity = true,
    int? waitlistOfferDurationSeconds,
    FormCapacityModel? capacity,
    String? registrationMode,
    int? id,
    DateTime? createdAt,
    String? title,
    Map<String, dynamic>? data,
    String? key,
    int? occasionId,
    this.occasionModel,
    this.occasionEndTime,
    int? blueprint,
    String? type,
    this.bankAccount,
    int? bankAccountId,
    int? deadlineDurationSeconds,
    bool? isOpen,
    String? accountNumber,
    String? secret,
    String? header,
    String? headerOff,
    String? link,
    List<FormFieldDraft>? relatedFields,
    this.availableBankAccounts,
    FormStatsModel? stats,
    bool? isReminderEnabled,
    bool? canDelete,
  }) : definition = FormDefinition(
         participantCapacity: participantCapacity,
         waitlistEnabled: waitlistEnabled,
         showRemainingCapacity: showRemainingCapacity,
         waitlistOfferDurationSeconds: waitlistOfferDurationSeconds,
         capacity: capacity,
         registrationMode: registrationMode,
         id: id,
         createdAt: createdAt,
         title: title,
         data: data,
         key: key,
         occasionId: occasionId,
         blueprint: blueprint,
         type: type,
         bankAccountId: bankAccountId,
         deadlineDurationSeconds: deadlineDurationSeconds,
         isOpen: isOpen,
         accountNumber: accountNumber,
         secret: secret,
         header: header,
         headerOff: headerOff,
         link: link,
         stats: stats,
         isReminderEnabled: isReminderEnabled,
         canDelete: canDelete,
       ),
       relatedFields = List.of(relatedFields ?? const []) {
    _captureProductVersions();
  }

  FormEditorDraft.fromBundle(FormBundle bundle, {this.occasionEndTime})
    : aggregateVersion = bundle.aggregateVersion,
      definition = bundle.definition.copyWith(
        relatedFields: const <FormFieldDefinition>[],
      ),
      relatedFields = bundle.definition.relatedFields
          .map(FormFieldDraft.fromDefinition)
          .toList(),
      occasionModel = bundle.occasion,
      bankAccount = bundle.bankAccount,
      availableBankAccounts = bundle.availableBankAccounts == null
          ? null
          : List.of(bundle.availableBankAccounts!) {
    _captureProductVersions();
  }
  factory FormEditorDraft.fromJson(Map<String, dynamic> json) =>
      FormEditorDraft.fromBundle(
        FormBundle.fromJson(json),
        occasionEndTime: DateTime.tryParse(
          json['occasion_end_time'] as String? ?? '',
        ),
      );
  Iterable<FormFieldDraft> get rootFields =>
      relatedFields.where((field) => field.definition.isTicketField != true);

  /// Keep unassigned roots visible after the known pages until repaired.
  List<FormFieldDraft> get rootsInPageOrder {
    final pages = definition.pages;
    if (pages.isEmpty) return rootFields.toList();
    final pageOrders = {for (final page in pages) page.id: page.order};
    final indexed = rootFields.indexed.toList();
    indexed.sort((a, b) {
      final left = a.$2.definition;
      final right = b.$2.definition;
      final pageOrder = (pageOrders[left.pageId] ?? pages.length).compareTo(
        pageOrders[right.pageId] ?? pages.length,
      );
      if (pageOrder != 0) return pageOrder;
      final fieldOrder = (left.order ?? 0).compareTo(right.order ?? 0);
      return fieldOrder != 0 ? fieldOrder : a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
  }

  void _applyRootOrder(List<FormFieldDraft> roots) {
    final children = relatedFields.where(
      (f) => f.definition.isTicketField == true,
    );
    relatedFields = [...roots, ...children];
    for (final (order, field) in roots.indexed) {
      if (field.definition.order != order) {
        field.definition = field.definition.copyWith(order: order);
      }
    }
  }

  /// A missing anchor appends on the destination page. Draft object identity
  /// supports new fields before their first save assigns a database ID.
  void placePageField(
    FormFieldDraft field,
    String destination, {
    FormFieldDraft? before,
  }) {
    final pages = definition.pages;
    final pageOrders = {for (final page in pages) page.id: page.order};
    final destinationOrder = pageOrders[destination];
    if (destinationOrder == null || identical(field, before)) return;

    final roots = rootsInPageOrder;
    final oldIndex = roots.indexOf(field);
    if (oldIndex < 0) return;
    roots.removeAt(oldIndex);
    var index = roots.indexWhere(
      (f) =>
          (pageOrders[f.definition.pageId] ?? pages.length) > destinationOrder,
    );
    if (before != null) {
      if (before.definition.pageId != destination) return;
      index = roots.indexOf(before);
      if (index < 0) return;
    }
    if (index < 0) index = roots.length;
    if (field.definition.pageId == destination && oldIndex == index) return;
    roots.insert(index, field);
    moveField(field, destination);
    _applyRootOrder(roots);
  }

  Iterable<FormFieldDraft> get fieldsWithInvalidSelectionOptions =>
      relatedFields.where((field) => field.hasInvalidSelectionOptions);

  bool get validPages {
    final pages = definition.pages;
    final ids = pages.map((page) => page.id).toSet();
    return pages.isEmpty ||
        (pages.length >= 2 &&
            pages.every((page) => page.title.trim().isNotEmpty) &&
            rootFields.every((field) => ids.contains(field.definition.pageId)));
  }

  void _replacePages(List<FormPageDefinition> pages) {
    definition = definition.copyWith(
      pages: [
        for (final (order, page) in pages.indexed)
          FormPageDefinition(
            id: page.id,
            order: order,
            title: page.title,
            description: page.description,
          ),
      ],
    );
  }

  void addPage(String Function(int index) titleFor) {
    final pages = [...definition.pages];
    if (pages.length >= 30) return;
    if (pages.isEmpty) {
      final first = FormPageDefinition(
        id: const Uuid().v4(),
        order: 0,
        title: titleFor(0),
      );
      pages.add(first);
      for (final field in rootFields) {
        moveField(field, first.id);
      }
    }
    pages.add(
      FormPageDefinition(
        id: const Uuid().v4(),
        order: pages.length,
        title: titleFor(pages.length),
      ),
    );
    _replacePages(pages);
  }

  void editPage(String id, {String? title, String? description}) {
    _replacePages([
      for (final page in definition.pages)
        if (page.id == id)
          FormPageDefinition(
            id: id,
            order: page.order,
            title: title ?? page.title,
            description: description ?? page.description,
          )
        else
          page,
    ]);
  }

  void reorderPage(String id, int index) {
    final pages = [...definition.pages];
    final from = pages.indexWhere((page) => page.id == id);
    if (from < 0 || from == index || index < 0 || index >= pages.length) return;
    final page = pages.removeAt(from);
    pages.insert(index, page);
    _replacePages(pages);
    _applyRootOrder(rootsInPageOrder);
  }

  void moveField(FormFieldDraft field, String? destination) {
    if (field.definition.isTicketField != true) {
      field.definition = field.definition.copyWith(pageId: destination);
    }
  }

  void removePage(String id, String destination) {
    final pages = definition.pages;
    final remaining = pages.where((page) => page.id != id).toList();
    if (remaining.length == pages.length ||
        !remaining.any((page) => page.id == destination))
      return;
    final roots = rootsInPageOrder;
    if (remaining.length == 1) {
      for (final field in roots) {
        moveField(field, null);
      }
      _replacePages([]);
      _applyRootOrder(roots);
      return;
    }

    // Append the removed page's block after the destination's existing fields.
    final moved = roots.where((f) => f.definition.pageId == id).toList();
    final known = {for (final page in pages) page.id};
    final ordered = [
      for (final page in remaining) ...[
        ...roots.where((f) => f.definition.pageId == page.id),
        if (page.id == destination) ...moved,
      ],
      ...roots.where((f) => !known.contains(f.definition.pageId)),
    ];
    for (final field in moved) {
      moveField(field, destination);
    }
    _replacePages(remaining);
    _applyRootOrder(ordered);
  }

  bool get usesSeatSelection => FormDefinition.usesSeatSelectionIn(
    relatedFields.map((field) => field.definition),
  );
  FormDefinition freeze() => definition.copyWith(
    relatedFields: relatedFields.map((field) => field.freeze()).toList(),
  );
  FormBundle toBundle() => FormBundle(
    definition: freeze(),
    aggregateVersion: aggregateVersion,
    occasion: occasionModel,
    bankAccount: bankAccount,
    availableBankAccounts: availableBankAccounts,
  );
  Map<String, dynamic> toJson() =>
      freeze().copyWith(bankAccountId: bankAccount?.id).toJson();
  Map<String, dynamic> toEditedJson() {
    final result = toJson()
      ..remove('account_number')
      ..remove('secret')
      ..remove('payments');
    // A disabled bank service must not clear or reselect the stored recipient.
    // The server keeps that historical binding until an authorized repair.
    if (paymentMethodPolicy != null &&
        (paymentMethodPolicy!['methods'] as Map?)?['bank']?['policyEnabled'] !=
            true) {
      result.remove('bank_account');
    }
    result['settings'] = FormMetadata.authoringSettingsSnapshot(
      result.remove('data') as Map<String, dynamic>?,
    );
    if (customerPolicyDirty) {
      result['customer_self_service'] =
          definition.customerSelfService?['policy'] ?? <String, dynamic>{};
    }
    result['expected_aggregate_version'] = aggregateVersion;
    result['expected_product_versions'] = Map<String, int>.from(
      _productVersions,
    );
    result['expected_product_type_versions'] = Map<String, int>.from(
      _productTypeVersions,
    );
    result['form_fields'] = result.remove('fields');
    result['deleted_field_ids'] = (deletedFieldIds.toList()..sort());
    result['deleted_product_ids'] = (deletedProductIds.toList()..sort());
    return result;
  }

  String? deletionBlockedReasonFor(FormFieldDraft field) =>
      field.isPrimaryProductGroup ||
          (field.definition.type == 'ticket' &&
              relatedFields.any(
                (child) =>
                    child.definition.isTicketField == true &&
                    child.isPrimaryProductGroup,
              ))
      ? 'primary_product'
      : field.definition.deleteBlockedReason;

  bool canDeleteField(FormFieldDraft field) =>
      deletionBlockedReasonFor(field) != 'primary_product' &&
      field.definition.canDelete;

  void removeField(FormFieldDraft field) {
    if (deletionBlockedReasonFor(field) == 'primary_product') {
      throw StateError('FORM_DELETE_primary_product');
    }
    final removed = [
      field,
      if (field.definition.type == 'ticket')
        ...relatedFields.where((f) => f.definition.isTicketField == true),
    ];
    for (final item in removed) {
      if (item.definition.id != null) deletedFieldIds.add(item.definition.id!);
      relatedFields.remove(item);
    }
  }

  /// Returns a list of available supported currencies.
  List<String> getSupportedCurrencies() {
    if (bankAccount != null && bankAccount!.supportedCurrencies.isNotEmpty) {
      return bankAccount!.supportedCurrencies;
    } else if (availableBankAccounts != null) {
      final currencySet = <String>{};
      for (var account in availableBankAccounts!) {
        currencySet.addAll(account.supportedCurrencies);
      }
      return currencySet.toList();
    } else {
      return [];
    }
  }

  @override
  String toString() => definition.toString();
}
