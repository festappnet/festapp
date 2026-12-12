import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:festapp_core/formatting.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../email_templates/email_authoring_provider.dart';
import '../email_templates/email_preview_html.dart';
import '../email_templates/email_template_model.dart';
import '../html/rich_html_editor.dart';
import '../html/rich_html_editor_controller.dart';
import '../organizer_email/organizer_email_senders_dialog.dart';
import '../../data_services/rights_service.dart';
import '../../widgets/app_dialog.dart';

String newsletterText(String key) => 'NewsletterCampaign.$key'.tr();

class NewsletterDialog extends StatefulWidget {
  const NewsletterDialog({required this.occasionId, super.key});
  final int occasionId;

  @override
  State<NewsletterDialog> createState() => _NewsletterDialogState();
}

class _NewsletterDialogState extends State<NewsletterDialog> {
  final _title = TextEditingController();
  final _formIds = <int>{};
  late RichHtmlEditorController _subject;
  late RichHtmlEditorController _body;
  Map<String, dynamic>? _catalog;
  Map<String, dynamic>? _preview;
  Map<String, dynamic> _campaign = {'id': const Uuid().v4(), 'revision': 0};
  String? _senderId;
  String? _error;
  String? _notice;
  String? _confirmRequest;
  String? _testRequest;
  bool _busy = false;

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
    final result = await Supabase.instance.client.functions.invoke(
      'newsletter',
      body: {'action': action, 'occasionId': widget.occasionId, ...data},
    );
    return Map<String, dynamic>.from(result.data as Map);
  }

  Future<void> _refresh() async {
    final result = await _command('list');
    if (!mounted) return;
    setState(() {
      _catalog = result;
      if (!_draft) {
        for (final item in _items('campaigns')) {
          if (item['id'] == _campaign['id']) _campaign = item;
        }
      }
      if (_campaign['revision'] == 0 &&
          _formIds.isEmpty &&
          _items('forms').length == 1) {
        _formIds.add(_items('forms').single['id'] as int);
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

  void _changed() {
    if (!mounted) return;
    setState(() {
      _preview = null;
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
      _senderId = data['senderId'] as String?;
      _subject = subject;
      _body = body;
    });
    _changed();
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

  Future<void> _save({bool preview = false}) async {
    if (_title.text.trim().isEmpty ||
        _subject.plainText.trim().isEmpty ||
        _body.plainText.trim().isEmpty ||
        _formIds.isEmpty) {
      setState(() => _error = newsletterText('draftRequired'));
      return;
    }
    await _run(() async {
      final campaign = await _command('save', {
        ..._target,
        'title': _title.text,
        'formIds': _formIds.toList(),
        'senderId': _senderId,
        'draft': {'subject': _subject.plainText, 'body': _body.plainText},
      });
      if (!mounted) return;
      setState(() => _campaign = campaign);
      _changed();
      if (preview) {
        final next = await _command('preview', _target);
        if (mounted) {
          setState(() {
            _preview = next;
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
    if (preview == null || (preview['count'] as int) <= 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(newsletterText('send')),
        content: Text(
          'NewsletterCampaign.confirm'.tr(
            args: [formatDisplayNumber(preview['count'] as int)],
          ),
        ),
        actions: [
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
        'confirmedCount': preview['count'],
      });
      if (!mounted) return;
      setState(() {
        _campaign = campaign;
        _preview = null;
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
    final senders = _items('senders');
    final message = _preview?['preview'] as Map?;
    final capacity = _catalog?['maxRecipients'] as int?;
    final exceedsCapacity =
        capacity != null && (_preview?['count'] as int? ?? 0) > capacity;
    return AppAlertDialog(
      title: Text(newsletterText('title')),
      onClose: _busy ? null : () => Navigator.pop(context),
      dismissible: !_busy,
      content: SizedBox(
        width: 720,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_notice != null) Text(_notice!),
              if (_catalog?['available'] != true)
                Text(newsletterText('unavailable')),
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: _busy ? null : () => _run(_refresh),
                    child: Text(newsletterText('refresh')),
                  ),
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _loadDraft({
                            'id': const Uuid().v4(),
                            'revision': 0,
                            'formIds': _items('forms').length == 1
                                ? [_items('forms').single['id']]
                                : [],
                          }),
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
                          final data = await _command('get', {
                            'campaignId': item['id'],
                          });
                          if (mounted) _loadDraft(data);
                        }),
                ),
              const Divider(),
              if (_catalog?['verified'] == true &&
                  RightsService.currentOccasionId() == widget.occasionId &&
                  RightsService.currentUnit()?.id != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    onPressed: _busy
                        ? null
                        : () async {
                            final unit = RightsService.currentUnit()?.id;
                            if (unit == null ||
                                RightsService.currentOccasionId() !=
                                    widget.occasionId) {
                              return;
                            }
                            await showOrganizerEmailSenders(context, unit);
                            if (mounted) await _run(_refresh);
                          },
                    child: Text(organizerSenderText('title')),
                  ),
                ),
              TextField(
                controller: _title,
                enabled: _writable,
                decoration: InputDecoration(labelText: newsletterText('name')),
                onChanged: (_) => _changed(),
              ),
              if (_senderId != null ||
                  senders.any((s) => s['verified'] == true))
                DropdownButton<String>(
                  value: _senderId,
                  hint: Text(
                    _catalog?['defaultFrom'] as String? ??
                        newsletterText('defaultSender'),
                  ),
                  isExpanded: true,
                  items: [
                    DropdownMenuItem(
                      value: null,
                      child: Text(
                        _catalog?['defaultFrom'] as String? ??
                            newsletterText('defaultSender'),
                      ),
                    ),
                    if (_senderId != null &&
                        !senders.any(
                          (s) => s['id'] == _senderId && s['verified'] == true,
                        ))
                      DropdownMenuItem(
                        value: _senderId,
                        enabled: false,
                        child: Text(newsletterText('senderDisabled')),
                      ),
                    for (final s in senders.where((s) => s['verified'] == true))
                      DropdownMenuItem(
                        value: s['id'] as String,
                        child: Text(s['address'] as String),
                      ),
                  ],
                  onChanged: !_writable
                      ? null
                      : (value) {
                          _senderId = value;
                          _changed();
                        },
                ),
              if (capacity != null)
                Text('NewsletterCampaign.capacity'.tr(args: ['$capacity'])),
              Text(newsletterText('forms')),
              Wrap(
                spacing: 8,
                children: [
                  for (final form in _items('forms'))
                    FilterChip(
                      label: Text(form['title']?.toString() ?? '${form['id']}'),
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
              if (message != null) ...[
                const Divider(),
                Text(
                  'NewsletterCampaign.recipientCount'.tr(
                    args: [formatDisplayNumber(_preview!['count'] as int)],
                  ),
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
        if (_draft) ...[
          TextButton(
            onPressed: _writable ? _save : null,
            child: Text(newsletterText('save')),
          ),
          TextButton(
            onPressed: _writable ? () => _save(preview: true) : null,
            child: Text(newsletterText('preview')),
          ),
          if (_preview?['testAvailable'] == true)
            TextButton(
              onPressed: _busy || capacity == 0 ? null : _test,
              child: Text(newsletterText('test')),
            ),
          if (_preview != null)
            FilledButton(
              onPressed: _busy || _preview!['count'] == 0 ? null : _confirm,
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
