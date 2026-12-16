import 'email_template_rules.dart';
import 'email_variables.dart';
import 'email_preview_context.dart';

class EmailRequiredLink {
  final String url, html, companionHtml, companionMarker;
  const EmailRequiredLink({
    required this.url,
    required this.html,
    this.companionHtml = '',
    this.companionMarker = '',
  });
  factory EmailRequiredLink.fromJson(Map<String, dynamic> json) =>
      EmailRequiredLink(
        url: json['url'] as String,
        html: json['html'] as String,
        companionHtml: json['companionHtml'] as String? ?? '',
        companionMarker: json['companionMarker'] as String? ?? '',
      );
}

const emailPaymentActionSlot = '<!--festapp-payment-action-->';
const emailPreviewPaymentQrSource = 'cid:festapp-preview-payment';
const _emailPaymentQrSlot = '<!--festapp-payment-qr-->';
final _overviewChangesParagraph = RegExp(
  r'<p data-festapp-order-changes="1"[^>]*>[^<]*</p>',
);
String _withoutOverviewChanges(String html) =>
    html.replaceAll(_overviewChangesParagraph, '');

const emailOverviewSlot = '<!-- customer-order-overview-link -->';
String escapeEmailHtml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('"', '&quot;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll("'", '&#39;');

/// Mirrors the production pure finalizer; shared fixtures assert parity.
String completeEmailContent(
  String html,
  List<EmailRequiredLink> links, [
  String? wrapperHtml,
  String paymentAction = '',
]) => _completeEmailContent(_wrapEmailContent(html, wrapperHtml), links, paymentAction: paymentAction);

String? _usableEmailWrapper(String? html) =>
    html != null && html.contains('{{content}}') ? html : null;

String _wrapEmailContent(String content, String? wrapperHtml) =>
    _usableEmailWrapper(wrapperHtml)?.replaceFirst('{{content}}', content) ?? content;

bool _missingRequiredLink(String html, EmailRequiredLink link) =>
    link.url.isNotEmpty &&
    !html.contains('href="${escapeEmailHtml(link.url)}"');

String _completeEmailContent(
  String html,
  List<EmailRequiredLink> links, {
  void Function(int offset, String html, int replacedLength)? onInsertion,
  String paymentAction = '',
  String paymentQrHtml = '',
  List<String> paymentDetails = const [],
  void Function(int offset, String html)? onQrAfterDetails,
}) {
  html = html.replaceAll('{{paymentAction}}', emailPaymentActionSlot);
  if (html.contains(emailPaymentActionSlot)) {
    if (paymentAction.isNotEmpty && !html.contains(paymentAction)) {
      onInsertion?.call(html.indexOf(emailPaymentActionSlot), paymentAction, emailPaymentActionSlot.length);
      html = html.replaceFirst(emailPaymentActionSlot, paymentAction);
    }
    while (html.contains(emailPaymentActionSlot)) {
      onInsertion?.call(html.indexOf(emailPaymentActionSlot), '', emailPaymentActionSlot.length);
      html = html.replaceFirst(emailPaymentActionSlot, '');
    }
  }
  if (paymentQrHtml.isNotEmpty) {
    final details = [paymentAction, ...paymentDetails]
        .where((value) => value.isNotEmpty && html.contains(value))
        .firstOrNull;
    if (details != null) {
      final offset = html.indexOf(details) + details.length;
      onQrAfterDetails?.call(offset, paymentQrHtml);
      html = html.replaceRange(offset, offset, paymentQrHtml);
    } else {
      final slot = html.indexOf(_emailPaymentQrSlot);
      if (slot >= 0) {
        onInsertion?.call(slot, paymentQrHtml, _emailPaymentQrSlot.length);
        html = html.replaceRange(slot, slot + _emailPaymentQrSlot.length, paymentQrHtml);
      } else {
        onInsertion?.call(html.length, paymentQrHtml, 0);
        html += paymentQrHtml;
      }
    }
    while (html.contains(_emailPaymentQrSlot)) {
      final slot = html.indexOf(_emailPaymentQrSlot);
      onInsertion?.call(slot, '', _emailPaymentQrSlot.length);
      html = html.replaceFirst(_emailPaymentQrSlot, '');
    }
  }
  for (final link in links) {
    final anchor = html.indexOf('href="${escapeEmailHtml(link.url)}"');
    if (anchor >= 0 && link.companionHtml.isNotEmpty &&
        link.companionMarker.isNotEmpty && !html.contains(link.companionMarker)) {
      final start = html.lastIndexOf('<a', anchor);
      if (start >= 0) {
        onInsertion?.call(start, link.companionHtml, 0);
        html = html.replaceRange(start, start, link.companionHtml);
      }
    }
    if (!_missingRequiredLink(html, link)) continue;
    if (html.contains(emailOverviewSlot)) {
      onInsertion?.call(
        html.indexOf(emailOverviewSlot),
        link.html,
        emailOverviewSlot.length,
      );
      html = html.replaceFirst(emailOverviewSlot, link.html);
    }
  }
  return html.replaceAll(emailOverviewSlot, '');
}

/// Read-only presentation of delivery's automatic additions in editor order.
class EmailAuthoringCompletion {
  final Map<String, List<String>> tokenHtml;
  final String leadingHtml, trailingHtml;
  const EmailAuthoringCompletion({
    required this.tokenHtml,
    required this.leadingHtml,
    required this.trailingHtml,
  });
  String? forToken(String code, int occurrence) {
    final values = tokenHtml[code];
    return values != null && occurrence < values.length
        ? values[occurrence]
        : null;
  }
}

class _PreviewTokenSpan {
  final String code;
  int start, end;
  String html;
  _PreviewTokenSpan(this.code, this.start, this.end, this.html);
}

class _AuthoringCompletionCapture {
  final spans = <_PreviewTokenSpan>[];
  final leading = StringBuffer(), trailing = StringBuffer();
  int bodyStart = 0;
  void insert(
    int offset,
    String html,
    int replacedLength, {
    bool afterDetails = false,
  }) {
    final owner = spans
        .where((s) => afterDetails
            ? offset > s.start && offset <= s.end
            : offset >= s.start && offset < s.end)
        .firstOrNull;
    if (owner != null) {
      final local = offset - owner.start;
      owner.html = owner.html.replaceRange(local, local + replacedLength, html);
    } else {
      (offset < bodyStart ? leading : trailing).write(html);
    }
    final delta = html.length - replacedLength;
    for (final span in spans) {
      if (span == owner) {
        span.end += delta;
      } else if (span.start >= offset) {
        span.start += delta;
        span.end += delta;
      }
    }
    if (offset < bodyStart) bodyStart += delta;
  }

  EmailAuthoringCompletion finish() {
    final values = <String, List<String>>{};
    for (final span in spans) {
      values
          .putIfAbsent(span.code, () => [])
          .add(span.html.replaceAll(emailOverviewSlot, ''));
    }
    return EmailAuthoringCompletion(
      tokenHtml: values,
      leadingHtml: leading.toString(),
      trailingHtml: trailing.toString(),
    );
  }
}

class EmailPreviewScenario {
  final String templateCode, scenario, locale, tone;
  bool get isCancellationSettlement =>
      templateCode == 'TICKET_ORDER_STORNO' && scenario.startsWith('settlement-');

  final Map<String, String> values;
  final Set<String> richCodes;
  final Map<String, String> contextTemplates;
  final Map<String, String> applicationContextTemplates;
  final Map<String, String> singleApplicationTemplates;
  final Map<String, String> singleApplicationDefaults;
  final Map<String, String> contextDefaults;
  final List<EmailRequiredLink> requiredLinks;
  final String cancellationFallback;
  final String inlinePaymentQrHtml;
  final Map<String, Object>? paymentQrSample;
  const EmailPreviewScenario({
    required this.templateCode,
    required this.scenario,
    required this.locale,
    required this.tone,
    required this.values,
    required this.richCodes,
    this.contextTemplates = const {},
    this.applicationContextTemplates = const {},
    this.singleApplicationTemplates = const {},
    this.singleApplicationDefaults = const {},
    this.contextDefaults = const {},
    required this.requiredLinks,
    this.cancellationFallback = '',
    this.inlinePaymentQrHtml = '',
    this.paymentQrSample,
  });
  factory EmailPreviewScenario.fromJson(Map<String, dynamic> json) =>
      EmailPreviewScenario(
        singleApplicationTemplates: Map<String, String>.from(
          json['singleApplicationTemplates'] as Map? ?? const {},
        ),
        singleApplicationDefaults: Map<String, String>.from(
          json['singleApplicationDefaults'] as Map? ?? const {},
        ),
        applicationContextTemplates: Map<String, String>.from(
          json['applicationContextTemplates'] as Map? ?? const {},
        ),
        contextDefaults: Map<String, String>.from(
          json['contextDefaults'] as Map? ?? const {},
        ),
        contextTemplates: Map<String, String>.from(
          json['contextTemplates'] as Map? ?? const {},
        ),
        templateCode: json['templateCode'] as String,
        scenario: json['scenario'] as String,
        locale: json['locale'] as String,
        tone: json['tone'] as String,
        values: Map<String, String>.from(json['values'] as Map),
        richCodes: Set<String>.from(json['richCodes'] as List),
        cancellationFallback: json['cancellationFallback'] as String? ?? '',
        inlinePaymentQrHtml: json['inlinePaymentQrHtml'] as String? ?? '',
        requiredLinks: (json['requiredLinks'] as List)
            .map(
              (v) => EmailRequiredLink.fromJson(
                Map<String, dynamic>.from(v as Map),
              ),
            )
            .toList(),
      );

  /// The domain catalog owns availability, including legacy unknown tokens.
  EmailPreviewScenario restrictTo(Set<String> codes) => EmailPreviewScenario(
    templateCode: templateCode,
    scenario: scenario,
    locale: locale,
    tone: tone,
    values: {
      for (final entry in values.entries)
        if (codes.contains(entry.key)) entry.key: entry.value,
    },
    richCodes: richCodes.intersection(codes),
    contextDefaults: contextDefaults,
    singleApplicationDefaults: singleApplicationDefaults,
    singleApplicationTemplates: {
      for (final entry in singleApplicationTemplates.entries)
        if (codes.contains(entry.key)) entry.key: entry.value,
    },
    contextTemplates: {
      for (final entry in contextTemplates.entries)
        if (codes.contains(entry.key)) entry.key: entry.value,
    },
    applicationContextTemplates: {
      for (final entry in applicationContextTemplates.entries)
        if (codes.contains(entry.key)) entry.key: entry.value,
    },
    requiredLinks: requiredLinks,
    cancellationFallback: cancellationFallback,
    inlinePaymentQrHtml: inlinePaymentQrHtml,
    paymentQrSample: paymentQrSample,
  );

  EmailPreviewScenario withContext(EmailPreviewContext context) {
    final method = contextDefaults['preview_payment_method'];
    final collectsPayment = contextDefaults['preview_collection_allowed'] == 'true';
    final configuredMethod = context.paymentMethod;
    final incompatibleCollection = collectsPayment &&
        configuredMethod != null && method != configuredMethod;
    final bankCollection =
        method == 'bank' && collectsPayment && !incompatibleCollection;
    final bindings = {
      ...contextDefaults,
      if (context.singleApplication) ...singleApplicationDefaults,
      ...context.bindings(zero: scenario == 'zero', locale: locale),
      if (!bankCollection) 'preview_account_number': '',
      if (!bankCollection) 'preview_iban': '',
    };
    final result = Map<String, String>.from(values);
    if (result.containsKey('occasionTitle') &&
        context.occasionTitle?.isNotEmpty == true) {
      result['occasionTitle'] = context.occasionTitle!;
    }

    if (context.paymentAccount != null && bankCollection) {
      if (result.containsKey('accountNumber'))
        result['accountNumber'] = context.paymentAccount!.accountNumber;
      if (result.containsKey('iban'))
        result['iban'] = context.paymentAccount!.iban;
    }
    if (context.deadline != null && result.containsKey('deadline'))
      result['deadline'] = context.deadline!;
    if (context.deadline != null && result.containsKey('offer_expires_at'))
      result['offer_expires_at'] = '${context.deadline} 18:00';
    final templates = {
      ...contextTemplates,
      if (context.ticketsEnabled == false) ...applicationContextTemplates,
      if (context.singleApplication) ...singleApplicationTemplates,
    };
    String bind(String template) => template.replaceAllMapped(
        EmailTemplateRules.tokenPattern,
        (m) {
          if (!bindings.containsKey(m[1])) return m[0]!;
          final escaped = escapeEmailHtml(bindings[m[1]]!);
          // Preserve the renderer's copyable account markup and prevent mail
          // clients from turning a numeric account into a phone link.
          return m[1] == 'preview_account_number'
              ? escaped.replaceAllMapped(
                  RegExp(r'\d{1,3}'),
                  (digits) =>
                      '<span style="display: inline-block;">${digits[0]}</span>',
                )
              : escaped;
        },
      );
    for (final entry in templates.entries) {
      if (result.containsKey(entry.key)) result[entry.key] = bind(entry.value);
    }
    if ((context.products.isNotEmpty || context.singleApplication) &&
        result.containsKey('amount'))
      result['amount'] =
          bindings[templateCode == 'TICKET_ORDER_PAYMENT_DONE' &&
                  scenario == 'deposit'
              ? 'preview_deposit'
              : 'preview_total']!;

    if (!context.cancellationAvailable) {
      for (final code in richCodes) {
        final value = result[code];
        if (value != null) result[code] = _withoutOverviewChanges(value);
      }
    }
    final currency = bindings['preview_currency'];
    final total = double.tryParse(bindings['preview_total_number'] ?? '');
    final deposit = double.tryParse(bindings['preview_deposit_number'] ?? '');
    final amount = switch ((templateCode, scenario)) {
      ('TICKET_ORDER_CONFIRMATION', 'deposit') => deposit,
      ('TICKET_ORDER_PAYMENT_DONE', 'deposit') =>
        total == null || deposit == null ? null : total - deposit,
      _ => total,
    };
    final showQr = bankCollection &&
        inlinePaymentQrHtml.isNotEmpty &&
        context.inlinePaymentQr &&
        const {'CZK', 'EUR'}.contains(currency) &&
        amount != null && amount > 0;
    if (incompatibleCollection) {
      for (final code in [
        'paymentAction', 'balanceReasoning', 'paymentDetails', 'paymentMethodName',
        'accountNumber', 'iban', 'bankCode', 'bankName', 'variableSymbol',
        'specificSymbol', 'constantSymbol',
      ]) {
        if (result.containsKey(code)) result[code] = '';
      }
    }
    return EmailPreviewScenario(
      templateCode: templateCode,
      scenario: scenario,
      locale: locale,
      tone: tone,
      values: result,
      richCodes: richCodes,
      requiredLinks: context.cancellationAvailable
          ? requiredLinks
          : [
              for (final link in requiredLinks)
                EmailRequiredLink(
                  url: link.url,
                  html: _withoutOverviewChanges(link.html),
                ),
            ],
      cancellationFallback: bind(templates['cancellationFallback'] ?? cancellationFallback),
      inlinePaymentQrHtml: showQr ? inlinePaymentQrHtml : '',
      paymentQrSample: showQr
          ? {
              'title': bindings['preview_occasion'] ?? '',
              'amount': amount!,
              'currency': currency!,
              'locale': locale,
              'accountNumber': bindings['preview_account_number'] ?? '',
              'iban': bindings['preview_iban'] ?? '',
              'reference': result['variableSymbol'] ?? '',
            }
          : null,
      contextTemplates: contextTemplates,
      applicationContextTemplates: applicationContextTemplates,
      singleApplicationTemplates: singleApplicationTemplates,
      singleApplicationDefaults: singleApplicationDefaults,
      contextDefaults: {
        ...contextDefaults,
        if (incompatibleCollection) 'preview_collection_allowed': 'false',
      },
    );
  }

  String composeSubject(String subject) {
    assertCanonicalEmailTemplate(subject);
    return subject.replaceAllMapped(
      EmailTemplateRules.tokenPattern,
      (m) => richCodes.contains(m[1]) ? m[0]! : values[m[1]] ?? m[0]!,
    );
  }

  /// One scan over authored HTML. Substituted fragments are never reprocessed.
  /// Rich content is admitted only in text context, never HTML attributes.
  String composeHtml(String html, {String? wrapperHtml}) =>
      _compose(html, wrapperHtml: wrapperHtml);

  EmailAuthoringCompletion authoringCompletion(
    String html, {
    String? wrapperHtml,
  }) {
    final capture = _AuthoringCompletionCapture();
    _compose(html, wrapperHtml: wrapperHtml, capture: capture);
    return capture.finish();
  }

  String _compose(
    String html, {
    String? wrapperHtml,
    _AuthoringCompletionCapture? capture,
  }) {
    assertCanonicalEmailTemplate(html);
    assertCanonicalEmailTemplate(wrapperHtml);
    wrapperHtml = _usableEmailWrapper(wrapperHtml);
    final paymentAction = values['paymentAction'] ?? '';
    final separatePaymentAction = html.contains('{{paymentAction}}') || (wrapperHtml?.contains('{{paymentAction}}') ?? false);
    final out = StringBuffer();
    var offset = 0;
    var inTag = false;
    var quote = '';
    var rawElement = '';
    var settlementRendered = false;
    while (offset < html.length) {
      if (!inTag && html.startsWith('<!--', offset)) {
        final end = html.indexOf('-->', offset + 4);
        final until = end < 0 ? html.length : end + 3;
        out.write(html.substring(offset, until));
        offset = until;
        continue;
      }
      if (html[offset] == '<' && !inTag) {
        final tail = html.substring(offset);
        final open = RegExp(
          r'^<(script|style)\b',
          caseSensitive: false,
        ).firstMatch(tail);
        final close = RegExp(
          r'^</(script|style)\b',
          caseSensitive: false,
        ).firstMatch(tail);
        if (open != null) rawElement = open[1]!.toLowerCase();
        if (close != null && close[1]!.toLowerCase() == rawElement)
          rawElement = '';
        inTag = true;
      }
      if (html.startsWith('{{', offset) && rawElement.isEmpty) {
        final match = EmailTemplateRules.tokenPattern.matchAsPrefix(
          html,
          offset,
        );
        if (match != null) {
          final code = match[1]!;
          var value = code == 'paymentAction' ? emailPaymentActionSlot : values[code];
          if (separatePaymentAction && paymentAction.isNotEmpty && (code == 'balanceReasoning' || code == 'paymentDetails')) value = value?.replaceAll(paymentAction, '');
          if (value != null &&
              (!inTag || (quote.isNotEmpty && !richCodes.contains(code)))) {
            if (isCancellationSettlement && code == 'cancellationSettlement' &&
                value.isNotEmpty) {
              if (settlementRendered) {
                offset = match.end;
                continue;
              }
              settlementRendered = true;
            }
            if (capture != null && richCodes.contains(code)) {
              capture.spans.add(
                _PreviewTokenSpan(
                  code,
                  out.length,
                  out.length + value.length,
                  value,
                ),
              );
            }
            final escaped = escapeEmailHtml(value);
            out.write(richCodes.contains(code) ? value : escaped);
          } else {
            out.write(match[0]);
          }
          offset = match.end;
          continue;
        }
      }
      final char = html[offset++];
      out.write(char);
      if (inTag) {
        if (quote.isNotEmpty) {
          if (char == quote) quote = '';
        } else if (char == '"' || char == "'") {
          quote = char;
        } else if (char == '>') {
          inTag = false;
        }
      }
    }
    if (isCancellationSettlement) {
      final settlement = values['cancellationSettlement'] ?? '';
      final notice = settlement.isEmpty
          ? values['orderCommunication'] ?? ''
          : cancellationFallback;
      if (notice.isNotEmpty &&
          !settlementRendered &&
          !out.toString().contains(notice)) {
        out.write(notice);
        capture?.trailing.write(notice);
      }
    }
    if (inlinePaymentQrHtml.isNotEmpty) out.write(_emailPaymentQrSlot);
    final content = out.toString();
    // Delivery substitutes the draft, wraps it once, then completes links.
    // Wrapper placeholders must never reprocess substituted customer text.
    final wrapped = _wrapEmailContent(content, wrapperHtml);
    if (capture != null && wrapperHtml != null && wrapperHtml.isNotEmpty) {
      final contentOffset = wrapperHtml.indexOf('{{content}}');
      if (contentOffset < 0) {
        capture.spans.clear();
        capture.bodyStart = wrapped.length;
      } else {
        capture.bodyStart = contentOffset;
        for (final span in capture.spans) {
          span.start += contentOffset;
          span.end += contentOffset;
        }
      }
    }
    return _completeEmailContent(
      wrapped,
      requiredLinks,
      onInsertion: capture?.insert,
      paymentAction: paymentAction,
      paymentQrHtml: inlinePaymentQrHtml,
      paymentDetails: [
        for (final code in ['paymentDetails', 'balanceReasoning'])
          if (values[code] case final value?)
            separatePaymentAction && paymentAction.isNotEmpty
                ? value.replaceAll(paymentAction, '')
                : value,
      ],
      onQrAfterDetails: capture == null
          ? null
          : (offset, html) => capture.insert(offset, html, 0, afterDetails: true),
    );
  }
}
