import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/email_templates.dart';

import '../html/template_authoring.dart';
import 'email_template_model.dart';
import 'email_templates_strings.dart';
import 'email_preview_html.dart';
import '../ticket_layout/views/ticket_email_preview.dart';
import '../ticket_layout/ticket_delivery_strings.dart';

class EmailAuthoringProvider extends TemplateAuthoringProvider {
  EmailAuthoringProvider(
    this.template, {
    required this.field,
    this.scenario,
    this.sampleValues = const {},
  });
  final EmailTemplateModel template;
  final Map<String, String> sampleValues;
  bool inlineTicketsEnabled = false;
  Set<TicketWalletProvider> walletProviders = const {};
  bool get walletTicketsEnabled => walletProviders.isNotEmpty;
  bool includesPdfTickets = false;
  List<EmailTemplateSub> get _subs => template.substitutions.where((sub) {
    if (sub.code == 'tickets' && !inlineTicketsEnabled && !walletTicketsEnabled)
      return false;
    final defaults = scenario?.contextDefaults;
    if (defaults == null || !defaults.containsKey('preview_payment_method'))
      return true;
    final bankCollection =
        defaults['preview_payment_method'] == 'bank' &&
        defaults['preview_collection_allowed'] == 'true';
    if (const {
      'accountNumber',
      'iban',
      'bankCode',
      'bankName',
      'variableSymbol',
      'specificSymbol',
      'constantSymbol',
      'qrPayment',
      'qrCode',
    }.contains(sub.code))
      return bankCollection;
    if (sub.code == 'paymentAction')
      return defaults['preview_collection_allowed'] == 'true';
    return true;
  }).toList();
  final EmailTargetField field;
  EmailPreviewScenario? scenario;
  WidgetBuilder? footerBuilder;
  WidgetBuilder? headerBuilder;
  Listenable? previewChanges;
  Uint8List? Function(String)? imageBytesResolver;
  EmailAuthoringCompletion? Function()? completion;
  @override
  Widget? header(BuildContext context) => headerBuilder?.call(context);
  VoidCallback? onSelectionChanged;
  @override
  void selectionChanged() => onSelectionChanged?.call();
  @override
  Widget? footer(BuildContext context) => footerBuilder?.call(context);
  @override
  bool get singleLine => field == EmailTargetField.subject;
  @override
  TextStyle get textStyle => emailContentTextStyle;
  @override
  Set<String> get codes => _subs.map((s) => s.code).toSet();
  String _label(EmailTemplateSub sub) {
    final code = sub.code;
    if (code == 'buyerNoticeHeading') return sub.description;
    if (const {
      'fullOrder',
      'orderCommunication',
      'balanceReasoning',
      'paymentDetails',
      'changeOverview',
      'cancellationSettlement',
      'platformLinks',
      'appLinks',
    }.contains(code))
      return 'EmailTemplates.authoring.labels.$code'.tr();
    if (code == 'orderSymbol')
      return 'EmailTemplates.authoring.labels.orderSymbol'.tr();
    const aliases = {
      'participant_count': 'participantCount',
      'manage_waitlist_url': 'manageWaitlistUrl',
      'manage_waitlist_button': 'manageWaitlistButton',
      'offered_count': 'offeredCount',
      'offer_expires_at': 'offerExpiresAt',
      'offer_url': 'offerUrl',
      'offer_button': 'offerButton',
      'participant_phrase': 'participantCount',
      'offered_places': 'offeredCount',
      'order_overview_url': 'orderOverviewUrl',
      'order_overview_button': 'orderOverviewButton',
    };
    final key = 'EmailTemplates.subs.${aliases[code] ?? code}';
    final value = key.tr();
    return value == key ? sub.description : value;
  }

  @override
  TemplateAuthoringEntry? entry(String code) {
    final sub = _subs.where((s) => s.code == code).firstOrNull;
    if (sub == null) return null;
    final rich =
        sub.kind == EmailValueKind.richInline ||
        sub.kind == EmailValueKind.richBlock ||
        (!singleLine && sub.definition.bodyBlock);
    return TemplateAuthoringEntry(
      code: code,
      label: _label(sub),
      description: sub.description,
      rich: rich,
      repeatable: sub.definition.repeatable,
      example: rich
          ? sub.description
          : scenario?.values[code] ?? sampleValues[code] ?? sub.defaultValue,
      block: !singleLine && sub.definition.bodyBlock,
      url: sub.kind == EmailValueKind.url,
    );
  }

  @override
  List<TemplateAuthoringEntry> search(String query, Map<String, int> usage) =>
      EmailTemplateRules.rank(
        _subs,
        definition: (s) => s.definition,
        label: _label,
        query: query,
        usage: usage,
        field: field,
      ).map((s) => entry(s.code)!).toList();
  @override
  bool canTrigger(
    String text,
    int offset, {
    bool inLink = false,
    bool inCode = false,
    bool composing = false,
  }) => EmailTemplateRules.canTrigger(
    text,
    offset,
    inLink: inLink,
    inCode: inCode,
    composing: composing,
  );
  @override
  bool canInsert(
    String text,
    int offset, {
    bool inLink = false,
    bool inCode = false,
    bool composing = false,
  }) => EmailTemplateRules.canInsert(
    text,
    offset,
    inLink: inLink,
    inCode: inCode,
    composing: composing,
  );
  @override
  String get helper => EmailTemplatesStrings.authoringHint;
  @override
  String get insertLabel => EmailTemplatesStrings.insertVariable;
  @override
  String get emptyLabel => EmailTemplatesStrings.noVariable;
  @override
  String get usedLabel => EmailTemplatesStrings.alreadyUsed;
  @override
  String get sampleLabel => EmailTemplatesStrings.sampleData;
  @override
  String get recommendedLabel => EmailTemplatesStrings.recommended;
  @override
  String get usedBlocksLabel => EmailTemplatesStrings.usedBlocks;
  @override
  String get uniqueUsedLabel => EmailTemplatesStrings.uniqueAlreadyUsed;
  @override
  String get unsupportedLabel => EmailTemplatesStrings.unknownVariable;
  @override
  String get tokenLabel => EmailTemplatesStrings.variable;
  @override
  Widget? preview(
    BuildContext context,
    String code, {
    ValueGetter<int>? occurrence,
    String Function(String)? wrapHtml,
  }) {
    Widget render() {
      if (code == 'tickets') {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (inlineTicketsEnabled)
              TicketEmailPreview.inlineSample(
                count: 1,
                includesPdf: includesPdfTickets,
              ),
            if (walletTicketsEnabled)
              TicketEmailPreview.walletSample(
                count: 1,
                providers: walletProviders,
                language: scenario?.locale ?? 'en',
              ),
          ],
        );
      }
      final value =
          completion?.call()?.forToken(code, occurrence?.call() ?? 0) ??
          scenario?.values[code];
      return value == null
          ? Text(EmailTemplatesStrings.previewUnavailable)
          : EmailPreviewHtml(
              imageBytesResolver: imageBytesResolver,
              paymentQrSample: scenario?.paymentQrSample,
              html:
                  scenario?.richCodes.contains(code) == false &&
                      wrapHtml != null
                  ? wrapHtml(value)
                  : value,
            );
    }

    return previewChanges == null
        ? render()
        : ListenableBuilder(
            listenable: previewChanges!,
            builder: (context, child) => render(),
          );
  }
}
