import 'dart:async';
import 'dart:convert';

import 'package:auto_route/auto_route.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/occasion_settings/occasion_feature_navigation.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:fstapp/components/email_templates/db_email_templates.dart';
import 'package:fstapp/components/email_templates/email_authoring_provider.dart';
import 'package:fstapp/components/email_templates/email_composition_editor.dart';
import 'package:fstapp/components/email_templates/email_template_model.dart';
import 'package:fstapp/components/email_templates/email_preview_html.dart';
import 'package:fstapp/components/html/rich_html_editor.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';
import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/components/unit/verification/db_unit_verification.dart';
import 'package:fstapp/components/unit/verification/verification_strings.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/locale_date_time.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../buyer_email_strings.dart';
import 'buyer_email_history_detail.dart';
import 'email_recipient_list.dart';

typedef BuyerEmailCommand = Future<Map<String, dynamic>> Function(
  Map<String, dynamic> request,
);

bool _canComposeBuyerEmail(int occasionId) =>
    RightsService.currentOccasionId() == occasionId &&
    RightsService.hasCapability(AuthorizationCapabilities.ordersBuyerEmailSend);

class BuyerEmailAction extends StatelessWidget {
  const BuyerEmailAction({
    super.key,
    required this.occasionId,
    this.verification,
  });

  final int occasionId;
  final DbUnitVerification? verification;

  int? get _verificationUnitId =>
      RightsService.currentOccasionId() == occasionId &&
          RightsService.occasionLinkModel?.demoReadOnly == false &&
          RightsService.hasCapability(AuthorizationCapabilities.ordersRead) &&
          RightsService.hasCapability(
            AuthorizationCapabilities.unitLegalProfileWrite,
          )
      ? RightsService.currentUnit()?.id
      : null;

  Future<void> _open(BuildContext context) async {
    if (_canComposeBuyerEmail(occasionId)) {
      await _showBuyerEmailDialog(context, occasionId);
      return;
    }
    final unitId = _verificationUnitId;
    if (unitId == null) return;
    final actor = RightsService.currentUser()?.id;

    bool isCurrentOrganizer() =>
        _verificationUnitId == unitId &&
        RightsService.currentUser()?.id == actor;
    final profile = Future.sync(
      () => (verification ?? DbUnitVerification()).get(unitId),
    );

    final openVerification = await showDialog<bool>(
      context: context,
      builder: (context) => FutureBuilder(
        future: profile,
        builder: (context, snapshot) {
          final legalProfile = snapshot.data;
          final needsVerification =
              isCurrentOrganizer() &&
              legalProfile?.unitId == unitId &&
              legalProfile?.status != 'verified';
          return AppAlertDialog(
            title: Text(BuyerEmailStrings.unavailable),
            content: snapshot.connectionState != ConnectionState.done
                ? Text(CommonStrings.loading)
                : needsVerification
                ? Text(BuyerEmailStrings.verificationRequired)
                : null,
            actions: [
              if (needsVerification)
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: Text(VerificationStrings.text('title')),
                ),
            ],
          );
        },
      ),
    );
    if (openVerification == true && context.mounted && isCurrentOrganizer()) {
      await pushRootPath(
        context.router.root,
        NavigationPaths.unitLegalProfile(unitId),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: RightsService.occasionLinkModelNotifier,
    builder: (context, _) {
      final canCompose = _canComposeBuyerEmail(occasionId);
      if (!canCompose && _verificationUnitId == null) {
        return const SizedBox.shrink();
      }
      return TextButton.icon(
        style: canCompose
            ? null
            : TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        onPressed: () => _open(context),
        icon: Icon(canCompose ? Icons.mail_outline : Icons.lock_outline),
        label: Text(BuyerEmailStrings.open),
      );
    },
  );
}

Future<void> _showBuyerEmailDialog(BuildContext context, int occasionId) async {
  final actor = RightsService.currentUser()?.id;
  bool allowed() =>
      actor != null &&
      RightsService.currentUser()?.id == actor &&
      _canComposeBuyerEmail(occasionId);
  if (!allowed()) return;
  final occasionTitle = RightsService.currentOccasion()?.title;
  RoutingController? router = context
      .dependOnInheritedWidgetOfExactType<RouterScope>()
      ?.controller;
  TabsRouter? settings;
  while (router != null) {
    if (router is TabsRouter &&
        router.routeData.name == ReservationsTabsRoute.name) {
      settings = router;
      break;
    }
    router = router.parent<RoutingController>();
  }
  final tabs = settings;
  final openNewsletterSettings = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => ListenableBuilder(
      listenable: RightsService.occasionLinkModelNotifier,
      builder: (_, _) => BuyerEmailDialog(
        occasionTitle: occasionTitle,
        onNewsletterSettings:
            tabs != null &&
                RightsService.hasCapability(
                  AuthorizationCapabilities.navigationOccasionSettings,
                )
            ? () => Navigator.of(dialogContext).pop(true)
            : null,
        allowed: allowed,
        loadComposition: true,
        refreshRights: RightsService.refreshAfterAuthorizationChange,
        command: (request) async {
          final response = await Supabase.instance.client.functions
              .invoke(
                'buyer-email',
                body: {...request, 'occasionId': occasionId},
              )
              .timeout(const Duration(seconds: 20));
          return Map<String, dynamic>.from(response.data as Map);
        },
      ),
    ),
  );
  if (openNewsletterSettings == true &&
      context.mounted &&
      allowed() &&
      tabs != null &&
      RightsService.hasCapability(
        AuthorizationCapabilities.navigationOccasionSettings,
      )) {
    await openOccasionFeatureSettings(
      context,
      FeatureConstants.newsletterCollection,
      tabsRouter: tabs,
    );
  }
}

class BuyerEmailDialog extends StatefulWidget {
  const BuyerEmailDialog({
    super.key,
    required this.allowed,
    required this.command,
    required this.refreshRights,
    this.occasionTitle,
    this.onNewsletterSettings,
    this.loadComposition = false,
  });

  final String? occasionTitle;
  final VoidCallback? onNewsletterSettings;
  final bool loadComposition;
  final bool Function() allowed;
  final BuyerEmailCommand command;
  final Future<void> Function() refreshRights;

  @override
  State<BuyerEmailDialog> createState() => _BuyerEmailDialogState();
}

class _BuyerEmailDialogState extends State<BuyerEmailDialog> {
  late RichHtmlEditorController _subject;
  late RichHtmlEditorController _body;
  Map<String, dynamic>? _compositionCatalog;
  EmailComposition? _composition;
  int _catalogGeneration = 0;
  final _contentScroll = ScrollController();
  final _history = <Map<String, dynamic>>[];
  final _excludedAddresses = <String>{};
  bool _includeWaitlist = false;
  bool _showRecipients = false;
  Map<String, dynamic>? _preview;
  Map<String, dynamic>? _result;
  Map<String, dynamic>? _unresolved;
  bool _purpose = false;
  bool _countConfirmed = false;
  bool _busy = false;
  bool _blocked = false;
  bool _showHistory = false;
  bool _moreHistory = false;
  String? _feedback;

  bool get _enabled => widget.allowed() && !_blocked;
  Map<String, Object> get _draft => {
    'subject': _subject.plainText,
    'body': _body.plainText,
    'bodyFormat': 'template',
    if (_composition case final composition?)
      'composition': composition.toJson(),
  };

  List<EmailCompositionKind> get _compositionKinds =>
      emailCompositionKinds(_compositionCatalog?['compositionKinds']);

  static const _headingToken = '{{buyerNoticeHeading}}';
  bool get _hasMessage =>
      _body.plainText.replaceAll(_headingToken, '').trim().isNotEmpty;

  List<EmailRecipient> _recipientsFor(Map<String, dynamic> preview) => [
    for (final row in preview['recipientList'] as List)
      (id: row['id'] as String, address: row['address'] as String),
  ];

  bool _selected(EmailRecipient recipient) =>
      !_excludedAddresses.contains(recipient.address.toLowerCase());

  void _selectRecipient(EmailRecipient recipient, bool selected) {
    final address = recipient.address.toLowerCase();
    if (selected) {
      _excludedAddresses.remove(address);
    } else {
      _excludedAddresses.add(address);
    }
  }

  void _clearRecipientSelection() {
    _excludedAddresses.clear();
    _showRecipients = false;
  }

  @override
  void didUpdateWidget(covariant BuyerEmailDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.allowed()) {
      _catalogGeneration++;
      _compositionCatalog = null;
      _composition = null;
      _preview = null;
      _countConfirmed = false;
      _clearRecipientSelection();
    }
  }

  @override
  void initState() {
    super.initState();
    _subject = _editor(EmailTargetField.subject, '');
    _body = _editor(EmailTargetField.body, '$_headingToken\n');
    if (widget.loadComposition) unawaited(_loadComposition());
  }

  Future<void> _loadComposition() async {
    final generation = ++_catalogGeneration;
    try {
      final result = await widget.command({'action': 'catalog'});
      if (mounted && _enabled && generation == _catalogGeneration) {
        setState(() => _compositionCatalog = result);
      }
    } on Exception {
      // The current editor remains available if a server provides no catalog.
    }
  }

  RichHtmlEditorController _editor(EmailTargetField field, String value) {
    final template = EmailTemplateModel(code: 'BUYER_NOTICE');
    final occasionTitle = widget.occasionTitle ?? '';
    final sampleValues = {
      'occasionTitle': occasionTitle,
      'buyerNoticeHeading': BuyerEmailStrings.heading(occasionTitle),
    };
    final lines = field == EmailTargetField.subject
        ? [value.replaceAll(RegExp(r'[\r\n]+'), ' ')]
        : value.split('\n');
    return RichHtmlEditorController(
      initialHtml: value.isEmpty
          ? null
          : lines
                .map((line) => '<p>${const HtmlEscape().convert(line)}</p>')
                .join(),
      owner: const HtmlMediaOwner.none(),
      profile: HtmlContentProfile.emailContent,
      plainTextOnly: true,
      singleLine: field == EmailTargetField.subject,
      authoring: _composition == null
          ? EmailAuthoringProvider(
              template,
              field: field,
              sampleValues: sampleValues,
            )
          : null,
    )..addListener(_edit);
  }

  void _chooseComposition(EmailCompositionKind? kind) {
    if (_composition?.kind == kind || !_enabled || _busy) return;
    final previousSubject = _subject;
    final previousBody = _body;
    final body = previousBody.plainText.replaceAll(_headingToken, '').trim();
    _composition = kind == null
        ? null
        : EmailComposition(
            kind,
            fields: {
              if (emailCompositionEventTime(
                    context,
                    _compositionCatalog?['localStartTime'],
                  )
                  case final time?)
                EmailCompositionField.when: time,
              if (_compositionCatalog?['venue'] case final String venue)
                EmailCompositionField.where: venue,
            },
          );
    _subject = _editor(EmailTargetField.subject, previousSubject.plainText);
    _body = _editor(
      EmailTargetField.body,
      kind == null ? '$_headingToken\n$body' : body,
    );
    _edit();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      previousSubject.dispose();
      previousBody.dispose();
    });
  }

  @override
  void dispose() {
    _contentScroll.dispose();
    _subject.dispose();
    _body.dispose();
    super.dispose();
  }

  void _edit() => setState(() {
    _preview = null;
    _result = null;
    _purpose = false;
    _countConfirmed = false;
    _feedback = null;
  });

  Future<void> _execute(
    Map<String, dynamic> request,
    void Function(Map<String, dynamic>) accept,
  ) async {
    if (_busy || !_enabled) return;
    final action = request['action'];
    final writes = action == 'send' || action == 'test';
    setState(() {
      _busy = true;
      if (writes) _unresolved = request;
      _feedback = null;
    });
    try {
      final result = await widget.command(request);
      if (mounted && _enabled) setState(() => accept(result));
    } on FunctionException catch (error) {
      if (!mounted) return;
      final status = error.status;
      final details = error.details;
      final code = details is Map ? details['code'] : null;
      final denied =
          (status == 401 || status == 403) &&
          code != 'buyer_email_test_unavailable';
      setState(() {
        if (writes && status >= 500) _unresolved = request;
        if (writes && status < 500) _unresolved = null;
        _blocked = denied;
        if (denied) {
          _preview = null;
          _clearRecipientSelection();
        }
        if (status == 409) {
          _preview = null;
          _countConfirmed = false;
        }
        _feedback = switch (status) {
          400 => BuyerEmailStrings.invalid,
          401 => BuyerEmailStrings.denied,
          403 =>
            denied
                ? BuyerEmailStrings.denied
                : BuyerEmailStrings.testUnavailable,
          404 when _unresolved != null => BuyerEmailStrings.notFound,
          404 || 409 => BuyerEmailStrings.changed,
          429 => BuyerEmailStrings.limit,
          _ => writes ? BuyerEmailStrings.unknown : BuyerEmailStrings.error,
        };
      });
      if (denied) await widget.refreshRights();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        if (writes) _unresolved = request;
        _feedback = _unresolved != null
            ? BuyerEmailStrings.unknown
            : BuyerEmailStrings.error;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _previewDraft() {
    final draft = _draft;
    final composition = _composition;
    _execute(
      {
        'action': 'preview',
        'draft': draft,
        if (_includeWaitlist && BuyerEmailStrings.registrationAudience != null)
          'includeWaitlist': true,
      },
      (result) {
        if (_subject.plainText != draft['subject'] ||
            _body.plainText != draft['body'] ||
            !identical(composition, _composition)) {
          return;
        }
        FocusScope.of(context).unfocus();
        _contentScroll.jumpTo(0);
        _preview = result;
        _countConfirmed = false;
      },
    );
  }

  void _acceptSend(Map<String, dynamic> result) {
    _unresolved = null;
    _result = result;
    _feedback = result['kind'] == 'notice' ? null : BuyerEmailStrings.queued;
    if (result['kind'] == 'notice') {
      _contentScroll.jumpTo(0);
      _preview = null;
      _clearRecipientSelection();
      _purpose = false;
      _countConfirmed = false;
    }
  }

  void _newMessage() {
    _contentScroll.jumpTo(0);
    _composition = null;
    _includeWaitlist = false;
    _subject.dispose();
    _body.dispose();
    _subject = _editor(EmailTargetField.subject, '');
    _body = _editor(EmailTargetField.body, '$_headingToken\n');
    _edit();
  }

  void _close() {
    if (!_busy) Navigator.of(context).pop();
  }

  void _send({required bool test}) {
    final preview = _preview!;
    final recipients = _recipientsFor(preview);
    final excluded = [
      for (final recipient in recipients)
        if (!_selected(recipient)) recipient.id,
    ];
    _execute({
      'action': test ? 'test' : 'send',
      'draft': _draft,
      'requestId': const Uuid().v4(),
      if (!test) ...{
        'previewId': preview['previewId'],
        'confirmedCount': recipients.length - excluded.length,
        'excludedRecipientIds': excluded,
        'operational': _purpose,
      },
    }, _acceptSend);
  }

  void _historyPage({bool older = false}) => _execute(
    {'action': 'history', if (older) 'before': _history.last['id']},
    (result) {
      if (!older) {
        _history.clear();
        _contentScroll.jumpTo(0);
      }
      final rows = (result['batches'] as List).cast<Map<String, dynamic>>();
      _history.addAll(rows);
      _showHistory = true;
      _moreHistory = rows.length == 20;
    },
  );

  void _openHistoryDetail(Map<String, dynamic> batch) {
    showDialog<void>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: RightsService.occasionLinkModelNotifier,
        builder: (_, _) => BuyerEmailHistoryDetail(
          createdAt: batch['createdAt'] as String,
          allowed: () => mounted && _enabled,
          load: () =>
              widget.command({'action': 'detail', 'batchId': batch['id']}),
          refreshRights: widget.refreshRights,
        ),
      ),
    );
  }

  Widget _summary(Map<String, dynamic> batch) {
    final date = DateTime.parse(batch['createdAt'] as String).toLocal();
    final counts = batch['counts'] as Map;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${batch['kind'] == 'test' ? BuyerEmailStrings.test : BuyerEmailStrings.recipients(batch['total'] as int)} · ${LocaleDateTime.dateTimeCell(date, Localizations.localeOf(context).toLanguageTag())}',
          ),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              for (final kind in [
                'waiting',
                'accepted',
                'delivered',
                'undeliverable',
                'skipped',
                'failed',
                'unknown',
              ])
                if ((counts[kind] ?? 0) > 0)
                  Text(BuyerEmailStrings.result(kind, counts[kind])),
            ],
          ),
        ],
      ),
    );
  }

  Widget _editorField({
    required String label,
    required RichHtmlEditorController controller,
    required bool enabled,
  }) => InputDecorator(
    decoration: InputDecoration(
      labelText: label,
      floatingLabelBehavior: FloatingLabelBehavior.always,
      border: const OutlineInputBorder(),
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    ),
    child: Semantics(
      label: label,
      textField: true,
      enabled: enabled,
      onTap: enabled ? controller.focusNode.requestFocus : null,
      child: RichHtmlEditor(
        key: ObjectKey(controller),
        controller: controller,
        enabled: enabled,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final preview = _enabled ? _preview : null;
    final recipients = preview == null
        ? const <EmailRecipient>[]
        : _recipientsFor(preview);
    final count = recipients.where(_selected).length;
    final message = preview?['preview'] as Map?;
    final bannerUrl = message?['bannerUrl'] as String?;
    final result = _enabled ? _result : null;
    final sent = result?['kind'] == 'notice';
    final editing = preview == null && !sent;
    final unresolved = _unresolved;
    final canEdit = _enabled && !_busy && unresolved == null;
    final canAct = _enabled && !_busy;
    final canClose = !_busy;
    final media = MediaQuery.of(context);
    final pinConfirmation =
        media.size.width >= 580 &&
        media.size.height - media.viewInsets.bottom >= 650 &&
        media.textScaler.scale(16) <= 20;
    final confirmation = !_showHistory && preview != null && count > 0
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Divider(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(BuyerEmailStrings.purpose),
                value: _purpose,
                onChanged: canEdit
                    ? (value) => setState(() => _purpose = value == true)
                    : null,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  BuyerEmailStrings.confirm(
                    count,
                    locale: Localizations.localeOf(context).toLanguageTag(),
                  ),
                ),
                value: _countConfirmed,
                onChanged: canEdit
                    ? (value) => setState(() => _countConfirmed = value == true)
                    : null,
              ),
            ],
          )
        : null;
    return PopScope(
      canPop: canClose,
      child: AppAlertDialog(
        title: Text(
          _showHistory ? BuyerEmailStrings.history : BuyerEmailStrings.open,
        ),
        onClose: _close,
        dismissible: canClose,
        constraints: const BoxConstraints(maxWidth: 680),
        content: SizedBox(
          width: 640,
          height:
              preview != null ||
                  (_showHistory && _history.isNotEmpty) ||
                  (!sent && _composition != null)
              ? 570
              : sent || _showHistory
              ? 150
              : 456,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Scrollbar(
                  controller: _contentScroll,
                  thumbVisibility: preview != null || _showHistory,
                  child: SingleChildScrollView(
                    controller: _contentScroll,
                    padding: const EdgeInsetsDirectional.only(top: 8, end: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (!_showHistory && editing) ...[
                          if (BuyerEmailStrings.registrationAudience
                              case final audience?) ...[
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(
                                  Icons.group_outlined,
                                  size: 20,
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                                const SizedBox(width: 8),
                                Expanded(child: Text(audience)),
                              ],
                            ),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              controlAffinity: ListTileControlAffinity.leading,
                              value: _includeWaitlist,
                              title: Text(BuyerEmailStrings.includeWaitlist),
                              onChanged: canEdit
                                  ? (value) => setState(() {
                                      _includeWaitlist = value == true;
                                    })
                                  : null,
                            ),
                            const SizedBox(height: 8),
                          ],
                          if (_compositionKinds.isNotEmpty ||
                              _composition != null) ...[
                            EmailCompositionPicker(
                              kinds: _compositionKinds,
                              value: _composition?.kind,
                              enabled: canEdit,
                              onChanged: _chooseComposition,
                            ),
                            if (_composition case final composition?)
                              EmailCompositionFields(
                                value: composition,
                                enabled: canEdit,
                                onChanged: (value) {
                                  _composition = value;
                                  _edit();
                                },
                              ),
                            const SizedBox(height: 12),
                          ],
                          _editorField(
                            label: BuyerEmailStrings.subject,
                            controller: _subject,
                            enabled: canEdit,
                          ),
                          const SizedBox(height: 12),
                          _editorField(
                            label: BuyerEmailStrings.body,
                            controller: _body,
                            enabled: canEdit,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            BuyerEmailStrings.marketingNewsletterHint,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          if (widget.onNewsletterSettings != null)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: TextButton(
                                onPressed: canEdit
                                    ? widget.onNewsletterSettings
                                    : null,
                                child: Text(
                                  BuyerEmailStrings.newsletterSettings,
                                ),
                              ),
                            ),
                          const SizedBox(height: 8),
                        ],
                        if (!_showHistory &&
                            preview != null &&
                            message != null) ...[
                          Text(
                            BuyerEmailStrings.recipients(count),
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          if (recipients.isEmpty)
                            Text(BuyerEmailStrings.noRecipients),
                          if (count < recipients.length)
                            Text(
                              BuyerEmailStrings.excluded(
                                recipients.length - count,
                              ),
                            ),
                          if (recipients.isNotEmpty)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: TextButton.icon(
                                onPressed: canEdit
                                    ? () => setState(() {
                                        _showRecipients = !_showRecipients;
                                      })
                                    : null,
                                icon: Icon(
                                  _showRecipients
                                      ? Icons.expand_less
                                      : Icons.expand_more,
                                ),
                                label: Text(
                                  _showRecipients
                                      ? BuyerEmailStrings.hideRecipients
                                      : BuyerEmailStrings.editRecipients,
                                ),
                              ),
                            ),
                          if (_showRecipients && recipients.isNotEmpty)
                            EmailRecipientList(
                              recipients: recipients,
                              selected: _selected,
                              enabled: canEdit,
                              onChanged: (changed, selected) => setState(() {
                                for (final recipient in changed) {
                                  _selectRecipient(recipient, selected);
                                }
                                _countConfirmed = false;
                              }),
                            ),
                          if (preview['missing'] != 0)
                            Text(
                              BuyerEmailStrings.missing(
                                preview['missing'] as int,
                              ),
                            ),
                          if (preview['suppressed'] != 0)
                            Text(
                              BuyerEmailStrings.suppressed(
                                preview['suppressed'] as int,
                              ),
                            ),
                          const Divider(),
                          Semantics(
                            header: true,
                            child: Text(
                              BuyerEmailStrings.previewTitle,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          const SizedBox(height: 8),
                          if (_composition != null)
                            EmailCompositionPreview(
                              message: message,
                              recipientLabel: BuyerEmailStrings.recipients(
                                count,
                              ),
                              imageSources: {
                                if (bannerUrl != null &&
                                    EmailAuthoringContext.isCanonicalBanner(
                                      bannerUrl,
                                    ))
                                  bannerUrl,
                              },
                            )
                          else ...[
                            SelectableText(
                              message['subject'] as String,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            Text(
                              BuyerEmailStrings.replyTo(
                                message['replyTo'] as String,
                              ),
                            ),
                            const SizedBox(height: 8),
                            EmailPreviewHtml(
                              html: message['html'] as String,
                              allowedRemoteImageSources: {
                                if (bannerUrl != null &&
                                    EmailAuthoringContext.isCanonicalBanner(
                                      bannerUrl,
                                    ))
                                  bannerUrl,
                              },
                            ),
                          ],
                          if (preview['testAvailable'] != true)
                            Text(BuyerEmailStrings.testUnavailable),
                          if (!pinConfirmation && confirmation != null)
                            confirmation,
                        ],
                        if (!_showHistory && result != null) ...[
                          if (sent &&
                              ((result['counts'] as Map)['waiting'] ?? 0) > 0)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                BuyerEmailStrings.queued,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                          _summary(result),
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton(
                              onPressed: canAct
                                  ? () => _execute({
                                      'action': 'status',
                                      'batchId': result['id'],
                                    }, (value) => _result = value)
                                  : null,
                              child: Text(BuyerEmailStrings.refresh),
                            ),
                          ),
                        ],
                        if (_enabled && _showHistory) ...[
                          if (_history.isEmpty)
                            Text(BuyerEmailStrings.emptyHistory),
                          for (final batch in _history) ...[
                            _summary(batch),
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: TextButton(
                                onPressed: canAct
                                    ? () => _openHistoryDetail(batch)
                                    : null,
                                child: Text(BuyerEmailStrings.historyDetail),
                              ),
                            ),
                          ],
                          if (_moreHistory)
                            TextButton(
                              onPressed: canAct
                                  ? () => _historyPage(older: true)
                                  : null,
                              child: Text(BuyerEmailStrings.older),
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (pinConfirmation && confirmation != null) confirmation,
              if (_busy) const LinearProgressIndicator(),
              if (!_enabled || _feedback != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _enabled ? _feedback! : BuyerEmailStrings.denied,
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          if (_showHistory)
            TextButton.icon(
              onPressed: canAct
                  ? () => setState(() {
                      _showHistory = false;
                      _contentScroll.jumpTo(0);
                    })
                  : null,
              icon: const Icon(Icons.arrow_back),
              label: Text(CommonStrings.back),
            )
          else if (preview == null && unresolved == null)
            TextButton(
              onPressed: canAct ? () => _historyPage() : null,
              child: Text(BuyerEmailStrings.history),
            ),
          if (!_showHistory && unresolved != null) ...[
            TextButton(
              onPressed: canAct
                  ? () => _execute({
                      'action': 'status',
                      'requestId': unresolved['requestId'],
                    }, _acceptSend)
                  : null,
              child: Text(BuyerEmailStrings.recover),
            ),
            FilledButton(
              onPressed: canAct
                  ? () => _execute(unresolved, _acceptSend)
                  : null,
              child: Text(BuyerEmailStrings.retry),
            ),
          ] else if (!_showHistory) ...[
            if (sent)
              FilledButton.icon(
                onPressed: canEdit ? _newMessage : null,
                icon: const Icon(Icons.add),
                label: Text(BuyerEmailStrings.newMessage),
              ),
            if (preview != null)
              TextButton.icon(
                onPressed: canEdit
                    ? () {
                        _contentScroll.jumpTo(0);
                        _edit();
                      }
                    : null,
                icon: const Icon(Icons.edit_outlined),
                label: Text(BuyerEmailStrings.editMessage),
              ),
            if (editing)
              FilledButton(
                onPressed:
                    canEdit &&
                        _subject.plainText.trim().isNotEmpty &&
                        _hasMessage &&
                        (_composition?.complete ?? true)
                    ? _previewDraft
                    : null,
                child: Text(BuyerEmailStrings.preview),
              ),
            if (preview?['testAvailable'] == true)
              OutlinedButton(
                onPressed: canEdit ? () => _send(test: true) : null,
                child: Text(BuyerEmailStrings.test),
              ),
            if (preview != null)
              FilledButton(
                onPressed: canEdit && count > 0 && _purpose && _countConfirmed
                    ? () => _send(test: false)
                    : null,
                child: Text(BuyerEmailStrings.send),
              ),
          ],
        ],
      ),
    );
  }
}
