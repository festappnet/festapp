import 'dart:convert';

import 'package:file_saver/file_saver.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../newsletter/newsletter_dialog.dart';
import '../../newsletter/newsletter_navigation.dart';
import '../../occasion_settings/occasion_feature_navigation.dart';
import '../form_payment_timing.dart';
import 'payment_timing_overview.dart';
import 'form_availability_status.dart';
import 'form_bank_account_picker.dart';
import 'form_settings_section.dart';
import '../../eshop/cancellation/cancellation_policy_settings.dart';
import 'customer_self_service_settings.dart';

import 'package:festapp_core/communication_tone.dart';
import 'package:fstapp/services/decimal_input.dart';
import 'package:fstapp/components/payments/payment_connection_api.dart';
import 'package:fstapp/components/payments/payment_editor_registry.dart';

import '../payment_method_strings.dart';

import 'package:fstapp/components/payments/payment_method_cards.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';

import 'form_variable_symbol_settings.dart';
import 'payment_qr_email_setting.dart';

import 'package:flutter/foundation.dart';
import 'package:fstapp/components/bank_accounts/db_bank_accounts.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_sync_status.dart';

import '../waitlist_strings.dart';

import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/_shared/editor_action_bar.dart';
// ignore_for_file: deprecated_member_use

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/features/form_feature.dart';
import 'package:festapp_core/forms.dart';
import 'package:festapp_core/payments.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/forms/db_forms.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';

import 'form_public_link.dart';

import '../form_strings.dart';

import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/bank_accounts/bank_account_strings.dart';

class FormSettingsContent extends StatefulWidget {
  final String? formLink;
  final List<PaymentEditorConnector>? paymentProviders;
  // Preview fixtures can override the form’s online payment policy.
  final bool? showCardPayments;
  final Future<Map<String, dynamic>?> Function(int, int)? loadPaymentRecipient;
  final ValueListenable<({int accountId, int revision})>? bankConnectionChanges;
  final Future<FormEditBundle?> Function(String)? loadBundle;
  final Future<void> Function(FormEditorDraft)? saveForm;
  final VoidCallback? onActionCompleted;
  final ValueChanged<FormDefinition>? onSaved;
  final VoidCallback? onOpenEditor;
  const FormSettingsContent({
    super.key,
    this.formLink,
    this.paymentProviders,
    this.showCardPayments,
    this.loadPaymentRecipient,
    this.bankConnectionChanges,
    this.onActionCompleted,
    this.onSaved,
    this.onOpenEditor,
    this.loadBundle,
    this.saveForm,
  });

  @override
  State<FormSettingsContent> createState() => _FormSettingsContentState();
}

class _FormSettingsContentState extends State<FormSettingsContent> {
  final _snapshot = EditorSnapshot();
  List<PaymentEditorConnector> get _providers =>
      widget.paymentProviders ?? paymentEditors;
  PaymentEditorConnector? get _provider =>
      _providers.where((p) => p.connector.id == _providerId).firstOrNull;
  Iterable<PaymentEditorConnector> get _availableProviders =>
      _providers.where(_providerAllowed);
  String? _providerId;
  final _paymentConnections = <String, String>{};
  int? get _paymentUnitId =>
      (_form?.paymentMethodPolicy?['unitId'] as num?)?.toInt();
  bool _providerAllowed(PaymentEditorConnector provider) =>
      _paymentUnitId != null &&
      _form?.definition.occasionId != null &&
      (widget.showCardPayments ??
          (!RightsService.isDemoReadOnly &&
              _methodAllowed(provider.connector.id)));
  bool get _onlinePaymentsVisible {
    final provider = _provider;
    return provider != null && _providerAllowed(provider);
  }

  String _deadlineMode = 'inherit';
  bool _cashEnabled = false;
  bool _paymentSelectionChanged = false;
  final _cashInstructionsController = TextEditingController();
  Object get _draft => [
    _form?.definition.customerSelfService,
    _form?.definition.bankAccountId,
    _bankEnabled,
    _cashEnabled,
    _cashInstructionsController.text,
    _deadlineMode,
    _paymentConnections,
    _titleController.text,
    _measurementEnabled,
    _newsletterEnabled,
    _newsletterPrivacyController.text,
    _linkController.text,
    _deadlineDaysController.text,
    _startingNumberController.text,
    _reminderMode,
    _reminderDaysController.text,
    _variableSymbolType,
    _paymentMessageType,
    _showPaymentQrInEmail,
    _communicationTone,
  ];
  void _changed() {
    if (mounted) setState(() {});
  }

  final _formKey = GlobalKey<FormState>();
  FormEditorDraft? _form;
  String? _formLink;

  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _linkController = TextEditingController();
  final TextEditingController _deadlineDaysController = TextEditingController();
  final TextEditingController _startingNumberController =
      TextEditingController();
  final _publicLinkSection = ExpansibleController();
  final _paymentMethodSection = ExpansibleController();
  final _transferSection = ExpansibleController();
  final _customerEmailSection = ExpansibleController();
  final _newsletterSection = ExpansibleController();
  Iterable<ExpansibleController> get _sections => [
    _publicLinkSection,
    _paymentMethodSection,
    _transferSection,
    _customerEmailSection,
    _newsletterSection,
  ];

  final _transferDetailKey = GlobalKey();
  final _paymentMethodKey = GlobalKey();
  final _linkField = GlobalKey<FormFieldState<String>>();
  final _deadlineField = GlobalKey<FormFieldState<String>>();
  final _symbolPolicyField = GlobalKey<FormFieldState<String>>();
  final _startingNumberField = GlobalKey<FormFieldState<String>>();
  final _reminderField = GlobalKey<FormFieldState<String>>();
  final _newsletterPrivacyField = GlobalKey<FormFieldState<String>>();
  final _linkFocus = FocusNode();
  final _deadlineFocus = FocusNode();
  final _symbolPolicyFocus = FocusNode();
  final _startingNumberFocus = FocusNode();
  final _reminderFocus = FocusNode();
  final _newsletterPrivacyFocus = FocusNode();
  int _formReadGeneration = 0;
  bool _saving = false;

  String _reminderMode = 'inherit';
  final _reminderDaysController = TextEditingController();
  FormFeature get _formFeature =>
      FeatureService.getFeatureDetails(FeatureConstants.form) as FormFeature? ??
      FormFeature(code: FeatureConstants.form);
  String? _linkError;
  String? _savedLink;
  bool _isLoading = true;
  bool get _canManageMeasurement => RightsService.hasCapability(
    AuthorizationCapabilities.formsMeasurementWrite,
  );
  bool get _canEdit =>
      RightsService.hasCapability(AuthorizationCapabilities.formsWrite);
  bool get _hasChanges =>
      _canEdit && !_isLoading && _form != null && _snapshot.differs(_draft);

  String _variableSymbolType = 'random';
  String _paymentMessageType = 'name_surname';
  bool _showPaymentQrInEmail = true;
  String _communicationTone = 'inherit';

  bool _measurementEnabled = false;
  bool _newsletterEnabled = false;
  bool _exportingNewsletter = false;
  final _newsletterPrivacyController = TextEditingController();
  bool get _metaCapiEnabled =>
      _form?.definition.measurementStatus?['meta_purchase_enabled'] == true;

  bool _bankEnabled = false,
      _paymentRecipientFailed = false,
      _paymentRecipientLoaded = false,
      _paymentRecipientLoading = false;
  String? get _paymentConnectionId => _paymentConnections[_providerId];
  Map<String, dynamic>? _paymentRecipient;
  int _paymentReadGeneration = 0;

  bool get _showMeasurement {
    final status = _form?.definition.measurementStatus;
    return status?['organization_enabled'] == true;
  }

  List<String> get _measurementStatusMessages {
    final status = _form?.definition.measurementStatus;
    final reasons = status?['blocked_reasons'];
    final messages = <String>[
      if (!_measurementEnabled) FormStrings.measurementDisabled,
      if (status?['unit_enabled'] != true)
        FormStrings.measurementFormUnitBlocked,
      // One plain-language reason for both platform gates (policy, runtime).
      if (_measurementEnabled &&
          (status?['organization_allowed'] != true ||
              status?['runtime_supported'] != true))
        RightsService.hasCapability(AuthorizationCapabilities.unitSettingsWrite)
            ? FormStrings.measurementPlatformBlocked
            : FormStrings.measurementAskUnitManager,
      if (_measurementEnabled &&
          reasons is List &&
          reasons.contains('no_destination'))
        FormStrings.measurementNoDestination,
      if (_measurementEnabled &&
          reasons is List &&
          reasons.contains('no_privacy_policy'))
        FormStrings.measurementNoPrivacyPolicy,
    ];
    return messages.isEmpty &&
            status?['eligible'] == true &&
            (reasons is List && reasons.isEmpty) &&
            _form?.definition.data?['analytics']?['enabled'] ==
                _measurementEnabled
        ? [FormStrings.measurementReady]
        : messages;
  }

  Widget _measurementStatusRow(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color) = message == FormStrings.measurementReady
        ? (Icons.check_circle_outline, scheme.primary)
        : message == FormStrings.measurementDisabled
        ? (Icons.info_outline, scheme.onSurfaceVariant)
        : (Icons.warning_amber_rounded, scheme.error);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(message)),
        ],
      ),
    );
  }

  String get _unitTone => CommunicationTone.resolve(
    RightsService.currentUnit()?.data?[Tb.units.data_communication_tone],
  );

  @override
  void initState() {
    super.initState();
    RightsService.occasionLinkModelNotifier.addListener(_changed);
    _bankChanges =
        widget.bankConnectionChanges ??
        DbBankAccounts.current.connectionChanges;
    _bankChanges.addListener(_bankConnectionChanged);
    for (final controller in [
      _titleController,
      _linkController,
      _cashInstructionsController,
      _deadlineDaysController,
      _reminderDaysController,
      _startingNumberController,
    ]) {
      controller.addListener(_changed);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateFormIdentity();
  }

  @override
  void didUpdateWidget(covariant FormSettingsContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.formLink != widget.formLink) _updateFormIdentity();
  }

  void _updateFormIdentity() {
    final link =
        widget.formLink ?? context.routeData.params.getString('formLink');
    if (link == _formLink) return;
    _formLink = link;
    _paymentReadGeneration++;
    _formReadGeneration++;
    _form = null;
    _isLoading = true;
    for (final section in _sections) {
      section.collapse();
    }
    _loadData();
  }

  @override
  void dispose() {
    RightsService.occasionLinkModelNotifier.removeListener(_changed);
    _bankChanges.removeListener(_bankConnectionChanged);
    _newsletterPrivacyController.dispose();
    _titleController.dispose();
    _linkController.dispose();
    _deadlineDaysController.dispose();
    _cashInstructionsController.dispose();
    _reminderDaysController.dispose();
    _startingNumberController.dispose();
    for (final section in _sections) {
      section.dispose();
    }
    for (final focus in [
      _linkFocus,
      _deadlineFocus,
      _symbolPolicyFocus,
      _startingNumberFocus,
      _reminderFocus,
      _newsletterPrivacyFocus,
    ]) {
      focus.dispose();
    }
    super.dispose();
  }

  bool _reviewingPaymentTemplates = false;
  Future<void> _reviewPaymentTemplates() async {
    final form = _form;
    final id = form?.definition.id;
    if (id == null || _reviewingPaymentTemplates) return;
    setState(() => _reviewingPaymentTemplates = true);
    try {
      final audit = await DbForms.getPaymentTemplateAudit(id);
      if (!mounted || !identical(form, _form)) return;
      final compatible = audit['compatible'] == true;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AppAlertDialog(
          title: Text(PaymentMethodStrings.text('policyTemplateReview')),
          content: Text(
            PaymentMethodStrings.text(
              compatible ? 'policyTemplateReviewHint' : 'policyTemplateRepair',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(CommonStrings.cancel),
            ),
            if (compatible && audit['canReview'] == true)
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(PaymentMethodStrings.text('policyTemplateApprove')),
              ),
          ],
        ),
      );
      if (confirmed == true && mounted && identical(form, _form))
        await DbForms.reviewPaymentTemplates(id, audit['revision'] as String);
    } catch (error) {
      if (mounted)
        ToastHelper.Show(
          context,
          PaymentMethodStrings.text('policySaveFailed'),
          severity: ToastSeverity.NotOk,
        );
    } finally {
      if (mounted) setState(() => _reviewingPaymentTemplates = false);
    }
  }

  bool _refreshingBankAccounts = false;
  late final ValueListenable<({int accountId, int revision})> _bankChanges;

  Future<void> _bankConnectionChanged() async {
    final form = _form;
    final link = _formLink;
    final id = _bankChanges.value.accountId;
    if (!mounted ||
        _refreshingBankAccounts ||
        form == null ||
        link == null ||
        !(form.availableBankAccounts?.any((account) => account.id == id) ??
            false)) {
      return;
    }
    _refreshingBankAccounts = true;
    try {
      final bundle = await (widget.loadBundle ?? DbForms.getFormForEdit)(link);
      if (mounted && identical(_form, form) && bundle != null) {
        // Refresh operational facts only; preserve the form editor's draft.
        setState(
          () => form.availableBankAccounts = bundle.availableBankAccounts,
        );
      }
    } catch (error) {
      AppLogger.error('Could not refresh form bank account cards: $error');
    } finally {
      _refreshingBankAccounts = false;
    }
  }

  Future<void> _loadData() async {
    if (_formLink == null) return;
    if (mounted && _form == null) {
      setState(() => _isLoading = true);
    }
    final requestedLink = _formLink!;
    final generation = ++_formReadGeneration;
    final bundle = await (widget.loadBundle ?? DbForms.getFormForEdit)(
      requestedLink,
    );
    if (!mounted || generation != _formReadGeneration) return;

    _acceptForm(bundle?.form);
  }

  void _acceptForm(FormEditorDraft? form, {bool retainRecipient = false}) {
    final previousRecipientScope = _paymentRecipientScope;
    _paymentSelectionChanged = false;
    if (form != null) {
      _form = form;
      final payments = FormPaymentConfiguration.fromJson(
        _form!.definition.data?['payments'] as Map?,
      );
      _bankEnabled = payments.bankEnabled;
      _cashEnabled = payments.cashEnabled;
      _cashInstructionsController.text = payments.cashInstructions;
      _deadlineMode = FormPaymentTiming.deadlineModeOf(form.definition);
      _paymentConnections
        ..clear()
        ..addAll(payments.connections);
      _providerId =
          (_availableProviders
                      .where(
                        (p) => _paymentConnections.containsKey(p.connector.id),
                      )
                      .firstOrNull ??
                  _configuredProviders.firstOrNull ??
                  _availableProviders.firstOrNull)
              ?.connector
              .id;
      if (!retainRecipient || previousRecipientScope != _paymentRecipientScope) {
        _resetPaymentRecipient();
        _loadRecipientIfNeeded();
      }

      final newsletter = _form!.definition.data?[FormMetadata.metaNewsletter];
      _newsletterEnabled = newsletter is Map && newsletter['enabled'] == true;
      _newsletterPrivacyController.text = newsletter is Map
          ? newsletter['privacy_url'] as String? ?? ''
          : '';
      final analytics = _form!.definition.data?['analytics'];
      _measurementEnabled = analytics is Map && analytics['enabled'] == true;
      _savedLink = _form!.definition.link;
      _titleController.text = _form!.definition.title ?? '';
      _linkController.text = _form!.definition.link ?? '';
      _linkError = null;
      final reminderOverride =
          _form!.definition.data?[FormDefinition.metaIsReminderEnabled]
              as bool?;
      _reminderMode = reminderOverride == null
          ? 'inherit'
          : (reminderOverride ? 'enabled' : 'disabled');
      final reminderSeconds =
          _form!.definition.data?[FormDefinition.metaReminderIntervalSeconds]
              as int?;
      _reminderDaysController.text = reminderSeconds == null
          ? ''
          : (reminderSeconds / 86400).toString();

      final vsData =
          _form!.definition.data?[FormDefinition.metaVariableSymbol]
              as Map<String, dynamic>?;
      _variableSymbolType =
          vsData?[FormDefinition.metaType] as String? ?? 'random';
      if (_variableSymbolType == 'sequence') {
        final startNum = vsData?[FormDefinition.metaStartingNumber];
        _startingNumberController.text = startNum?.toString() ?? '';
      } else {
        _startingNumberController.text = '';
      }

      final msgData =
          _form!.definition.data?[FormDefinition.metaPaymentMessage]
              as Map<String, dynamic>?;
      _paymentMessageType =
          msgData?[FormDefinition.metaType] as String? ?? 'name_surname';

      _showPaymentQrInEmail = FormMetadata.showPaymentQrInEmail(
        _form!.definition.data,
      );

      final savedTone =
          _form!.definition.data?[FormMetadata.metaCommunicationTone];
      _communicationTone =
          CommunicationTone.parse(savedTone) ?? CommunicationTone.inherit;

      _deadlineDaysController.text =
          (_form!.definition.effectiveDeadlineDurationSeconds(
                    occasionDefault: _formFeature.deadlineDurationSeconds,
                  ) /
                  86400)
              .round()
              .toString();
    } else {
      _form = null;
    }
    _snapshot.accept(_draft);
    setState(() => _isLoading = false);
  }

  String? _validateLink(String? value) {
    if (value == null || value.isEmpty)
      return FormStrings.validationLinkRequired;
    if (value != _savedLink && !isValidPublicSlug(value)) {
      return FormStrings.validationLinkInvalidChars;
    }
    return null;
  }

  String? _validateReminder(String? value) {
    if (value == null || value.isEmpty) return null;
    final days = DecimalInput.tryParse(value);
    return days == null || !days.isFinite || days < 0
        ? FormStrings.nonNegativeDays
        : null;
  }

  void _revealSection(ExpansibleController section, GlobalKey target) {
    section.expand();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final targetContext = target.currentContext;
      if (mounted && targetContext != null) {
        Scrollable.ensureVisible(targetContext, alignment: 0.1);
      }
    });
  }

  void _revealField(
    ExpansibleController section,
    GlobalKey<FormFieldState<String>> key,
    FocusNode focus,
  ) {
    section.expand();
    final form = _form;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final fieldContext = key.currentContext;
      if (!mounted || !identical(form, _form) || fieldContext == null) return;
      focus.requestFocus();
      Scrollable.ensureVisible(
        fieldContext,
        alignment: 0.25,
        duration: const Duration(milliseconds: 250),
      );
    });
  }

  Future<void> _saveChanges(BuildContext currentContext) async {
    final form = _form;
    if (!_canEdit || form == null || _saving) return;
    final invalid = _formKey.currentState!.validateGranularly();
    if (invalid.isNotEmpty) {
      for (final (key, section, focus) in [
        (_linkField, _publicLinkSection, _linkFocus),
        (
          _deadlineField,
          _bankEnabled ? _transferSection : _paymentMethodSection,
          _deadlineFocus,
        ),
        (_symbolPolicyField, _transferSection, _symbolPolicyFocus),
        (_startingNumberField, _transferSection, _startingNumberFocus),
        (_reminderField, _customerEmailSection, _reminderFocus),
        (_newsletterPrivacyField, _newsletterSection, _newsletterPrivacyFocus),
      ]) {
        if (invalid.contains(key.currentState)) {
          _revealField(section, key, focus);
          break;
        }
      }
      ToastHelper.Show(
        currentContext,
        FormStrings.errorFixBeforeSave,
        severity: ToastSeverity.NotOk,
      );
      return;
    }
    final reminderDays = DecimalInput.tryParse(_reminderDaysController.text);
    final originalDefinition = form.definition;
    final generation = _formReadGeneration;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _saving = true);

    final trimmedTitle = _titleController.text.trim();
    _form!.definition = _form!.definition.copyWith(
      title: trimmedTitle.isEmpty ? null : trimmedTitle,
    );
    _form!.definition = _form!.definition.copyWith(link: _linkController.text);
    final metadata = <String, dynamic>{...?_form!.definition.data};
    if (_reminderMode == 'inherit') {
      metadata.remove(FormDefinition.metaIsReminderEnabled);
    } else {
      metadata[FormDefinition.metaIsReminderEnabled] =
          _reminderMode == 'enabled';
    }
    if (reminderDays == null) {
      metadata.remove(FormDefinition.metaReminderIntervalSeconds);
    } else {
      metadata[FormDefinition.metaReminderIntervalSeconds] =
          (reminderDays * 86400).round();
    }

    if (_variableSymbolType == 'sequence') {
      final startingNumber = int.tryParse(_startingNumberController.text);
      metadata[FormDefinition.metaVariableSymbol] = {
        FormDefinition.metaType: 'sequence',
        FormDefinition.metaStartingNumber: startingNumber,
      };
    } else {
      metadata[FormDefinition.metaVariableSymbol] = {
        FormDefinition.metaType: 'random',
      };
    }

    metadata[FormDefinition.metaPaymentMessage] = {
      FormDefinition.metaType: _paymentMessageType,
    };

    if (!_showPaymentQrInEmail ||
        metadata.containsKey(FormMetadata.metaShowPaymentQrInEmail)) {
      metadata[FormMetadata.metaShowPaymentQrInEmail] = _showPaymentQrInEmail;
    }

    if (_newsletterEnabled ||
        metadata.containsKey(FormMetadata.metaNewsletter)) {
      final privacyUrl = _newsletterPrivacyController.text.trim();
      metadata[FormMetadata.metaNewsletter] = {
        'enabled': _newsletterEnabled,
        'privacy_url': FormMetadata.isNewsletterPrivacyUrl(privacyUrl)
            ? privacyUrl
            : null,
      };
    }

    if (metadata.containsKey('payments') ||
        !_bankEnabled ||
        _paymentConnections.isNotEmpty) {
      final payments = Map<String, dynamic>.from(
        metadata['payments'] as Map? ?? {},
      )..remove('stripeConnectionId');
      metadata['payments'] = {
        ...payments,
        ...FormPaymentConfiguration(
          bankEnabled: _bankEnabled,
          cashEnabled: _cashEnabled,
          cashInstructions: _cashInstructionsController.text,
          connections: _cashEnabled ? const {} : _paymentConnections,
        ).toJson(),
      };
    }

    if (_communicationTone == 'inherit') {
      metadata.remove(FormMetadata.metaCommunicationTone);
    } else {
      metadata[FormMetadata.metaCommunicationTone] = _communicationTone;
    }

    if (_canManageMeasurement && _showMeasurement) {
      final analytics = metadata['analytics'];
      metadata['analytics'] = {
        if (analytics is Map<String, dynamic>) ...analytics,
        'enabled': _measurementEnabled,
      };
    }

    metadata['payment_deadline'] = {
      'mode': _cashEnabled ? 'none' : _deadlineMode,
    };
    _form!.definition = _form!.definition.copyWith(
      data: metadata,
      deadlineDurationSeconds: !_cashEnabled && _deadlineMode == 'custom'
          ? _customDeadlineSeconds ??
                (!_bankEnabled && _hasGateway
                    ? originalDefinition.deadlineDurationSeconds
                    : null)
          : null,
    );

    try {
      var saved = form;
      if (widget.saveForm != null) {
        await widget.saveForm!(form);
      } else {
        saved = await DbForms.updateForm(
          form,
          paymentSelectionChanged: _paymentSelectionChanged,
        );
      }
      if (!mounted || generation != _formReadGeneration) return;
      final savedLink = saved.definition.link;
      ToastHelper.Show(
        currentContext,
        "${CommonStrings.saved}: ${saved.definition.title ?? ""}",
        severity: ToastSeverity.Ok,
      );
      final renamed = _formLink != savedLink;
      if (renamed) {
        _formLink = savedLink;
      }
      _acceptForm(saved, retainRecipient: !renamed);
      if (renamed && mounted) {
        context.router.markUrlStateForReplace();
        await context.router.navigate(
          FormDetailRoute(
            formLink: savedLink!,
            children: [
              const FormTabsRoute(children: [FormSettingsRoute()]),
            ],
          ),
        );
      } else {
        widget.onSaved?.call(saved.definition);
      }
    } catch (e) {
      if (!mounted || generation != _formReadGeneration) return;
      form.definition = originalDefinition;
      var errorMessage = FormStrings.saveError(e);
      if (errorMessage.endsWith('_RECIPIENT_UNAVAILABLE'))
        errorMessage = PaymentMethodStrings.reason('recipient_changed');
      final providerReason = RegExp(
        r'STRIPE_CONFIGURATION_UNSUPPORTED:\s*([a-z_]+)',
      ).firstMatch(errorMessage)?.group(1);
      if (providerReason != null)
        errorMessage = PaymentMethodStrings.reason(providerReason);
      for (final code in [
        'CAPACITY_BELOW_COMMITTED',
        'WAITLIST_HAS_ACTIVE_ENTRIES',
        'BLUEPRINT_CONFLICT',
      ]) {
        if (errorMessage.contains(code)) {
          errorMessage = WaitlistStrings.text(code);
          break;
        }
      }
      if (errorMessage.toLowerCase().contains("link")) {
        setState(() => _linkError = errorMessage);
        _revealField(_publicLinkSection, _linkField, _linkFocus);
      } else {
        ToastHelper.Show(
          currentContext,
          errorMessage,
          severity: ToastSeverity.NotOk,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _cancelEdit() => _loadData();

  Future<void> _deleteForm(BuildContext currentContext) async {
    if (!_canEdit) return;
    try {
      await DbForms.deleteForm(
        _form!.definition.id!,
        expectedVersion: _form!.aggregateVersion,
      );
      if (!mounted) return;
      ToastHelper.Show(
        currentContext,
        "${CommonStrings.deleted}: ${_form!.definition.title ?? _form!.definition.link}",
      );
      widget.onActionCompleted?.call();
    } catch (e) {
      if (!mounted) return;
      ToastHelper.Show(
        currentContext,
        e.toString().replaceFirst("Exception: ", ""),
        severity: ToastSeverity.NotOk,
      );
    }
  }

  Future<void> _confirmDelete(BuildContext currentContext) async {
    bool? confirm = await showDialog<bool>(
      context: currentContext,
      builder: (context) => AppAlertDialog(
        onClose: () => Navigator.of(context).pop(false),
        insetPadding: const EdgeInsets.all(16.0),
        title: Text(FormStrings.deleteFormTitle),
        content: Text(FormStrings.deleteFormContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(CommonStrings.storno),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              CommonStrings.delete,
              style: TextStyle(color: ThemeConfig.redColor(context)),
            ),
          ),
        ],
      ),
    );
    if (confirm == true) {
      if (!mounted) return;
      await _deleteForm(currentContext);
    }
  }

  Widget _buildBankSummary(BuildContext context) {
    final form = _form!;
    final accounts = formBankTransferAccounts(
      form,
      formBankTransferCurrencies(form),
      accountId: form.definition.bankAccountId,
    );
    final currenciesByAccount = <BankAccountModel, List<String>>{};
    final missingCurrencies = <String>[];
    for (final entry in accounts.entries) {
      if (entry.value case final account?) {
        (currenciesByAccount[account] ??= []).add(entry.key);
      } else {
        missingCurrencies.add(entry.key);
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (accounts.isNotEmpty && form.definition.bankAccountId == null) ...[
          Text(
            BankAccountStrings.formAccountDefaultPlain,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
        ],
        if (currenciesByAccount.isNotEmpty)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final entry in currenciesByAccount.entries)
                _buildReceivingAccountCard(context, entry.key, entry.value),
            ],
          ),
        if (missingCurrencies.isNotEmpty) ...[
          if (currenciesByAccount.isNotEmpty) const SizedBox(height: 8),
          Text(
            BankAccountStrings.missingAccountForCurrencies(
              missingCurrencies.join(', '),
            ),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          TextButton(
            onPressed: () =>
                _revealSection(_transferSection, _transferDetailKey),
            child: Text(BankAccountStrings.formAccountLabel),
          ),
        ],
      ],
    );
  }

  Widget _buildReceivingAccountCard(
    BuildContext context,
    BankAccountModel account,
    List<String> currencies,
  ) => SizedBox(
    width: 300,
    child: Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: ThemeConfig.grey300(context)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              account.title ?? BankAccountStrings.bankAccount,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            if (account.accountNumberHumanReadable ?? account.accountNumber
                case final number?) ...[
              const SizedBox(height: 2),
              SelectableText(number, style: const TextStyle(fontSize: 13)),
            ],
            BankAccountSyncStatus(account: account),
            const SizedBox(height: 4),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final currency in currencies)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: ThemeConfig.grey200(context),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade400),
                    ),
                    child: Text(
                      currency,
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  );

  List<Widget> _bankAccountSettings(BuildContext context) {
    final form = _form!;
    final currencies = formBankTransferCurrencies(form);
    final hasMissingAccount = formBankTransferAccounts(
      form,
      currencies,
      accountId: form.definition.bankAccountId,
    ).values.any((account) => account == null);
    final unitId = RightsService.currentUnit()?.id;
    final canManage =
        unitId != null &&
        unitId == _paymentUnitId &&
        RightsService.canConfigureUnitBankAccounts();
    return [
      FormBankAccountPicker(
        key: _transferDetailKey,
        form: form,
        currencies: currencies,
        canEdit: _canEdit,
        onChanged: _changed,
      ),
      if (hasMissingAccount)
        Text(
          canManage
              ? BankAccountStrings.addAccountForPayments
              : BankAccountStrings.askManagerForPaymentAccount,
        ),
      if (canManage)
        TextButton(
          onPressed: () => pushRootPath(
            context.router.root,
            '/unit/$unitId/edit/bank-accounts',
          ),
          child: Text(BankAccountStrings.bankAccountSettingsTitle),
        ),
    ];
  }

  bool get _cardConfigured => !_cashEnabled && _paymentConnectionId != null;

  void _loadRecipientIfNeeded() {
    if (_paymentRecipientLoaded || _cashEnabled) return;
    if (_cardConfigured || _paymentMethodSection.isExpanded) {
      _loadPaymentRecipient();
    }
  }

  // A save can reuse an existing or in-flight read for the same payment setup.
  (int?, int?, String?, String?, bool) get _paymentRecipientScope => (
    _paymentUnitId,
    _form?.definition.occasionId,
    _providerId,
    _paymentConnectionId,
    _cashEnabled,
  );

  void _resetPaymentRecipient() {
    _paymentReadGeneration++;
    _paymentRecipient = null;
    _paymentRecipientLoaded = false;
    _paymentRecipientFailed = false;
    _paymentRecipientLoading = false;
  }

  void _selectPaymentProvider(String id) {
    setState(() {
      _providerId = id;
      _resetPaymentRecipient();
    });
    _loadRecipientIfNeeded();
  }

  Future<void> _loadPaymentRecipient() async {
    final unit = _paymentUnitId;
    final occasion = _form?.definition.occasionId;
    final provider = _provider;
    if (!_canEdit ||
        provider == null ||
        unit == null ||
        occasion == null ||
        (!_onlinePaymentsVisible && !_cardConfigured) ||
        _paymentRecipientLoading)
      return;
    final generation = ++_paymentReadGeneration;
    setState(() => _paymentRecipientLoading = true);
    try {
      final value =
          await (widget.loadPaymentRecipient?.call(unit, occasion) ??
              SupabasePaymentConnectionApi(connector: provider.connector)
                  .formRecipient(unit, occasion));
      if (mounted && generation == _paymentReadGeneration)
        setState(() {
          _paymentRecipient = value;
          _paymentRecipientLoaded = true;
          _paymentRecipientFailed = false;
        });
    } catch (_) {
      if (mounted && generation == _paymentReadGeneration)
        setState(() {
          _paymentRecipientFailed = true;
          _paymentRecipientLoaded = true;
        });
    } finally {
      if (mounted && generation == _paymentReadGeneration)
        setState(() => _paymentRecipientLoading = false);
    }
  }

  String? get _draftCardCompatibility {
    if (_paymentRecipient?['unsupportedReason'] is String)
      return _paymentRecipient!['unsupportedReason'];
    final products = _form!.relatedFields
        .where((field) => field.definition.isHidden != true)
        .expand(
          (field) => field.definition.productType?.products ?? <ProductModel>[],
        )
        .where((product) => product.isHidden != true)
        .toList();
    final currencies = products.map((product) => product.currencyCode).toSet();
    if (currencies.length > 1) return 'mixed_currencies';
    if (currencies.isNotEmpty &&
        _provider?.supportedCurrencies.contains(currencies.single) != true) {
      return 'currency_unsupported';
    }
    if (products.any(
      (product) =>
          product.data?['deposit'] is Map &&
          (num.tryParse(product.data!['deposit']['amount'].toString()) ?? 0) >
              0,
    ))
      return 'deposit_unsupported';
    if (products.any(
      (product) =>
          product.data?['meta_surcharge'] is Map &&
          (product.data!['meta_surcharge'] as Map).isNotEmpty,
    ))
      return 'surcharge_unsupported';
    return null;
  }

  String? get _candidateConnectionId =>
      switch (_paymentRecipient?['connectionId']) {
        final String id => id,
        _ => null,
      };

  bool get _canSelectRecipient =>
      _onlinePaymentsVisible &&
      _paymentRecipient?['modelVerified'] == true &&
      {'connected', 'restricted'}.contains(_paymentRecipient?['state']) &&
      _candidateConnectionId != null &&
      _draftCardCompatibility == null;

  bool get _hasGateway => !_cashEnabled && _paymentConnections.isNotEmpty;

  Iterable<PaymentEditorConnector> get _configuredProviders =>
      _providers.where((p) => _paymentConnections.containsKey(p.connector.id));

  FormPaymentMethod? get _paymentMethod => _cashEnabled
      ? FormPaymentMethod.cash
      : _hasGateway
      ? (_bankEnabled ? FormPaymentMethod.both : FormPaymentMethod.online)
      : (_bankEnabled ? FormPaymentMethod.bank : null);

  void _changePaymentMethod(FormPaymentMethod method) {
    if (method == _paymentMethod) return;
    final leavingCash = _cashEnabled && method != FormPaymentMethod.cash;
    setState(() {
      _paymentSelectionChanged = true;
      _cashEnabled = method == FormPaymentMethod.cash;
      _bankEnabled =
          method == FormPaymentMethod.bank || method == FormPaymentMethod.both;
      if (method == FormPaymentMethod.bank || _cashEnabled) {
        _paymentConnections.clear();
        if (_cashEnabled) _deadlineMode = 'none';
      } else if (!_hasGateway && _canSelectRecipient) {
        _paymentConnections[_providerId!] = _candidateConnectionId!;
      }
    });
    if (!_hasGateway && !_onlinePaymentsVisible) {
      final available = _availableProviders.firstOrNull;
      if (available != null) _selectPaymentProvider(available.connector.id);
    }
    if (leavingCash) _loadRecipientIfNeeded();
  }

  void _bindSelectedGateway() {
    final providerId = _providerId;
    final connectionId = _candidateConnectionId;
    if (!_canSelectRecipient || providerId == null || connectionId == null) {
      return;
    }
    setState(() {
      _paymentConnections[providerId] = connectionId;
      _paymentSelectionChanged = true;
    });
  }

  Widget _buildRecipientStatus(
    BuildContext context, {
    required bool configured,
  }) {
    final recipient = _paymentRecipient;
    final matches =
        configured && _candidateConnectionId == _paymentConnectionId;
    final compatibility = _draftCardCompatibility;
    final diagnostics = <String>[
      if (configured && !_onlinePaymentsVisible)
        PaymentMethodStrings.reason('payments_disabled'),
      if (_paymentRecipientFailed)
        PaymentMethodStrings.reason('unavailable')
      else if (configured && !_canEdit && _onlinePaymentsVisible)
        FormStrings.cardUnverified
      else if (_paymentRecipientLoaded && configured && !matches)
        PaymentMethodStrings.text('configuredRecipientUnavailable')
      else if (_paymentRecipientLoaded &&
          recipient == null &&
          _onlinePaymentsVisible)
        PaymentMethodStrings.reason('not_configured'),
      if (recipient != null && (!configured || matches)) ...[
        if (recipient['modelVerified'] != true)
          PaymentMethodStrings.reason('model_unverified'),
        if (recipient['paused'] == true)
          PaymentMethodStrings.reason('paused')
        else if (recipient['chargesEnabled'] != true ||
            recipient['cardPaymentsActive'] != true ||
            recipient['state'] != 'connected')
          PaymentMethodStrings.reason('provider_restricted'),
      ],
      if (compatibility != null) PaymentMethodStrings.reason(compatibility),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (recipient?['name'] case final String name)
          Text(
            matches
                ? PaymentMethodStrings.recipient(name)
                : '${PaymentMethodStrings.text('availableRecipient')} · $name',
          ),
        if (_paymentRecipientLoading)
          const LinearProgressIndicator()
        else if (matches && diagnostics.isEmpty)
          Text(FormStrings.cardRecipientVerified),
        for (final diagnostic in diagnostics) Text(diagnostic),
        if (_paymentRecipientFailed)
          TextButton(
            onPressed: _paymentRecipientLoading ? null : _loadPaymentRecipient,
            child: Text(PaymentMethodStrings.text('checkAccount')),
          )
        else if (configured &&
            _canEdit &&
            diagnostics.isNotEmpty &&
            !_paymentMethodSection.isExpanded)
          TextButton(
            onPressed: () =>
                _revealSection(_paymentMethodSection, _paymentMethodKey),
            child: Text(FormStrings.resolvePaymentMethod),
          ),
      ],
    );
  }

  List<Widget> _paymentMethodSettings(BuildContext context) {
    final unit = _paymentUnitId;
    final provider = _provider;
    final available = _availableProviders.toList();
    final gateways = _providers
        .where((p) => available.contains(p) || _configuredProviders.contains(p))
        .toList();
    final canConnect =
        unit != null &&
        unit == RightsService.currentUnit()?.id &&
        provider?.canManage() == true;
    final showBank = _methodAllowed('bank');
    final showCash = _methodAllowed('cash');
    final showOnline = available.isNotEmpty;
    final canSelectOnline =
        _canSelectRecipient ||
        available.any((p) => _paymentConnections.containsKey(p.connector.id));
    return [
      if (showBank || showCash || showOnline)
        PaymentMethodCards(
          showBank: showBank,
          showCash: showCash,
          showOnline: showOnline,
          value: !showOnline && _hasGateway
              ? (_bankEnabled ? FormPaymentMethod.bank : null)
              : _paymentMethod,
          canSelectOnline: canSelectOnline,
          onChanged: _changePaymentMethod,
        )
      else
        Text(PaymentMethodStrings.text('noMethodsAvailable')),
      if (_cashEnabled) ...[
        const SizedBox(height: 16),
        TextFormField(
          controller: _cashInstructionsController,
          onChanged: (_) => setState(() => _paymentSelectionChanged = true),
          maxLength: 1000,
          minLines: 2,
          maxLines: 4,
          decoration: InputDecoration(
            labelText: PaymentMethodStrings.text('cashInstructions'),
            hintText: PaymentMethodStrings.text('cashInstructionsDefault'),
            floatingLabelBehavior: FloatingLabelBehavior.always,
            alignLabelWithHint: true,
            border: const OutlineInputBorder(),
            contentPadding: const EdgeInsets.all(16),
            helperText: PaymentMethodStrings.text('cashDeadlineHelp'),
            helperMaxLines: 3,
          ),
        ),
      ],
      if (!_cashEnabled && !_bankEnabled && !_hasGateway) ...[
        const SizedBox(height: 16),
        ..._deadlineSettings(),
      ],
      if (gateways.isNotEmpty && !_cashEnabled) ...[
        const SizedBox(height: 16),
        if (gateways.length > 1)
          DropdownButton<String>(
            isExpanded: true,
            value: gateways.any((entry) => entry.connector.id == _providerId)
                ? _providerId
                : null,
            hint: Text(PaymentMethodStrings.text('chooseGateway')),
            items: [
              for (final entry in gateways)
                DropdownMenuItem(
                  value: entry.connector.id,
                  child: Text(PaymentMethodStrings.gateway(entry.name)),
                ),
            ],
            onChanged: (id) {
              if (id != null && id != _providerId) _selectPaymentProvider(id);
            },
          )
        else
          Text(
            PaymentMethodStrings.gateway(gateways.single.name),
            style: Theme.of(context).textTheme.titleSmall,
          ),
        if (!_cardConfigured || formBankTransferCurrencies(_form!).isEmpty)
          _buildRecipientStatus(context, configured: _cardConfigured),
        if (_cardConfigured &&
            _candidateConnectionId != null &&
            _candidateConnectionId != _paymentConnectionId)
          TextButton(
            onPressed: _canSelectRecipient ? _bindSelectedGateway : null,
            child: Text(PaymentMethodStrings.text('selectRecipient')),
          ),
        if (_hasGateway && !_cardConfigured && _canSelectRecipient)
          TextButton(
            onPressed: _bindSelectedGateway,
            child: Text(PaymentMethodStrings.text('addGatewayToForm')),
          ),
        if (_cardConfigured && _paymentConnections.length > 1)
          TextButton(
            onPressed: () {
              setState(() {
                _paymentConnections.remove(_providerId);
                _paymentSelectionChanged = true;
              });
              if (!_onlinePaymentsVisible) {
                final next =
                    _configuredProviders.firstOrNull ??
                    _availableProviders.firstOrNull;
                if (next != null) _selectPaymentProvider(next.connector.id);
              }
            },
            child: Text(PaymentMethodStrings.text('removeGatewayFromForm')),
          ),
        if (canConnect && provider != null)
          TextButton(
            onPressed: () =>
                pushRootPath(context.router.root, provider.settingsPath(unit)),
            child: Text(PaymentMethodStrings.text('setupGateway')),
          ),
      ],
    ];
  }

  int? get _customDeadlineSeconds {
    final days = int.tryParse(_deadlineDaysController.text);
    if (days == null || days < 0) return null;
    final savedDuration = _form!.definition.deadlineDurationSeconds;
    if (savedDuration != null && (savedDuration / 86400).round() == days) {
      return savedDuration;
    }
    return days * 86400;
  }

  String get _bankDeadlineSummary {
    final customSeconds = _customDeadlineSeconds;
    if (_deadlineMode == 'none' ||
        (_deadlineMode == 'inherit' &&
            _formFeature.paymentDeadlineMode == 'none')) {
      return PaymentMethodStrings.text('deadlineNone');
    }
    if (_deadlineMode == 'custom') {
      return customSeconds == null
          ? FormStrings.invalidPaymentDeadline
          : FormStrings.customPaymentDeadline(customSeconds / 86400);
    }
    return FormStrings.inheritedPaymentDeadline(
      (_formFeature.deadlineDurationSeconds ??
              FormPaymentTiming.defaultDeadline) /
          FormPaymentTiming.secondsPerDay,
    );
  }

  Widget _buildPaymentSummary(BuildContext context) {
    final currencies = formBankTransferCurrencies(_form!);
    final hasPaidProducts = currencies.isNotEmpty;
    final configuredProviders = _configuredProviders;
    final method = switch (_paymentMethod) {
      FormPaymentMethod.bank => PaymentMethodStrings.text('bank'),
      FormPaymentMethod.online => PaymentMethodStrings.text('onlineGateway'),
      FormPaymentMethod.both => PaymentMethodStrings.text('bothMethods'),
      FormPaymentMethod.cash => PaymentMethodStrings.text('cash'),
      null =>
        hasPaidProducts ? PaymentMethodStrings.text('noMethodSelected') : null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          FormStrings.paymentDetailsTitle,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 4),
        if (!hasPaidProducts) Text(FormStrings.noPaidProducts),
        if (method != null)
          Text(method, style: Theme.of(context).textTheme.titleMedium),
        if (_cashEnabled)
          Text(
            _cashInstructionsController.text.trim().isEmpty
                ? PaymentMethodStrings.text('cashInstructionsDefault')
                : _cashInstructionsController.text.trim(),
          ),
        if (_cashEnabled)
          Text(PaymentMethodStrings.text('cashDeadlineHelp'))
        else if (_bankEnabled)
          Text(_bankDeadlineSummary),
        if (_bankEnabled && hasPaidProducts) ...[
          if (!_methodAllowed('bank'))
            Text(FormStrings.methodDisabled(PaymentMethodStrings.text('bank'))),
          const SizedBox(height: 8),
          _buildBankSummary(context),
        ],
        if (_cashEnabled && hasPaidProducts && !_methodAllowed('cash'))
          Text(FormStrings.methodDisabled(PaymentMethodStrings.text('cash'))),
        if (_hasGateway && hasPaidProducts) ...[
          for (final provider in configuredProviders)
            Text(
              _providerAllowed(provider) || provider == _provider
                  ? PaymentMethodStrings.gateway(provider.name)
                  : FormStrings.methodDisabled(provider.name),
            ),
          Text(FormStrings.cardPaymentAtCheckout),
          if (_form!.definition.payments != null)
            Text(
              PaymentMethodStrings.reservation(
                FormPaymentOptions.fromJson(_form!.definition.payments)
                    .reservationSeconds,
              ),
            ),
          if (_cardConfigured) ...[
            if (configuredProviders.length > 1 && _provider != null)
              Text(
                _provider!.name,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            _buildRecipientStatus(context, configured: true),
          ],
        ],
        if (_canEdit && !_bankEnabled && _hasGateway)
          TextButton.icon(
            onPressed: _reviewingPaymentTemplates
                ? null
                : _reviewPaymentTemplates,
            icon: const Icon(Icons.mark_email_read_outlined),
            label: Text(PaymentMethodStrings.text('policyTemplateReview')),
          ),
        if (_canEdit)
          FormSettingsSection(
            key: _paymentMethodKey,
            title: FormStrings.changePaymentMethod,
            controller: _paymentMethodSection,
            onExpansionChanged: (expanded) {
              _changed();
              if (expanded) _loadRecipientIfNeeded();
            },
            children: _paymentMethodSettings(context),
          ),
        if (_bankEnabled)
          FormSettingsSection(
            title: FormStrings.transferDetails,
            controller: _transferSection,
            children: [
              ..._bankAccountSettings(context),
              const SizedBox(height: 16),
              ..._deadlineSettings(),
              const SizedBox(height: 16),
              ..._transferReferenceSettings(),
            ],
          ),
      ],
    );
  }

  bool _methodAllowed(String id) =>
      (_form?.paymentMethodPolicy?['methods'] as Map?)?[id]?['policyEnabled'] ==
      true;

  @override
  Widget build(BuildContext context) => NavigationDraftBoundary(
    isDirty: () => _hasChanges,
    child: _buildContent(context),
  );

  Widget _buildFormIdentity(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextFormField(
        enabled: _canEdit,
        controller: _titleController,
        minLines: 1,
        maxLines: 2,
        textInputAction: TextInputAction.done,
        inputFormatters: [FilteringTextInputFormatter.singleLineFormatter],
        decoration: InputDecoration(
          labelText: FormStrings.labelFormTitle,
          border: const OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FormAvailabilityStatus(form: _form!),
          if (widget.onOpenEditor != null)
            TextButton(
              onPressed: widget.onOpenEditor,
              child: Text(FormStrings.openFormTab),
            ),
        ],
      ),
      const SizedBox(height: 12),
      PublicLink(
        link: _linkController.text,
        savedLink: _savedLink,
        showOpenAction: true,
      ),
      FormSettingsSection(
        title: FormStrings.publicLinkSettings,
        controller: _publicLinkSection,
        children: [
          if (_canEdit)
            TextFormField(
              key: _linkField,
              focusNode: _linkFocus,
              controller: _linkController,
              validator: _validateLink,
              autovalidateMode: AutovalidateMode.onUserInteraction,
              decoration: InputDecoration(
                labelText: FormStrings.labelFormLink,
                errorText: _linkError,
                helperText: FormStrings.publicLinkHistoryHelp,
                helperMaxLines: 6,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) {
                if (_linkError != null) setState(() => _linkError = null);
              },
            ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FormEmbedAction(
              savedLink: _savedLink,
              onOpenAppearance: _savedLink == null
                  ? null
                  : () => context.tabsRouter.navigate(const FormDesignRoute()),
            ),
          ),
        ],
      ),
    ],
  );

  List<Widget> _deadlineSettings() => [
    DropdownButtonFormField<String>(
      key: const ValueKey('form-payment-deadline-mode'),
      initialValue: _cashEnabled ? 'none' : _deadlineMode,
      isExpanded: true,
      decoration: InputDecoration(labelText: FormStrings.paymentDeadlineLabel),
      items: [
        for (final mode in ['inherit', 'custom', 'none'])
          DropdownMenuItem(
            value: mode,
            child: Text(
              PaymentMethodStrings.text(
                {
                  'inherit': 'deadlineInherit',
                  'custom': 'deadlineCustom',
                  'none': 'deadlineNone',
                }[mode]!,
              ),
            ),
          ),
      ],
      onChanged: !_canEdit || _cashEnabled
          ? null
          : (mode) => setState(() {
              _deadlineMode = mode!;
              _paymentSelectionChanged = true;
            }),
    ),
    if (!_cashEnabled && _deadlineMode == 'custom') ...[
      const SizedBox(height: 16),
      TextFormField(
        key: _deadlineField,
        focusNode: _deadlineFocus,
        enabled: _canEdit,
        controller: _deadlineDaysController,
        onChanged: (_) => setState(() => _paymentSelectionChanged = true),
        validator: (_) =>
            _deadlineMode == 'custom' && _customDeadlineSeconds == null
            ? CommonStrings.fieldCannotBeEmpty
            : null,
        decoration: InputDecoration(
          labelText: FormStrings.labelDeadlineDays,
          suffixIcon: IconButton(
            tooltip: FormStrings.inheritDays(
              (_formFeature.deadlineDurationSeconds ?? 604800) / 86400,
            ),
            icon: const Icon(Icons.restore),
            onPressed: !_canEdit
                ? null
                : () => setState(() {
                    _deadlineMode = 'inherit';
                    _paymentSelectionChanged = true;
                  }),
          ),
          border: const OutlineInputBorder(),
          helperText: FormStrings.inheritDays(
            (_formFeature.deadlineDurationSeconds ?? 604800) / 86400,
          ),
          helperMaxLines: 5,
        ),
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      ),
    ],
  ];

  List<Widget> _transferReferenceSettings() => [
    FormVariableSymbolSettings(
      policyKey: _symbolPolicyField,
      startingNumberKey: _startingNumberField,
      policyFocus: _symbolPolicyFocus,
      startingNumberFocus: _startingNumberFocus,
      value: {
        FormDefinition.metaType: _variableSymbolType,
        FormDefinition.metaStartingNumber: int.tryParse(
          _startingNumberController.text,
        ),
      },
      enabled: _canEdit,
      onChanged: (value) => setState(() {
        _variableSymbolType = value[FormDefinition.metaType] as String;
        _startingNumberController.text =
            '${value[FormDefinition.metaStartingNumber] ?? ''}';
      }),
    ),
    const SizedBox(height: 16),
    DropdownButtonFormField<String>(
      isExpanded: true,
      value: _paymentMessageType,
      decoration: InputDecoration(
        labelText: FormStrings.labelPaymentMessage,
        border: const OutlineInputBorder(),
      ),
      items: [
        DropdownMenuItem(
          value: 'name_surname',
          child: Text(FormStrings.msgTypeNameSurname),
        ),
        DropdownMenuItem(value: 'none', child: Text(FormStrings.msgTypeNone)),
        DropdownMenuItem(
          value: 'occasion_title',
          child: Text(FormStrings.msgTypeOccasionTitle),
        ),
      ],
      onChanged: _canEdit
          ? (value) {
              if (value != null) {
                setState(() {
                  _paymentMessageType = value;
                });
              }
            }
          : null,
    ),
  ];

  bool get _defaultReminders => _formFeature.reminderIsEnabled ?? true;
  bool get _remindersEnabled => _reminderMode == 'inherit'
      ? _defaultReminders
      : _reminderMode == 'enabled';

  FormPaymentTiming get _paymentTiming {
    final rawLead = _reminderDaysController.text;
    final validLead = _validateReminder(rawLead) == null;
    final days = validLead ? DecimalInput.tryParse(rawLead) : null;
    final seconds = days == null
        ? null
        : days * FormPaymentTiming.secondsPerDay;
    return FormPaymentTiming.resolve(
      occasion: _formFeature,
      deadlineMode: _deadlineMode,
      deadlineOverride: _customDeadlineSeconds,
      bankPayment: _bankEnabled && !_cashEnabled,
      reminderEnabledOverride: _reminderMode == 'inherit'
          ? null
          : _reminderMode == 'enabled',
      reminderLeadOverride: seconds?.isFinite == true ? seconds!.round() : null,
      validReminderLead: validLead && (seconds?.isFinite ?? true),
    );
  }

  TabsRouter? _occasionSettingsRouter(BuildContext context) {
    if (!RightsService.hasCapability(
      AuthorizationCapabilities.navigationOccasionSettings,
    )) {
      return null;
    }
    RoutingController? router = context
        .dependOnInheritedWidgetOfExactType<RouterScope>()
        ?.controller;
    while (router != null) {
      if (router is TabsRouter &&
          router.routeData.name == ReservationsTabsRoute.name) {
        return router;
      }
      router = router.parent<RoutingController>();
    }
    return null;
  }

  Widget _buildCustomerEmailSettings(BuildContext context) {
    final defaultReminders = _defaultReminders;
    final timing = _paymentTiming;
    final settingsRouter = _occasionSettingsRouter(context);
    final lead = timing.reminderSeconds;
    final reminderSummary = !_remindersEnabled
        ? FormStrings.reminderSummaryOff
        : _reminderMode == 'inherit'
        ? FormStrings.reminderSummaryInherited
        : FormStrings.reminderSummaryOn;
    return ListenableBuilder(
      listenable: _customerEmailSection,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FormSettingsSection(
            title: FormStrings.customerEmails,
            controller: _customerEmailSection,
            summary: [
              reminderSummary,
              if (_bankEnabled &&
                  timing.remindersEnabled &&
                  timing.deadlineSeconds != null &&
                  lead != null)
                FormStrings.paymentReminderTiming(
                  lead / FormPaymentTiming.secondsPerDay,
                  inherited: timing.reminderLeadInherited,
                ),
              if (_bankEnabled)
                FormStrings.paymentQrSummary(_showPaymentQrInEmail),
            ].join(' · '),
            children: [
              DropdownButtonFormField<String>(
                value: _reminderMode,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: FormStrings.labelEnableReminders,
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'inherit',
                    child: Text(FormStrings.inheritReminder(defaultReminders)),
                  ),
                  DropdownMenuItem(
                    value: 'enabled',
                    child: Text(FormStrings.remindersOn),
                  ),
                  DropdownMenuItem(
                    value: 'disabled',
                    child: Text(FormStrings.remindersOff),
                  ),
                ],
                onChanged: _canEdit
                    ? (value) => setState(() => _reminderMode = value!)
                    : null,
              ),
              if (_remindersEnabled ||
                  _validateReminder(_reminderDaysController.text) != null) ...[
                const SizedBox(height: 24),
                TextFormField(
                  key: _reminderField,
                  focusNode: _reminderFocus,
                  enabled: _canEdit,
                  controller: _reminderDaysController,
                  decoration: InputDecoration(
                    labelText: FormStrings.labelReminderInterval,
                    border: const OutlineInputBorder(),
                    helperText: FormStrings.inheritDays(
                      (_formFeature.reminderIntervalSeconds ?? 86400) / 86400,
                    ),
                    helperMaxLines: 4,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  validator: _validateReminder,
                ),
              ],

              if (settingsRouter != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () => openOccasionFeatureSettings(
                      context,
                      FeatureConstants.form,
                      tabsRouter: settingsRouter,
                    ),
                    icon: const Icon(Icons.tune, size: 18),
                    label: Text(FormStrings.openOccasionPaymentDefaults),
                  ),
                ),
              const SizedBox(height: 16),
              Text(
                FormStrings.helperCommunicationTone,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 24),
              DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: _communicationTone,
                decoration: InputDecoration(
                  labelText: FormStrings.labelCommunicationTone,
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'inherit',
                    child: Text(
                      FormStrings.toneInherit(
                        _unitTone == 'informal'
                            ? FormStrings.toneInformal
                            : FormStrings.toneFormal,
                      ),
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'formal',
                    child: Text(FormStrings.toneFormal),
                  ),
                  DropdownMenuItem(
                    value: 'informal',
                    child: Text(FormStrings.toneInformal),
                  ),
                ],
                onChanged: _canEdit
                    ? (value) {
                        if (value != null) {
                          setState(() {
                            _communicationTone = value;
                          });
                        }
                      }
                    : null,
              ),

              if (_bankEnabled) ...[
                const SizedBox(height: 16),
                PaymentQrEmailSetting(
                  value: _showPaymentQrInEmail,
                  onChanged: _canEdit
                      ? (value) => setState(() => _showPaymentQrInEmail = value)
                      : null,
                ),
              ],
            ],
          ),
          if (!_customerEmailSection.isExpanded && timing.reminderIsImmediate)
            const ImmediatePaymentReminderNotice(),
        ],
      ),
    );
  }

  Future<void> _exportNewsletter(int formId) async {
    setState(() => _exportingNewsletter = true);
    try {
      await ExceptionHandler.guardVoid(
        context,
        futureFunction: () async {
          final rows = <String>['email,consented_at'];
          final emails = <String>{};
          var after = 0;
          while (mounted) {
            final page = await Supabase.instance.client.rpc<List<dynamic>>(
              'get_form_newsletter_contacts',
              params: {'p_form': formId, 'p_after': after},
            );
            for (final contact in page) {
              final email = contact['email'] as String;
              if (emails.add(email.toLowerCase())) {
                final safeEmail = RegExp(r'^[=+@\-\s]').hasMatch(email)
                    ? "'$email"
                    : email;
                final escaped = safeEmail.replaceAll('"', '""');
                rows.add('"$escaped",${contact['consented_at']}');
              }
            }
            if (page.length < 250) break;
            after = page.last['order_id'] as int;
          }
          if (!mounted || _form?.definition.id != formId) return;
          await FileSaver.instance.saveFile(
            name: 'newsletter-$formId',
            bytes: Uint8List.fromList(utf8.encode(rows.join('\r\n'))),
            fileExtension: 'csv',
            mimeType: MimeType.csv,
          );
        },
      );
    } finally {
      if (mounted) setState(() => _exportingNewsletter = false);
    }
  }

  bool get _newsletterCollectionAvailable {
    final occasion = RightsService.currentOccasion();
    return occasion != null &&
        occasion.id == _form?.definition.occasionId &&
        FeatureService.isFeatureEnabled(
          FeatureConstants.newsletterCollection,
          features: occasion.features,
        );
  }

  Widget _buildNewsletterSettings() {
    final definition = _form!.definition;
    final id = definition.id;
    return FormSettingsSection(
      title: FormStrings.newsletter('title'),
      controller: _newsletterSection,
      children: [
        if (_newsletterCollectionAvailable &&
            definition.occasionId != null &&
            RightsService.hasCapability(
              AuthorizationCapabilities.unitLegalProfileWrite,
            ) &&
            RightsService.hasCapability(AuthorizationCapabilities.ordersRead))
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton(
              onPressed: () => showNewsletterCampaigns(
                context,
                occasionId: definition.occasionId!,
                initialFormId: definition.id,
                openFormsLabel: FormStrings.formSettingsTitle,
                openForms: () async {
                  if (mounted) _newsletterSection.expand();
                },
              ),
              child: Text(newsletterText('title')),
            ),
          ),
        if (_newsletterCollectionAvailable)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(FormStrings.newsletter('enabled')),
            subtitle: Text(FormStrings.newsletter('help')),
            value: _newsletterEnabled,
            onChanged: _canEdit
                ? (value) => setState(() => _newsletterEnabled = value)
                : null,
          ),
        if (_newsletterCollectionAvailable && _newsletterEnabled)
          TextFormField(
            key: _newsletterPrivacyField,
            focusNode: _newsletterPrivacyFocus,
            controller: _newsletterPrivacyController,
            enabled: _canEdit,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: FormStrings.newsletter('privacyUrl'),
            ),
            onChanged: (_) => _changed(),
            validator: (value) =>
                FormMetadata.isNewsletterPrivacyUrl(value?.trim())
                ? null
                : FormStrings.newsletter('invalidUrl'),
          ),
        if (id != null &&
            definition.data?.containsKey(FormMetadata.metaNewsletter) == true &&
            RightsService.hasCapability(
              AuthorizationCapabilities.participantsContactsRead,
            ))
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton(
              onPressed: _exportingNewsletter
                  ? null
                  : () => _exportNewsletter(id),
              child: Text(FormStrings.newsletter('export')),
            ),
          ),
      ],
    );
  }

  Widget _buildMeasurementSettings(BuildContext context) => FormSettingsSection(
    title: FormStrings.measurementTitle,
    children: [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(FormStrings.measurementEnabled),
        subtitle: Text(FormStrings.measurementFormHelp),
        value: _measurementEnabled,
        onChanged: _canEdit && _canManageMeasurement
            ? (value) => setState(() => _measurementEnabled = value)
            : null,
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(FormStrings.purchaseTiming),
        subtitle: Text(FormStrings.purchaseTimingHelp),
      ),
      const SizedBox(height: 16),
      Text(
        FormStrings.measurementBrowserChannel,
        style: Theme.of(context).textTheme.titleSmall,
      ),
      for (final message in _measurementStatusMessages)
        _measurementStatusRow(context, message),
      if (_metaCapiEnabled && _measurementEnabled)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(FormStrings.measurementMetaCapiHelp),
        ),
      const SizedBox(height: 8),
      if (RightsService.currentUnit()?.id != null &&
          RightsService.hasCapability(
            AuthorizationCapabilities.unitSettingsWrite,
          ))
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.tune, size: 18),
            label: Text(FormStrings.measurementOpenUnitSettings),
            onPressed: () => pushRootPath(
              context.router.root,
              '/unit/${RightsService.currentUnit()!.id}/edit/settings',
            ),
          ),
        )
      else
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            FormStrings.measurementAskUnitManager,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
    ],
  );

  Widget _buildContent(BuildContext context) {
    final form = _form;
    return Scaffold(
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : form == null
          ? Center(child: Text(FormStrings.formNotFound))
          : Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: StylesConfig.formMaxWidth,
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: AbsorbPointer(
                    absorbing: _saving,
                    child: ExcludeFocus(
                      excluding: _saving,
                      child: Form(
                        key: _formKey,
                        child: Column(
                          key: ObjectKey(form),
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildFormIdentity(context),
                            const Divider(),
                            const SizedBox(height: 12),
                            _buildPaymentSummary(context),
                            const Divider(),
                            if (form.definition.occasionId != null &&
                                form.definition.id != null)
                              CancellationPolicySettings(
                                unit: _paymentUnitId,
                                occasion: form.definition.occasionId!,
                                form: form.definition.id!,
                                title: form.definition.title,
                              ),
                            _buildCustomerEmailSettings(context),
                            if (_newsletterCollectionAvailable ||
                                form.definition.data?.containsKey(
                                      FormMetadata.metaNewsletter,
                                    ) ==
                                    true)
                              _buildNewsletterSettings(),
                            CustomerSelfServiceSettings(
                              form: form,
                              canEdit: _canEdit,
                              onChanged: _changed,
                            ),
                            if (_showMeasurement)
                              _buildMeasurementSettings(context),
                            const SizedBox(height: 24),
                            if (RightsService.hasCapability(
                              AuthorizationCapabilities.formsWrite,
                            ))
                              Center(
                                child: Tooltip(
                                  message: (_form?.definition.canDelete ?? true)
                                      ? ""
                                      : FormStrings
                                            .cannotDeleteFormWithResponses,
                                  child: TextButton(
                                    onPressed:
                                        (_form?.definition.canDelete ?? true)
                                        ? () => _confirmDelete(context)
                                        : null,
                                    child: Text(
                                      FormStrings.deleteFormTitle,
                                      style: TextStyle(
                                        color:
                                            (_form?.definition.canDelete ??
                                                true)
                                            ? ThemeConfig.redColor(context)
                                            : Colors.grey,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            const SizedBox(height: 24),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
      bottomNavigationBar: EditorActionBar(
        hasChanges: _hasChanges,
        enabled: _canEdit && !_saving,
        onDiscard: _cancelEdit,
        onSave: () => _saveChanges(context),
      ),
    );
  }
}
