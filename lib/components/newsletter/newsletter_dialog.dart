import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:festapp_core/formatting.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../_shared/common_strings.dart';
import '../_shared/editor_action_bar.dart';
import '../email_templates/email_authoring_provider.dart';
import '../email_templates/email_preview_html.dart';
import '../email_templates/email_template_model.dart';
import '../eshop/buyer_email_strings.dart';
import '../eshop/views/email_recipient_list.dart';
import '../html/rich_html_editor.dart';
import '../html/rich_html_editor_controller.dart';
import '../organizer_email/organizer_email_senders_dialog.dart';
import '../../data_services/rights_service.dart';
import '../../widgets/app_dialog.dart';
import 'newsletter_contacts_dialog.dart';

String newsletterText(String key) => 'NewsletterCampaign.$key'.tr();

class NewsletterDialog extends StatefulWidget {
  const NewsletterDialog({
    required this.occasionId,
    this.unitId,
    this.occasionTitle,
    this.command,
    this.openForms,
    this.openFormsLabel,
    super.key,
  });
  final int occasionId;
  final Future<void> Function()? openForms;
  final String? openFormsLabel;
  final int? unitId;
  final String? occasionTitle;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>)? command;

  @override
  State<NewsletterDialog> createState() => _NewsletterDialogState();
}

class _NewsletterDialogState extends State<NewsletterDialog> {
  final _title = TextEditingController();
  final _formIds = <int>{};
  bool _includeExternal = false;
  late RichHtmlEditorController _subject;
  late RichHtmlEditorController _body;
  Map<String, dynamic>? _catalog;
  Map<String, dynamic>? _preview;
  Map<String, dynamic> _campaign = {'id': const Uuid().v4(), 'revision': 0};
  String? _senderId;
  bool _senderChosen = false;
  final _excluded = <String>{};
  List<EmailRecipient> _recipients = const [];
  bool _showRecipients = false;

  bool _selected(EmailRecipient recipient) =>
      !_excluded.contains(recipient.address.toLowerCase());

  int get _selectedCount => _recipients.where(_selected).length;

  // PostgreSQL get_bit(bytea, index) counts low bits first in each byte.
  String? _exclusionMask() {
    if (_excluded.isEmpty) return null;
    final bytes = List<int>.filled((_recipients.length + 7) ~/ 8, 0);
    for (var i = 0; i < _recipients.length; i++) {
      if (!_selected(_recipients[i])) bytes[i ~/ 8] |= 1 << (i % 8);
    }
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  int? get _unitId =>
      widget.unitId ??
      (RightsService.currentOccasionId() == widget.occasionId
          ? RightsService.currentUnit()?.id
          : null);

  String? _error;
  String? _notice;
  String? _confirmRequest;
  String? _testRequest;
  bool _busy = false;
  bool _dirty = false;

  Future<bool> _canLeave() async =>
      !_dirty || await confirmDiscardChanges(context);

  Future<void> _close({bool openForms = false}) async {
    if (!await _canLeave() || !mounted) return;
    final navigate = widget.openForms;
    Navigator.pop(context);
    if (openForms) await navigate?.call();
  }

  Set<int> get _eligibleIds =>
      _items('forms').map((form) => form['id'] as int).toSet();

  int? get _externalCount => _catalog?['verified'] == true
      ? (_catalog?['externalCount'] as int?)
      : null;
  bool get _hasAudience =>
      _formIds.isNotEmpty || (_includeExternal && (_externalCount ?? 0) > 0);

  bool get _draft =>
      _campaign['state'] == null || _campaign['state'] == 'draft';
  bool get _writable => _catalog?['available'] == true && _draft && !_busy;
  List<Map<String, dynamic>> _items(String key) =>
      ((_catalog?[key] as List?) ?? [])
          .map((r) => Map<String, dynamic>.from(r as Map))
          .toList();

  @override
  void initState() {
    super.initState();
    _subject = _editor('', EmailTargetField.subject);
    _body = _editor('', EmailTargetField.body);
    _run(_refresh);
  }

  RichHtmlEditorController _editor(
    String text,
    EmailTargetField field,
  ) => RichHtmlEditorController(
    initialHtml:
        '<p>${const HtmlEscape().convert(text).replaceAll('\n', '<br>')}</p>',
    owner: const HtmlMediaOwner.none(),
    profile: HtmlContentProfile.emailContent,
    plainTextOnly: true,
    authoring: EmailAuthoringProvider(
      EmailTemplateModel(code: 'NEWSLETTER'),
      field: field,
    ),
  )..addListener(_changed);

  @override
  void dispose() {
    _title.dispose();
    _subject.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<Map<String, dynamic>> _command(
    String action, [
    Map<String, dynamic> data = const {},
  ]) async {
    final body = {'action': action, 'occasionId': widget.occasionId, ...data};
    if (widget.command case final command?) return command(body);
    final result = await Supabase.instance.client.functions.invoke(
      'newsletter',
      body: body,
    );
    return Map<String, dynamic>.from(result.data as Map);
  }

  Future<void> _refresh() async {
    final result = await _command('list');
    if (!mounted) return;
    setState(() {
      _catalog = result;
      if (_campaign['revision'] == 0 && !_senderChosen) {
        _senderId = result['preferredSenderId'] as String?;
      }
      if (!_draft) {
        for (final item in _items('campaigns')) {
          if (item['id'] == _campaign['id']) _campaign = item;
        }
      }
      if (_draft) {
        _formIds.retainAll(_eligibleIds);
        if (_campaign['revision'] == 0 && !_dirty && _eligibleIds.length == 1) {
          _formIds.add(_eligibleIds.single);
        }
      }
    });
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await task();
    } on FunctionException catch (error) {
      final code = error.details is Map ? (error.details as Map)['code'] : null;
      final key = switch (code) {
        'newsletter_audience_limit' => 'audienceLimit',
        'newsletter_stale_preview' || 'newsletter_stale_draft' => 'stale',
        'newsletter_test_address_unverified' => 'testUnavailable',
        'newsletter_invalid_sender' => 'invalidSender',
        'newsletter_send_budget' || 'abuse_limit_exceeded' => 'budget',
        _ => 'error',
      };
      if (mounted) setState(() => _error = newsletterText(key));
    } catch (_) {
      if (mounted) setState(() => _error = newsletterText('error'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _changed({bool dirty = true}) {
    if (!mounted) return;
    setState(() {
      _dirty = dirty;
      _error = null;
      _notice = null;
      _preview = null;
      _recipients = const [];
      _showRecipients = false;
      _confirmRequest = null;
      _testRequest = null;
    });
  }

  void _loadDraft(Map<String, dynamic> data) {
    final draft = data['draft'] as Map? ?? {};
    final subject = _editor(
      draft['subject'] as String? ?? '',
      EmailTargetField.subject,
    );
    final body = _editor(draft['body'] as String? ?? '', EmailTargetField.body);
    final previousSubject = _subject;
    final previousBody = _body;
    setState(() {
      _campaign = data;
      _title.text = data['title'] as String? ?? '';
      _formIds
        ..clear()
        ..addAll((data['formIds'] as List? ?? []).cast<int>());
      _includeExternal = data['includeExternal'] == true;
      if (_draft) _formIds.retainAll(_eligibleIds);
      _excluded.clear();
      _senderChosen = data['revision'] != 0;
      _senderId =
          (_senderChosen ? data['senderId'] : _catalog?['preferredSenderId'])
              as String?;
      _subject = subject;
      _body = body;
    });
    _changed(dirty: false);
    // Mounted editors release their listeners before the replaced controllers.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      previousSubject.dispose();
      previousBody.dispose();
    });
  }

  Map<String, dynamic> get _target => {
    'campaignId': _campaign['id'],
    'revision': _campaign['revision'],
  };

  Future<void> _openContacts() async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => NewsletterContactsDialog(command: _command),
    );
    if (mounted) await _run(_refresh);
  }

  Future<void> _save({bool preview = false}) async {
    if (_title.text.trim().isEmpty ||
        _subject.plainText.trim().isEmpty ||
        _body.plainText.trim().isEmpty ||
        !_hasAudience) {
      setState(() {
        _error = _externalCount == null
            ? newsletterText('draftRequired')
            : newsletterContactsText('draftRequired');
      });
      return;
    }
    await _run(() async {
      final campaign = await _command('save', {
        ..._target,
        'title': _title.text,
        'formIds': _formIds.toList(),
        if (_externalCount != null) 'includeExternal': _includeExternal,
        'senderId': _senderId,
        'draft': {'subject': _subject.plainText, 'body': _body.plainText},
      });
      if (!mounted) return;
      setState(() => _campaign = campaign);
      _changed(dirty: false);
      if (preview) {
        final next = await _command('preview', _target);
        final addresses = (next['recipientList'] as List).cast<String>();
        if (addresses.length != next['count'] || next['preview'] is! Map) {
          throw const FormatException('Incomplete newsletter preview');
        }
        if (mounted) {
          setState(() {
            _preview = next;
            _recipients = [
              for (final (index, address) in addresses.indexed)
                (id: index.toString(), address: address),
            ];
            _showRecipients = _recipients.isNotEmpty;
            _excluded.retainAll(addresses.map((value) => value.toLowerCase()));
            if (next.containsKey('maxRecipients')) {
              _catalog?['maxRecipients'] = next['maxRecipients'];
            }
          });
        }
      } else {
        await _refresh();
        if (mounted) setState(() => _notice = newsletterText('saved'));
      }
    });
  }

  Future<void> _confirm() async {
    final preview = _preview;
    final selectedCount = _selectedCount;
    if (preview == null || selectedCount == 0) return;
    final mask = _exclusionMask();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(newsletterText('send')),
        content: Text(
          'NewsletterCampaign.confirm'.tr(
            args: [formatDisplayNumber(selectedCount)],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(CommonStrings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(newsletterText('send')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || !identical(preview, _preview)) return;
    _confirmRequest ??= const Uuid().v4();
    await _run(() async {
      final campaign = await _command('confirm', {
        ..._target,
        'requestId': _confirmRequest,
        'previewKey': preview['previewKey'],
        'confirmedCount': selectedCount,
        'excludedRecipientMask': ?mask,
      });
      if (!mounted) return;
      setState(() {
        _campaign = campaign;
        _preview = null;
        _recipients = const [];
        _excluded.clear();
        _notice = newsletterText('queued');
      });
      await _refresh();
    });
  }

  Future<void> _test() async {
    _testRequest ??= const Uuid().v4();
    await _run(() async {
      await _command('test', {..._target, 'requestId': _testRequest});
      await _refresh();
      if (mounted) setState(() => _notice = newsletterText('testQueued'));
    });
  }

  @override
  Widget build(BuildContext context) {
    final forms = _items('forms');
    final noForms = _catalog != null && forms.isEmpty && _draft;
    final externalCount = _externalCount;
    final hasSources = forms.isNotEmpty || (externalCount ?? 0) > 0;
    final senders = _items('senders');
    final message = _preview?['preview'] as Map?;
    final recipientNames = _preview?['recipientNames'] as List?;
    final capacity = _catalog?['maxRecipients'] as int?;
    final selectedCount = _selectedCount;
    final exceedsCapacity = capacity != null && selectedCount > capacity;
    final unitId = _unitId;
    final senderMissing =
        _senderId != null &&
        !senders.any((s) => s['id'] == _senderId && s['verified'] == true);
    final canSave = _writable && !senderMissing && _hasAudience;
    final heading = Theme.of(context).textTheme.titleMedium;
    return AppAlertDialog(
      title: Text(newsletterText('title')),
      onClose: _busy ? null : () => _close(),
      dismissible: !_busy,
      content: SizedBox(
        width: 720,
        child: SingleChildScrollView(
          key: ValueKey(message != null),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.occasionTitle?.trim().isNotEmpty == true)
                Text(
                  widget.occasionTitle!,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_notice != null) Text(_notice!),
              if (_catalog != null && _catalog?['available'] != true)
                Text(newsletterText('unavailable')),
              if (message == null) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: _busy ? null : () => _run(_refresh),
                      child: Text(newsletterText('refresh')),
                    ),
                    if (_items('campaigns').isNotEmpty && hasSources)
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () async {
                                if (!await _canLeave() || !mounted) return;
                                _loadDraft({
                                  'id': const Uuid().v4(),
                                  'revision': 0,
                                  'formIds': _items('forms').length == 1
                                      ? [_items('forms').single['id']]
                                      : [],
                                });
                              },
                        child: Text(newsletterText('newDraft')),
                      ),
                  ],
                ),
                for (final item in _items('campaigns'))
                  ListTile(
                    dense: true,
                    title: Text(item['title'] as String),
                    subtitle: Text(
                      item['counts']?['waiting'] is int
                          ? "${newsletterText('result_waiting')} ${formatDisplayNumber(item['counts']['waiting'] as int)}"
                          : newsletterText('state_${item['state']}'),
                    ),
                    onTap: _busy
                        ? null
                        : () => _run(() async {
                            if (!await _canLeave() || !mounted) return;
                            final data = await _command('get', {
                              'campaignId': item['id'],
                            });
                            if (mounted) _loadDraft(data);
                          }),
                  ),
                if (_catalog != null) ...[
                  const Divider(),
                  if (_draft) ...[
                    Text(
                      externalCount == null
                          ? newsletterText('forms')
                          : newsletterContactsText('audience'),
                      style: heading,
                    ),
                    if (externalCount != null) ...[
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(newsletterContactsText('title')),
                        subtitle: Text(
                          'NewsletterContacts.availableCount'.tr(
                            args: [formatDisplayNumber(externalCount)],
                          ),
                        ),
                        value: _includeExternal,
                        onChanged:
                            !_writable ||
                                (externalCount == 0 && !_includeExternal)
                            ? null
                            : (value) {
                                _includeExternal = value == true;
                                _changed();
                              },
                      ),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _openContacts,
                          icon: const Icon(Icons.people_outline),
                          label: Text(newsletterContactsText('manage')),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(newsletterText('forms'), style: heading),
                    ],
                    if (noForms) ...[
                      Text(
                        externalCount == null
                            ? newsletterText('noForms')
                            : newsletterContactsText('noForms'),
                      ),
                      if (widget.openForms != null)
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: FilledButton.icon(
                            onPressed: _busy
                                ? null
                                : () => _close(openForms: true),
                            icon: const Icon(Icons.settings_outlined),
                            label: Text(
                              widget.openFormsLabel ??
                                  newsletterText('openForms'),
                            ),
                          ),
                        ),
                    ] else ...[
                      Text(
                        externalCount == null
                            ? newsletterText('audienceHint')
                            : newsletterContactsText('formsHelp'),
                      ),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final form in _items('forms'))
                            FilterChip(
                              label: Text(
                                form['title']?.toString() ?? '${form['id']}',
                              ),
                              selected: _formIds.contains(form['id']),
                              onSelected: !_writable
                                  ? null
                                  : (selected) {
                                      final id = form['id'] as int;
                                      if (selected) {
                                        _formIds.add(id);
                                      } else {
                                        _formIds.remove(id);
                                      }
                                      _changed();
                                    },
                            ),
                        ],
                      ),
                    ],
                    if (hasSources && !_hasAudience)
                      Text(
                        externalCount == null
                            ? newsletterText('chooseForms')
                            : newsletterContactsText('chooseSource'),
                      ),
                  ],
                  if (hasSources ||
                      !_draft ||
                      _campaign['revision'] != 0 ||
                      _dirty) ...[
                    const SizedBox(height: 12),
                    if (_draft) Text(newsletterText('compose'), style: heading),
                    TextField(
                      controller: _title,
                      enabled: _writable,
                      decoration: InputDecoration(
                        labelText: newsletterText('name'),
                      ),
                      onChanged: (_) => _changed(),
                    ),
                    const SizedBox(height: 12),
                    Text(newsletterText('sender'), style: heading),
                    if (_senderId != null ||
                        senders.any((s) => s['verified'] == true))
                      DropdownButton<String>(
                        value: _senderId ?? '',
                        hint: Text(
                          _catalog?['defaultFrom'] as String? ??
                              newsletterText('defaultSender'),
                        ),
                        isExpanded: true,
                        items: [
                          DropdownMenuItem(
                            value: '',
                            child: Text(
                              _catalog?['defaultFrom'] as String? ??
                                  newsletterText('defaultSender'),
                            ),
                          ),
                          if (senderMissing)
                            DropdownMenuItem(
                              value: _senderId ?? '',
                              enabled: false,
                              child: Text(newsletterText('senderDisabled')),
                            ),
                          for (final s in senders.where(
                            (s) => s['verified'] == true,
                          ))
                            DropdownMenuItem(
                              value: s['id'] as String,
                              child: Text(s['address'] as String),
                            ),
                        ],
                        onChanged: !_writable
                            ? null
                            : (value) {
                                _senderChosen = true;
                                _senderId = value == '' ? null : value;
                                _changed();
                              },
                      )
                    else
                      Text(
                        _catalog?['defaultFrom'] as String? ??
                            newsletterText('defaultSender'),
                      ),
                    if (_catalog?['verified'] == true && unitId != null)
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton(
                          onPressed: _busy
                              ? null
                              : () async {
                                  if (_unitId != unitId) return;
                                  await showOrganizerEmailSenders(
                                    context,
                                    unitId,
                                  );
                                  if (mounted) await _run(_refresh);
                                },
                          child: Text(organizerSenderText('title')),
                        ),
                      ),
                    for (final (label, editor) in [
                      ('subject', _subject),
                      ('body', _body),
                    ]) ...[
                      const SizedBox(height: 12),
                      InputDecorator(
                        decoration: InputDecoration(
                          labelText: newsletterText(label),
                          border: const OutlineInputBorder(),
                        ),
                        child: RichHtmlEditor(
                          key: ObjectKey(editor),
                          controller: editor,
                          enabled: _writable,
                        ),
                      ),
                    ],
                  ],
                ],
              ] else ...[
                Text(newsletterText('review'), style: heading),
                if (_recipients.isEmpty)
                  Text(
                    externalCount == null
                        ? newsletterText('noRecipients')
                        : newsletterContactsText('noEligibleContacts'),
                  ),
                if (capacity != null)
                  Text(
                    'NewsletterCampaign.capacity'.tr(
                      args: [formatDisplayNumber(capacity)],
                    ),
                  ),
                const Divider(),
                Text(
                  'NewsletterCampaign.recipientCount'.tr(
                    args: [
                      formatDisplayNumber(selectedCount),
                      formatDisplayNumber(_recipients.length),
                    ],
                  ),
                ),
                if (selectedCount < _recipients.length)
                  Text(
                    BuyerEmailStrings.excluded(
                      _recipients.length - selectedCount,
                    ),
                  ),
                if (_recipients.isNotEmpty)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      onPressed: _busy
                          ? null
                          : () => setState(
                              () => _showRecipients = !_showRecipients,
                            ),
                      icon: Icon(
                        _showRecipients ? Icons.expand_less : Icons.expand_more,
                      ),
                      label: Text(
                        _showRecipients
                            ? BuyerEmailStrings.hideRecipients
                            : BuyerEmailStrings.editRecipients,
                      ),
                    ),
                  ),
                if (_showRecipients)
                  EmailRecipientList(
                    recipients: _recipients,
                    selected: _selected,
                    enabled: !_busy,
                    displayName:
                        recipientNames == null ||
                            recipientNames.length != _recipients.length ||
                            recipientNames.every((name) => name == null)
                        ? null
                        : (recipient) =>
                              recipientNames[int.parse(recipient.id)]
                                  as String?,
                    onChanged: (changed, selected) => setState(() {
                      for (final recipient in changed) {
                        final address = recipient.address.toLowerCase();
                        if (selected) {
                          _excluded.remove(address);
                        } else {
                          _excluded.add(address);
                        }
                      }
                      _confirmRequest = null;
                    }),
                  ),
                if (exceedsCapacity) Text(newsletterText('automatic')),
                SelectableText('${message['from']}'),
                SelectableText(message['subject'] as String),
                EmailPreviewHtml(html: message['html'] as String),
              ],
              if (!_draft && _campaign['counts'] is Map)
                for (final entry in (_campaign['counts'] as Map).entries)
                  Text(
                    '${newsletterText('result_${entry.key}')} ${formatDisplayNumber(entry.value as int)}',
                  ),
            ],
          ),
        ),
      ),
      actions: [
        if (_draft && message == null && hasSources) ...[
          TextButton(
            onPressed: canSave ? _save : null,
            child: Text(newsletterText('save')),
          ),
          FilledButton(
            onPressed: canSave ? () => _save(preview: true) : null,
            child: Text(newsletterText('preview')),
          ),
        ] else if (message != null) ...[
          TextButton(
            onPressed: _busy ? null : () => _changed(dirty: false),
            child: Text(newsletterText('editDraft')),
          ),
          if (_preview?['testAvailable'] == true)
            TextButton(
              onPressed: !canSave || capacity == 0 ? null : _test,
              child: Text(newsletterText('test')),
            ),
          FilledButton(
            onPressed: !canSave || selectedCount == 0 ? null : _confirm,
            child: Text(newsletterText('send')),
          ),
        ],
        if (_campaign['state'] == 'queued')
          OutlinedButton(
            onPressed: _busy
                ? null
                : () => _run(() async {
                    final stopped = await _command('stop', {
                      'campaignId': _campaign['id'],
                    });
                    if (!mounted) return;
                    setState(() => _campaign = stopped);
                    await _refresh();
                  }),
            child: Text(newsletterText('stop')),
          ),
      ],
    );
  }
}
