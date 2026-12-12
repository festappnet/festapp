import 'package:fstapp/components/blueprint/blueprint_layout_contract.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:festapp_core/forms.dart';
import 'package:collection/collection.dart';
import 'package:fstapp/components/forms/models/form_field_draft.dart';
import 'package:fstapp/components/forms/form_commands.dart';
import 'package:fstapp/components/forms/supabase_form_commands.dart';
import 'package:fstapp/components/blueprint/blueprint_model.dart';
import 'package:festapp_core/eshop.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';

// Bundle class to hold all related data for editing a form
class FormEditBundle {
  final FormEditorDraft form;
  final List<ProductTypeModel> productTypes;
  final List<ProductModel> products;
  final List<BankAccountModel> availableBankAccounts;

  FormEditBundle({
    required this.form,
    required this.productTypes,
    required this.products,
    required this.availableBankAccounts,
  });
  factory FormEditBundle.fromData(
    Map<String, dynamic> data, {
    List<BankAccountModel>? banks,
  }) {
    // 1. Parse all individual JSON lists into Dart models.
    final form = FormEditorDraft.fromJson({
      ...Map<String, dynamic>.from(data['form']),
      'pages': data['pages'],
    });
    form.paymentMethodPolicy = data['payment_method_policy'] is Map
        ? Map<String, dynamic>.from(data['payment_method_policy'])
        : null;
    final formFields = (data['form_fields'] as List)
        .map((e) => FormFieldDraft.fromJson(e))
        .toList();
    final productTypes = (data['product_types'] as List)
        .map((e) => ProductTypeModel.fromJson(e))
        .toList();
    final products = (data['products'] as List)
        .map((e) => ProductModel.fromJson(e))
        .toList();
    final availableBankAccounts =
        banks ??
        (data['available_bank_accounts'] as List)
            .map((e) => BankAccountModel.fromJson(e))
            .toList();

    // 2. Interconnect the parsed models.
    // Create maps for efficient lookups.
    final catalog = ProductCatalog(products: products, types: productTypes);
    final productTypeMap = {for (final type in catalog.types) type.id: type};

    // Link product type data to the relevant form fields.
    for (var field in formFields) {
      if (field.definition.productTypeId != null) {
        field.definition = field.definition.copyWith(
          productType: productTypeMap[field.definition.productTypeId],
        );
      }
    }

    // Assign the fully populated fields list to the form.
    form.relatedFields = formFields;
    form.captureProductCatalog(catalog.types);

    // Find and assign the selected bank account model to the form.
    form.availableBankAccounts = availableBankAccounts;
    if (availableBankAccounts.isNotEmpty) {
      if (form.definition.bankAccountId != null) {
        form.bankAccount = availableBankAccounts.firstWhereOrNull(
          (ba) => ba.id == form.definition.bankAccountId,
        );
      }
    }

    form.acceptSaveBaseline();

    // 3. Create and return the final bundle.
    return FormEditBundle(
      form: form,
      productTypes: catalog.types,
      products: products,
      availableBankAccounts: availableBankAccounts,
    );
  }

  factory FormEditBundle.fromSave(
    FormEditorDraft original,
    Map<String, dynamic> response,
  ) {
    final state = Map<String, dynamic>.from(response['authoring'] as Map);
    final bundle = FormEditBundle.fromData({
      'form': {
        ...Map<String, dynamic>.from(state['form']),
        'key': original.definition.key,
        'link': response['link'],
      },
      'form_fields': state['fields'],
      'pages': state['pages'],
      'product_types': state['productTypes'],
      'products': state['products'],
      'available_bank_accounts': const [],
    }, banks: original.availableBankAccounts ?? const []);
    bundle.form.occasionModel = original.occasionModel;
    final previous = original.toEditedJson();
    Map<String, dynamic> versions(
      String before,
      String alive,
      String related,
    ) => {
      for (final entry in (previous[before] as Map).entries)
        if ((response[alive] as Map).containsKey(entry.key))
          entry.key as String: entry.value,
      ...Map<String, dynamic>.from(state[related]),
    };
    // A receipt advances only acknowledged products. Cached unrelated choices
    // keep their original versions, so a later edit cannot silently rebase them.
    bundle.form.acceptProductVersions({
      'product_versions': versions(
        'expected_product_versions',
        'product_versions',
        'productVersions',
      ),
      'product_type_versions': versions(
        'expected_product_type_versions',
        'product_type_versions',
        'productTypeVersions',
      ),
    });
    return bundle;
  }

  FormEditBundle afterSave(FormEditorDraft saved) {
    final versions = saved.toEditedJson();
    final types = {
      for (final type in productTypes)
        if ((versions['expected_product_type_versions'] as Map).containsKey(
          type.id.toString(),
        ))
          type.id: type,
      for (final field in saved.relatedFields)
        if (field.definition.productType != null)
          field.definition.productType!.id: field.definition.productType!,
    };
    final rows = {
      for (final product in products)
        if ((versions['expected_product_versions'] as Map).containsKey(
          product.id.toString(),
        ))
          product.id: product,
      for (final type in types.values)
        if (saved.relatedFields.any(
          (field) => field.definition.productTypeId == type.id,
        ))
          for (final product in type.products ?? const <ProductModel>[])
            product.id: product,
    };
    return FormEditBundle(
      form: saved,
      productTypes: types.values.toList(),
      products: rows.values.toList(),
      availableBankAccounts: availableBankAccounts,
    );
  }
}

class DbForms {
  static Future<BlueprintLayoutSaveResult> saveLayoutSnapshot(
    BlueprintLayoutSaveRequest request,
  ) async => BlueprintLayoutSaveResult.fromJson(
    await _commands.saveBlueprint(request.toJson()),
  );

  static FormCommands blueprintCommands() => _commands;

  static final _supabase = Supabase.instance.client;
  static FormCommands get _commands => SupabaseFormCommands(_supabase);

  static Future<List<FormBundle>> getAllFormsForOccasionOrUnit() async {
    final response = await _supabase.rpc('get_all_viewable_forms_for_copying');

    return List<FormBundle>.from(response.map((f) => FormBundle.fromJson(f)));
  }

  static Future<void> duplicateFormToOccasion({
    required int sourceFormId,
    required String targetOccasionLink,
    required String locale,
  }) async {
    await _commands.duplicate(
      sourceFormId: sourceFormId,
      targetOccasionLink: targetOccasionLink,
      locale: locale,
    );
  }

  static Future<List<FormBundle>> getAllFormsByOccasionLink(
    String occasionLink, {
    String? formLink,
  }) async {
    final response = await _supabase.rpc(
      'get_forms_by_link',
      params: {'occasion_link': occasionLink, 'form_link': ?formLink},
    );

    return List<FormBundle>.from(response.map((f) => FormBundle.fromJson(f)));
  }

  static Future<List<FormDefinition>> getPaymentTimingForms(
    int occasionId,
    String occasionLink,
  ) async {
    final catalog = await getAllFormsByOccasionLink(occasionLink);
    final forms = catalog
        .map((entry) => entry.definition)
        .where(
          (form) =>
              form.occasionId == occasionId && form.link?.isNotEmpty == true,
        );
    final result = <FormDefinition>[];
    for (final batch in forms.slices(4)) {
      final definitions = await Future.wait(
        batch.map((form) async {
          final mode = (form.data?['payment_deadline'] as Map?)?['mode'];
          if (mode == 'inherit' || mode == 'none') return form;
          // The catalog does not project the deadline column for custom and legacy forms.
          final detail = (await getFormForEdit(form.link!))?.form.definition;
          if (detail == null ||
              detail.id != form.id ||
              detail.occasionId != occasionId) {
            throw StateError('Form payment timing could not be loaded');
          }
          return detail;
        }),
      );
      result.addAll(definitions);
    }
    return result;
  }

  static Future<({List<FormBundle> forms, String canonical})> getFormsForRoute(
    String occasionLink,
    String formLink,
  ) async {
    final rows = await _supabase.rpc(
      'get_forms_by_link',
      params: {'occasion_link': occasionLink, 'form_link': formLink},
    ) as List;
    final resolved = rows.where((row) => row['requested_link'] == formLink);
    return (
      forms: rows
          .map((row) => FormBundle.fromJson(Map<String, dynamic>.from(row)))
          .toList(),
      canonical: resolved.isEmpty ? formLink : resolved.first['link'] as String,
    );
  }

  static Future<void> createNewForm({
    required String title,
    required String link,
    required String occasionLink,
  }) async {
    await _commands.create(
      title: title,
      link: link,
      occasionLink: occasionLink,
    );
  }

  static Future<FormEditorDraft> updateForm(
    FormEditorDraft form, {
    bool paymentSelectionChanged = false,
  }) async {
    final commands = _commands;
    final editorId = _supabase.auth.currentUser?.id;
    final patch = form.savePatch(
      replacePaymentSelection: paymentSelectionChanged,
    );
    Map<String, dynamic> response;
    try {
      response = await commands.save(patch.request(form.aggregateVersion));
    } on FormSaveConflict catch (conflict) {
      final link = patch.originalLink;
      if (!conflict.isFormRevision || link == null) rethrow;
      final latest = (await getFormForEdit(link))?.form;
      if (_supabase.auth.currentUser?.id != editorId) {
        throw StateError('COMMAND_PRINCIPAL_CHANGED');
      }
      if (latest == null ||
          latest.aggregateVersion <= form.aggregateVersion ||
          !latest.accepts(patch)) {
        rethrow;
      }
      response = await commands.save(patch.request(latest.aggregateVersion));
    }
    final saved = FormEditBundle.fromSave(form, response).form;
    saved.paymentMethodPolicy = form.paymentMethodPolicy;
    // The receipt owns the saved form. This read refreshes live policy only.
    try {
      final current = await getFormForEdit(saved.definition.link!);
      if (current != null &&
          current.form.definition.id == saved.definition.id) {
        saved.paymentMethodPolicy = current.form.paymentMethodPolicy;
        saved.definition = saved.definition.copyWith(
          measurementStatus: current.form.definition.measurementStatus,
        );
      }
    } catch (error) {
      AppLogger.error('Could not refresh form policy after save: $error');
    }
    saved.acceptSaveBaseline();
    return saved;
  }

  static Future<void> deleteForm(
    int formId, {
    required int expectedVersion,
  }) async {
    await _commands.delete(formId, expectedVersion: expectedVersion);
  }

  static Future<FormBundle?> getFormFromLink(String link) async {
    final response = await _supabase.rpc(
      'get_form_by_link',
      params: {
        'input_data': {
          'form_link': link,
          'client_capabilities': [
            'cash_reservations',
            'no_payment_deadline',
            'form_pages_v1',
            'product_buyer_fields_v1',
            'contribution_v1',
            'contribution_settings_v1',
            'contribution_currency_settings_v1',
          ],
        },
      },
    );

    if (response["code"] == 200 || response["code"] == 400 || response["code"] == 426) {
      var form = FormBundle.fromJson(response["data"]);
      return form;
    }
    return null;
  }

  static Future<Map<String, dynamic>> getPaymentTemplateAudit(
    int formId,
  ) async => Map<String, dynamic>.from(
    await _supabase.rpc(
      'get_payment_template_audit',
      params: {'p_form': formId},
    ),
  );
  static Future<void> reviewPaymentTemplates(
    int formId,
    String revision,
  ) async {
    await _supabase.rpc(
      'review_payment_templates',
      params: {'p_form': formId, 'p_revision': revision},
    );
  }

  static Future<FormEditBundle?> getFormForEdit(String link) async {
    final response = await _supabase.rpc(
      'get_form_for_edit',
      params: {'form_link': link},
    );

    if (response["code"] != 200) {
      // You can add more robust error handling here, e.g., logging or showing a toast.

      return null;
    }

    final data = response["data"];

    return FormEditBundle.fromData(Map<String, dynamic>.from(data));
  }

  static Future<BlueprintModel?> getBlueprint(
    String mySecret,
    String formKey,
    int blueprintId,
  ) async {
    final response = await _supabase.rpc(
      'get_blueprint',
      params: {
        'my_secret': mySecret,
        'form_key': formKey,
        'blueprint_id': blueprintId,
      },
    );

    if (response["code"] != 200) {
      return null;
    }

    var b = BlueprintModel.fromJson(response["data"]);
    b.assignAllSpotsWithBlueprint();
    return b;
  }

  static Future<BlueprintModel?> getBlueprintForEdit(
    String occasionLink, {
    int? blueprintId,
  }) async {
    final response = await _supabase.rpc(
      'get_blueprint_for_edit',
      params: {
        'occasion_link': occasionLink,
        if (blueprintId != null) 'p_blueprint_id': blueprintId,
      },
    );

    if (response["code"] != 200) {
      return null;
    }

    var b = BlueprintModel.fromJson(response["data"]);
    b.assignAllSpotsWithBlueprint();
    return b;
  }

  static Future<List<FormFieldDefinition>> getAllFormFields(
    String formLink,
  ) async {
    final response = await _supabase.rpc(
      'get_all_form_fields',
      params: {'form_link': formLink},
    );

    return List<FormFieldDefinition>.from(
      (response as List).map((x) => FormFieldDefinition.fromJson(x)),
    );
  }
}
