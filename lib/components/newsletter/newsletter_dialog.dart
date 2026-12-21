import 'dart:async';
import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:festapp_core/formatting.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../_shared/common_strings.dart';
import '../email_delivery/email_delivery_history.dart';
import '../email_delivery/email_delivery_strings.dart';
import '../email_templates/db_email_templates.dart';
import '../email_templates/email_authoring_provider.dart';
import '../email_templates/email_composition_editor.dart';
import '../email_templates/email_preview_html.dart';
import '../email_templates/email_template_model.dart';
import '../eshop/buyer_email_strings.dart';
import '../eshop/views/email_recipient_list.dart';
import '../html/rich_html_editor.dart';
import '../html/rich_html_editor_controller.dart';
import '../images/db_images.dart';
import '../images/image_area.dart';
import '../images/image_upload_input.dart';
import '../../data_services/authorization_capabilities.dart';
import '../organizer_email/organizer_email_senders_dialog.dart';
import '../../data_services/rights_service.dart';
import '../../services/import_file.dart';
import '../../widgets/app_dialog.dart';
import 'newsletter_contacts_dialog.dart';
import 'newsletter_layout_strings.dart';

String newsletterText(String key) => 'NewsletterCampaign.$key'.tr();

class NewsletterDialog extends StatefulWidget {
  const NewsletterDialog({
    this.occasionId,
    this.unitId,
    this.initialFormId,
    this.occasionTitle,
    this.command,
    this.openForms,
    this.openFormsLabel,
    super.key,
  }) : assert(occasionId != null || unitId != null);
  final int? occasionId;
  final Future<void> Function()? openForms;
  final String? openFormsLabel;
  final int? unitId;
  final int? initialFormId;
  final String? occasionTitle;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>)? command;

  @override
  State<NewsletterDialog> createState() => _NewsletterDialogState();
}

class _NewsletterDialogState extends State<NewsletterDialog> {
  final _title = TextEditingController();
  final _actionLabel = TextEditingController();
  final _actionUrl = TextEditingController();
  bool _hasAction = false;
  EmailComposition? _composition;
  int _compositionFormRevision = 0;
  NewsletterLayout _layout = NewsletterLayout.classic;
  final _images = <Map<String, String>>[];
  final _scroll = ScrollController();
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
  bool? _showRecipients;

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
  Timer? _statusTimer;
  int _statusGeneration = 0;
  bool _checkingStatus = false;
  bool _deliveryHistoryOpen = false;
  String? _testState;
  String? _actorId;
  StreamSubscription<AuthState>? _authChanges;
  bool _contextLost = false;
  Timer? _liveTimer;
  int _liveGeneration = 0;
  String? _liveKey;
  Map? _livePreview;
  Map<String, String> _templatePreviews = const {};
  EmailCompositionPalette? _choicePalette;
  bool _liveWaiting = false;
  bool _liveFailed = false;
  bool _liveRequestRunning = false;
  ({Map<String, dynamic> request, int generation})? _livePending;

  static const _activeDelivery = {
    'waiting',
    'pending',
    'retry_wait',
    'preparing',
    'sending',
    'accepted',
    'delay',
  };

  Map<String, dynamic> get _deliveryCounts =>
      (_campaign['counts'] as Map<String, dynamic>?) ?? const {};

  bool get _testInFlight => _activeDelivery.contains(_testState);
  Map? get _testAvailability => _preview?['testAvailability'] as Map?;
  DateTime? get _testRetryAt {
    final availability = _testAvailability;
    if (availability?['status'] != 'daily_limit') return null;
    return DateTime.tryParse(availability?['retryAt'] as String? ?? '');
  }

  bool get _canSendTest {
    final availability = _testAvailability;
    if (availability != null) return availability['status'] == 'ready';
    return _preview?['testAvailable'] == true;
  }

  void _updateTestAvailability(Object? availability) {
    if (availability is Map) _preview?['testAvailability'] = availability;
  }

  String? _testAvailabilityNote(BuildContext context) {
    final availability = _testAvailability;
    switch (availability?['status']) {
      case 'ready':
        return 'NewsletterCampaign.testsRemaining'.tr(
          args: [
            formatDisplayNumber(availability!['remaining'] as int),
            formatDisplayNumber(availability['limit'] as int),
          ],
        );
      case 'unverified':
        return newsletterText('testUnavailable');
      case 'daily_limit':
        final timestamp = _testRetryAt;
        if (timestamp == null) return newsletterText('testLimit');
        final retry = DateTime.fromMillisecondsSinceEpoch(
          ((timestamp.millisecondsSinceEpoch + 59999) ~/ 60000) * 60000,
        );
        final localizations = MaterialLocalizations.of(context);
        return 'NewsletterCampaign.testRetryAt'.tr(
          args: [
            localizations.formatCompactDate(retry),
            localizations.formatTimeOfDay(
              TimeOfDay.fromDateTime(retry),
              alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(
                context,
              ),
            ),
          ],
        );
      case 'capacity':
        return newsletterText('testCapacity');
      default:
        return _canSendTest ? null : newsletterText('testUnavailable');
    }
  }

  bool get _canStop =>
      _campaign['state'] == 'queued' &&
      (_campaign['canStop'] as bool? ??
          _deliveryCounts.keys.any(
            const {
              'waiting',
              'pending',
              'retry_wait',
              'preparing',
              'blocked',
            }.contains,
          ));

  bool get _campaignInFlight =>
      !_draft && _deliveryCounts.keys.any(_activeDelivery.contains);

  String get _campaignStateLabel {
    if (_campaign['state'] == 'stopped') return newsletterText('state_stopped');
    final counts = _deliveryCounts;
    if (counts.containsKey('sending') || counts.containsKey('preparing')) {
      return newsletterText('result_sending');
    }
    for (final state in [
      'pending',
      'retry_wait',
      'waiting',
      'delay',
      'unknown',
    ]) {
      if (counts.containsKey(state)) return _deliveryLabel(state);
    }
    return newsletterText('state_processed');
  }

  String _deliveryLabel(String state) => newsletterText(
    'result_${switch (state) {
      'delivery' || 'open' || 'click' => 'delivered',
      'delay' => 'delayed',
      _ => state,
    }}',
  );

  bool get _needsAudience =>
      _draft && !_dirty && _eligibleIds.isEmpty && (_externalCount ?? 0) == 0;

  void _scheduleStatus() {
    _statusTimer?.cancel();
    if (_busy || _checkingStatus || _deliveryHistoryOpen) return;
    if (_testInFlight || _campaignInFlight) {
      final onlyWaiting =
          !_testInFlight &&
          _deliveryCounts.keys
              .where(_activeDelivery.contains)
              .every((state) => state == 'waiting');
      _statusTimer = Timer(
        Duration(seconds: onlyWaiting ? 30 : 5),
        _pollStatus,
      );
    } else if (_testRetryAt case final retryAt?) {
      final untilRetry = retryAt.difference(DateTime.now());
      _statusTimer = Timer(
        untilRetry.isNegative
            ? const Duration(seconds: 30)
            : untilRetry + const Duration(seconds: 1),
        _pollStatus,
      );
    } else if (_needsAudience) {
      _statusTimer = Timer(const Duration(seconds: 30), _pollStatus);
    }
  }

  Future<void> _pollStatus() async {
    final generation = _statusGeneration;
    _checkingStatus = true;
    try {
      if (!_testInFlight && !_campaignInFlight && _testRetryAt == null) {
        await _refresh(generation: generation);
        return;
      }
      final result = await _command('status', {'campaignId': _campaign['id']});
      if (!mounted || generation != _statusGeneration) return;
      setState(() {
        if (!_draft) _campaign = result;
        _updateTestAvailability(result['testAvailability']);
        if (_testState != null && result['testState'] is String) {
          _testState = result['testState'] as String;
          if (!_testInFlight) _testRequest = null;
        }
      });
    } catch (_) {
      // Keep the last confirmed state visible during a transient read failure.
    } finally {
      _checkingStatus = false;
      if (mounted) _scheduleStatus();
    }
  }

  Future<void> _close({bool openForms = false}) async {
    if (_busy || !mounted) return;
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
  bool get _liveEnabled =>
      _draft &&
      _catalog?['available'] == true &&
      _catalog?['livePreviewAvailable'] == true &&
      !_contextLost;
  List<Map<String, dynamic>> _items(String key) =>
      ((_catalog?[key] as List?) ?? [])
          .map((r) => Map<String, dynamic>.from(r as Map))
          .toList();

  List<EmailCompositionKind> get _compositionKinds =>
      emailCompositionKinds(_catalog?['compositionKinds']);

  List<Map<String, dynamic>> _compositionTargets(EmailCompositionKind kind) =>
      _items('compositionTargets')
          .where((row) => row['kind'] == kind.name)
          .toList();

  List<Map<String, dynamic>> get _compositionActions {
    final composition = _composition;
    if (composition == null) return const [];
    return _compositionTargets(composition.kind)
        .where(
          (row) =>
              row['occasionId'] == composition.occasionId &&
              row['url'] is String,
        )
        .toList();
  }

  @override
  void initState() {
    super.initState();
    _subject = _editor('', EmailTargetField.subject);
    _body = _editor('', EmailTargetField.body);
    if (widget.command == null) {
      final auth = Supabase.instance.client.auth;
      _actorId = auth.currentUser?.id;
      _authChanges = auth.onAuthStateChange.listen((event) {
        if (!mounted || _contextLost || event.session?.user.id == _actorId) {
          return;
        }
        _statusGeneration++;
        _statusTimer?.cancel();
        _liveTimer?.cancel();
        _liveGeneration++;
        setState(() {
          _contextLost = true;
          _catalog = null;
          _preview = null;
          _livePreview = null;
          _templatePreviews = const {};
          _recipients = const [];
        });
      });
    }
    _run(_refresh);
  }

  RichHtmlEditorController _editor(
    String text,
    EmailTargetField field,
  ) => RichHtmlEditorController(
    initialHtml:
        '<p>${const HtmlEscape().convert(text).replaceAll('\n', field == EmailTargetField.subject ? ' ' : '<br>')}</p>',
    owner: const HtmlMediaOwner.none(),
    profile: HtmlContentProfile.emailContent,
    plainTextOnly: true,
    singleLine: field == EmailTargetField.subject,
    authoring: _composition == null
        ? EmailAuthoringProvider(
            EmailTemplateModel(code: 'NEWSLETTER'),
            field: field,
          )
        : null,
  )..addListener(_changed);

  @override
  void dispose() {
    _statusTimer?.cancel();
    _liveTimer?.cancel();
    unawaited(_authChanges?.cancel());
    _scroll.dispose();
    _title.dispose();
    _actionLabel.dispose();
    _actionUrl.dispose();
    _subject.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<Map<String, dynamic>> _command(
    String action, [
    Map<String, dynamic> data = const {},
  ]) async {
    final body = <String, dynamic>{
      'action': action,
      if (widget.occasionId != null)
        'occasionId': widget.occasionId
      else
        'unitId': widget.unitId,
      ...data,
    };
    if (widget.command case final command?) return command(body);
    final client = Supabase.instance.client;
    if (_contextLost ||
        _actorId == null ||
        client.auth.currentUser?.id != _actorId) {
      throw StateError('Newsletter author changed');
    }
    final result = await client.functions.invoke('newsletter', body: body);
    if (_contextLost || client.auth.currentUser?.id != _actorId) {
      throw StateError('Newsletter author changed');
    }
    return Map<String, dynamic>.from(result.data as Map);
  }

  Future<void> _refresh({int? generation}) async {
    final result = await _command('list');
    if (!mounted || (generation != null && generation != _statusGeneration)) {
      return;
    }
    setState(() {
      if (_catalog == null && generation != null) _error = null;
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
        if (_campaign['revision'] == 0 && !_dirty) {
          final initialForm = widget.initialFormId;
          if (initialForm != null && _eligibleIds.contains(initialForm)) {
            _formIds.add(initialForm);
          } else if (_eligibleIds.length == 1) {
            _formIds.add(_eligibleIds.single);
          }
        }
      }
    });
    _scheduleLivePreview();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    _statusGeneration++;
    _statusTimer?.cancel();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await task();
    } on FunctionException catch (error) {
      final details = error.details is Map ? error.details as Map : null;
      final code = details?['code'];
      final testAvailability = details?['testAvailability'];
      if (mounted && _preview != null && testAvailability is Map) {
        setState(() => _updateTestAvailability(testAvailability));
        return;
      }
      final key = switch (code) {
        'newsletter_audience_limit' => 'audienceLimit',
        'newsletter_stale_preview' || 'newsletter_stale_draft' => 'stale',
        'newsletter_test_address_unverified' => 'testUnavailable',
        'newsletter_test_limit' => 'testLimit',
        'newsletter_invalid_sender' => 'invalidSender',
        'newsletter_send_budget' || 'abuse_limit_exceeded' => 'budget',
        _ => 'error',
      };
      if (mounted) {
        setState(() {
          _error = code == 'newsletter_invalid_image'
              ? NewsletterLayoutStrings.invalidImage
              : code == 'newsletter_invalid_target'
              ? emailCompositionText('chooseTarget')
              : code == 'newsletter_composition_unavailable'
              ? emailCompositionText('unavailable')
              : code == 'newsletter_composition_required'
              ? emailCompositionText('outdated')
              : newsletterText(key);
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = newsletterText('error'));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _scheduleStatus();
        if (_error != null || _notice != null) _showFeedback();
      }
    }
  }

  void _showFeedback() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _changed({bool dirty = true}) {
    if (!mounted) return;
    _statusGeneration++;
    _statusTimer?.cancel();
    setState(() {
      _dirty = dirty;
      _error = null;
      _notice = null;
      _preview = null;
      _recipients = const [];
      _showRecipients = null;
      _confirmRequest = null;
      _testRequest = null;
      _testState = null;
    });
    _scheduleStatus();
    _scheduleLivePreview();
  }

  Map<String, Object> _messageDraft({required bool withAction}) => {
    'subject': _subject.plainText,
    'body': _body.plainText,
    'layout': _layout.name,
    if (_composition case final composition?)
      'composition': composition.toJson(),
    if (_images.isNotEmpty)
      'images': [
        for (final image in _images) {...image},
      ],
    if (withAction)
      'action': {
        'label': _actionLabel.text.trim(),
        'url': _actionUrl.text.trim(),
      },
  };

  void _scheduleLivePreview() {
    if (!_liveEnabled || _preview != null) return;
    final link = Uri.tryParse(_actionUrl.text.trim());
    final withAction =
        _hasAction &&
        _actionLabel.text.trim().isNotEmpty &&
        link != null &&
        link.scheme == 'https' &&
        link.host.isNotEmpty &&
        link.userInfo.isEmpty &&
        (_composition == null ||
            _compositionActions.any(
              (row) => row['url'] == _actionUrl.text.trim(),
            ));
    final request = <String, dynamic>{
      'campaignId': _campaign['id'],
      'formIds': _formIds.toList()..sort(),
      'senderId': _senderId,
      if (_choicePalette case final colors?)
        'choicePalette': {
          'primary': colors.primary,
          'secondary': colors.secondary,
        },
      'draft': _messageDraft(withAction: withAction),
    };
    final key = jsonEncode(request);
    if (key == _liveKey) return;
    _liveKey = key;
    _liveTimer?.cancel();
    final generation = ++_liveGeneration;
    setState(() {
      _liveWaiting = true;
      _liveFailed = false;
    });
    _liveTimer = Timer(const Duration(milliseconds: 450), () async {
      await _renderLivePreview(request, generation);
    });
  }

  Future<void> _renderLivePreview(
    Map<String, dynamic> request,
    int generation,
  ) async {
    bool current() => mounted && _liveEnabled && generation == _liveGeneration;
    if (!current()) return;
    if (_liveRequestRunning) {
      _livePending = (request: request, generation: generation);
      return;
    }
    _liveRequestRunning = true;
    try {
      final data = await _command('renderDraft', request);
      final message = data['preview'] as Map;
      final tiles = data['templatePreviews'] as Map?;
      if (!current()) return;
      setState(() {
        _livePreview = message;
        _templatePreviews = tiles == null
            ? const {}
            : Map<String, String>.from(tiles);
        _liveWaiting = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _livePreview = null;
        _liveWaiting = false;
        _liveFailed = true;
        _liveKey = null;
      });
    } finally {
      _liveRequestRunning = false;
      final next = _livePending;
      _livePending = null;
      if (next != null)
        unawaited(_renderLivePreview(next.request, next.generation));
    }
  }

  void _loadDraft(Map<String, dynamic> data) {
    final draft = data['draft'] as Map? ?? {};
    setState(() {
      _campaign = data;
      _livePreview = null;
      _templatePreviews = const {};
      _liveKey = null;
      _composition = EmailComposition.fromJson(draft['composition']);
      _choicePalette = _composition?.palette;
      _compositionFormRevision++;
      _layout = NewsletterLayout.values.byName(
        draft['layout'] as String? ?? 'classic',
      );
      _images
        ..clear()
        ..addAll([
          for (final image in draft['images'] as List? ?? const [])
            {
              'url': image['url'] as String,
              'alt': image['alt'] as String? ?? '',
            },
        ]);
      final action = draft['action'] as Map?;
      _hasAction = action != null;
      _actionLabel.text = action?['label'] as String? ?? '';
      _actionUrl.text = action?['url'] as String? ?? '';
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
    });
    _replaceEditors(
      draft['subject'] as String? ?? '',
      draft['body'] as String? ?? '',
    );
    _changed(dirty: false);
  }

  void _replaceEditors(String subject, String body) {
    final previousSubject = _subject;
    final previousBody = _body;
    _subject = _editor(subject, EmailTargetField.subject);
    _body = _editor(body, EmailTargetField.body);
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
      _showFeedback();
      return;
    }
    final label = _actionLabel.text.trim();
    final url = _actionUrl.text.trim();
    final composition = _composition;
    if (composition != null) {
      if (!composition.complete ||
          !_compositionKinds.contains(composition.kind) ||
          !_compositionTargets(composition.kind)
              .any((row) => row['occasionId'] == composition.occasionId)) {
        setState(() => _error = emailCompositionText('complete'));
        _showFeedback();
        return;
      }
      if (_layout == NewsletterLayout.featured &&
          (_images.length != 1 ||
              (_images.single['alt'] ?? '').trim().isEmpty)) {
        setState(() => _error = emailCompositionText('onePhoto'));
        _showFeedback();
        return;
      }
      if ((_hasAction &&
              !_compositionActions.any((row) => row['url'] == url)) ||
          (!_hasAction &&
              composition.kind == EmailCompositionKind.invitation)) {
        setState(() => _error = emailCompositionText('chooseTarget'));
        _showFeedback();
        return;
      }
    }
    final uri = Uri.tryParse(url);
    if (_hasAction &&
        (label.isEmpty ||
            uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.authority.contains('@') ||
            RegExp(r'\s').hasMatch(url))) {
      setState(() => _error = NewsletterLayoutStrings.invalidAction);
      _showFeedback();
      return;
    }
    await _run(() async {
      final campaign = await _command('save', {
        ..._target,
        'title': _title.text,
        'formIds': _formIds.toList(),
        if (_externalCount != null) 'includeExternal': _includeExternal,
        'senderId': _senderId,
        'draft': _messageDraft(withAction: _hasAction),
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

  Future<void> _refreshTestAvailability() => _run(() async {
    final result = await _command('status', {'campaignId': _campaign['id']});
    if (mounted) {
      setState(() => _updateTestAvailability(result['testAvailability']));
    }
  });

  Future<void> _test() async {
    if (!_canSendTest || _testInFlight) return;
    _testRequest ??= const Uuid().v4();
    await _run(() async {
      final result = await _command('test', {
        ..._target,
        'requestId': _testRequest,
      });
      if (!mounted) return;
      setState(() {
        _testState = 'pending';
        _updateTestAvailability(result['testAvailability']);
      });
      _showFeedback();
      await _refresh();
    });
  }

  Future<void> _campaigns() async {
    await _run(_refresh);
    if (!mounted) return;
    final campaigns = _items('campaigns');
    final selection = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(newsletterText('title')),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final item in campaigns)
                  ListTile(
                    selected: item['id'] == _campaign['id'],
                    leading: Icon(
                      item['state'] == 'draft'
                          ? Icons.drafts_outlined
                          : Icons.send_outlined,
                    ),
                    title: Text(item['title'] as String),
                    subtitle: Text(
                      item['counts']?['waiting'] is int
                          ? "${newsletterText('result_waiting')} ${formatDisplayNumber(item['counts']['waiting'] as int)}"
                          : newsletterText('state_${item['state']}'),
                    ),
                    onTap: () => Navigator.pop(context, item),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (selection == null || !mounted) return;
    await _run(() async {
      final data = await _command('get', {'campaignId': selection['id']});
      if (mounted) _loadDraft(data);
    });
  }

  void _newDraft() {
    if (_busy || !mounted) return;
    _loadDraft({
      'id': const Uuid().v4(),
      'revision': 0,
      'formIds': _eligibleIds.length == 1 ? [_eligibleIds.single] : [],
    });
  }

  void _selectLayout(NewsletterLayout layout) {
    if (!_writable || layout == _layout) return;
    if (_images.length > layout.imageLimit) {
      _images.removeRange(layout.imageLimit, _images.length);
    }
    _layout = layout;
    _changed();
  }

  void _selectComposition(NewsletterTemplatePreset? preset) {
    final previous = _composition;
    if (!_writable || previous?.effectiveNewsletterPreset == preset) return;
    if (preset == null) {
      _newDraft();
      return;
    }
    final kind = preset.kind;
    if (!_compositionKinds.contains(kind)) return;
    final sameKind = previous?.kind == kind;
    final occasion = previous?.occasionId;
    final retainedOccasion =
        _compositionTargets(kind).any((row) => row['occasionId'] == occasion)
        ? occasion
        : null;
    _composition = EmailComposition(
      kind,
      preset: preset,
      fields: previous?.fields ?? const {},
      occasionId: retainedOccasion,
      palette: _choicePalette,
    );
    _compositionFormRevision++;
    if (previous == null) {
      if (_images.length > 1) _images.removeRange(1, _images.length);
      _layout = _images.isEmpty
          ? NewsletterLayout.classic
          : NewsletterLayout.featured;
      _replaceEditors(_subject.plainText, _body.plainText);
    }
    if (!sameKind) {
      _actionUrl.clear();
      _actionLabel.clear();
      _hasAction = kind == EmailCompositionKind.invitation;
      if (_hasAction && _compositionActions.length == 1) {
        _actionUrl.text = _compositionActions.single['url'] as String;
      }
    }
    _changed();
  }

  void _selectCompositionOccasion(int? id) {
    final composition = _composition;
    if (composition == null || id == null || id == composition.occasionId)
      return;
    final target = _compositionTargets(composition.kind)
        .firstWhere((row) => row['occasionId'] == id);
    _composition = composition.selectOccasion(
      id,
      when: emailCompositionEventTime(context, target['localStartTime']),
      where: target['venue'] as String?,
    );
    _compositionFormRevision++;
    _actionUrl.clear();
    if (composition.kind == EmailCompositionKind.invitation) {
      _hasAction = true;
      if (_compositionActions.length == 1) {
        _actionUrl.text = _compositionActions.single['url'] as String;
      }
    } else {
      _hasAction = false;
    }
    _changed();
  }

  Widget _compositionOccasion(EmailComposition composition) {
    final occasions = {
      for (final row in _compositionTargets(composition.kind))
        if (row['occasionId'] case final int id)
          id: (row['occasionTitle'] ?? row['title']).toString(),
    };
    return InputDecorator(
      decoration: InputDecoration(
        labelText: emailCompositionText('occasion'),
        border: const OutlineInputBorder(),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          isDense: true,
          isExpanded: true,
          hint: Text(emailCompositionText('chooseOccasion')),
          value: occasions.containsKey(composition.occasionId)
              ? composition.occasionId
              : null,
          items: [
            for (final entry in occasions.entries)
              DropdownMenuItem(
                value: entry.key,
                child: Text(entry.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _writable ? _selectCompositionOccasion : null,
        ),
      ),
    );
  }

  Widget _compositionAction() {
    final targets = {
      for (final row in _compositionActions)
        row['url'] as String: row['title'] as String? ?? row['url'] as String,
    };
    return InputDecorator(
      decoration: InputDecoration(
        labelText: NewsletterLayoutStrings.url,
        border: const OutlineInputBorder(),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          isDense: true,
          isExpanded: true,
          value: targets.containsKey(_actionUrl.text) ? _actionUrl.text : null,
          hint: Text(emailCompositionText('chooseTarget')),
          items: [
            for (final entry in targets.entries)
              DropdownMenuItem(
                value: entry.key,
                child: Text(entry.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _writable
              ? (url) {
                  if (url == null) return;
                  _actionUrl.text = url;
                  _changed();
                }
              : null,
        ),
      ),
    );
  }

  Widget _layoutChoices() {
    final colors = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final layout in NewsletterLayout.values)
          if (_composition == null || layout != NewsletterLayout.gallery) ...[
            if (layout != NewsletterLayout.classic) const SizedBox(width: 8),
            Expanded(
              child: Semantics(
                selected: layout == _layout,
                child: OutlinedButton(
                  key: ValueKey('newsletter-layout-${layout.name}'),
                  onPressed: _writable ? () => _selectLayout(layout) : null,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      vertical: 10,
                      horizontal: 4,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    backgroundColor: layout == _layout
                        ? colors.primaryContainer
                        : null,
                    foregroundColor: layout == _layout
                        ? colors.onPrimaryContainer
                        : colors.onSurface,
                    side: BorderSide(
                      color: layout == _layout
                          ? colors.primary
                          : colors.outlineVariant,
                    ),
                  ),
                  child: Text(layout.label, textAlign: TextAlign.center),
                ),
              ),
            ),
          ],
      ],
    );
  }

  Widget _photos() {
    final id = _campaign['id'];
    final occasion = widget.occasionId;
    final unit = _unitId;
    final canUpload = occasion == null
        ? unit != null &&
              RightsService.hasCapability(
                AuthorizationCapabilities.mediaUnitWrite,
              )
        : RightsService.currentOccasionId() != occasion ||
              RightsService.hasCapability(
                AuthorizationCapabilities.mediaOccasionWrite,
              );
    Future<String?> uploadPhoto(
      ImportFile file, {
      Map<String, String>? replacing,
    }) async {
      bool current() =>
          mounted &&
          widget.occasionId == occasion &&
          _unitId == unit &&
          _campaign['id'] == id;
      if (!current() || !_writable || !canUpload) return null;
      String? uploadedUrl;
      await _run(() async {
        final bytes = await ImageUploadInput.readFile(file);
        if (!current()) return;
        final url = await DbImages.uploadImage(
          bytes,
          occasion,
          occasion == null ? unit : null,
          profile: ImageUploadProfile.banner,
        );
        if (!current()) return;
        final thumbnail = {'url': url, 'alt': ''};
        if (replacing == null) {
          _images.add(thumbnail);
        } else {
          final index = _images.indexOf(replacing);
          if (index < 0) return;
          _images[index] = thumbnail;
        }
        uploadedUrl = url;
        _changed();
      });
      return uploadedUrl;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final image in _images)
          Padding(
            key: ObjectKey(image),
            padding: const EdgeInsets.only(top: 12),
            child: Column(
              children: [
                ImageArea(
                  enabled: _writable,
                  imageUrl: image['url'],
                  dropEnabled: canUpload,
                  onFileSelected: (file) => uploadPhoto(file, replacing: image),
                  onRemove: () {
                    _images.remove(image);
                    _changed();
                  },
                ),
                const SizedBox(height: 8),
                TextFormField(
                  enabled: _writable,
                  initialValue: image['alt'],
                  maxLength: 160,
                  decoration: InputDecoration(
                    border: const OutlineInputBorder(),
                    labelText: NewsletterLayoutStrings.alt,
                  ),
                  onChanged: (value) {
                    image['alt'] = value;
                    _changed();
                  },
                ),
              ],
            ),
          ),
        if (_draft && _images.length < _layout.imageLimit && canUpload)
          ImageArea(
            key: ValueKey((id, _layout, _images.length)),
            imageUrl: null,
            enabled: _writable,
            dropHeight: 116,
            dropMargin: const EdgeInsets.only(top: 12),
            allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp', 'gif'],
            onRemove: () {},
            onFileSelected: (file) async {
              // The parent list owns image previews. This remains an empty drop zone.
              await uploadPhoto(file);
              return null;
            },
          ),
      ],
    );
  }

  Widget _compose({required bool inlineLive}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: _title,
        enabled: _writable,
        decoration: InputDecoration(
          labelText: newsletterText('name'),
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) => _changed(),
      ),
      if (_compositionKinds.isNotEmpty || _composition != null) ...[
        const SizedBox(height: 16),
        EmailPalettePicker(
          colors: _choicePalette,
          enabled: _writable,
          onChanged: (colors) {
            _choicePalette = colors;
            _composition = _composition?.withPalette(colors);
            _changed();
          },
        ),
        const SizedBox(height: 8),
        EmailCompositionCards(
          kinds: _compositionKinds,
          selected: _composition?.effectiveNewsletterPreset,
          previews: _templatePreviews,
          enabled: _writable,
          onSelected: _selectComposition,
          imageSources: _livePreview == null
              ? const {}
              : EmailAuthoringContext(
                  senderAddress: _livePreview!['from'] as String,
                  wrapperHtml: _livePreview!['wrapperHtml'] as String?,
                ).bannerImageSources,
        ),
      ],
      if (_composition case final composition?) ...[
        const SizedBox(height: 16),
        _compositionOccasion(composition),
        EmailCompositionFields(
          key: ValueKey(_compositionFormRevision),
          value: composition,
          enabled: _writable,
          showPalette: false,
          onChanged: (value) {
            _composition = value;
            _changed();
          },
        ),
      ],
      if (_draft) ...[
        const SizedBox(height: 16),
        Text(
          NewsletterLayoutStrings.layout,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 8),
        _layoutChoices(),
        if (_layout != NewsletterLayout.classic && _images.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              newsletterText('layoutPhotoHint'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
      ],
      if (inlineLive && _liveEnabled) ...[
        const SizedBox(height: 16),
        _livePanel(),
      ],
      for (final (label, editor) in [
        ('subject', _subject),
        ('body', _body),
      ]) ...[
        if (label == 'body' && _layout == NewsletterLayout.featured) _photos(),
        const SizedBox(height: 20),
        InputDecorator(
          decoration: InputDecoration(
            labelText: newsletterText(label),
            floatingLabelBehavior: FloatingLabelBehavior.always,
            contentPadding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
            border: const OutlineInputBorder(),
          ),
          child: RichHtmlEditor(
            key: ObjectKey(editor),
            controller: editor,
            enabled: _writable,
          ),
        ),
      ],
      if (_layout == NewsletterLayout.gallery) _photos(),
      if (_composition?.kind != EmailCompositionKind.invitation &&
          (_draft || _hasAction))
        SwitchListTile(
          key: const ValueKey('newsletter-action'),
          contentPadding: EdgeInsets.zero,
          title: Text(NewsletterLayoutStrings.action),
          value: _hasAction,
          onChanged:
              !_writable ||
                  (_composition != null && _compositionActions.isEmpty)
              ? null
              : (enabled) {
                  _hasAction = enabled;
                  if (enabled && _compositionActions.length == 1) {
                    _actionUrl.text =
                        _compositionActions.single['url'] as String;
                  }
                  _changed();
                },
        ),
      if (_hasAction) ...[
        TextField(
          key: const ValueKey('newsletter-action-label'),
          enabled: _writable,
          controller: _actionLabel,
          maxLength: 80,
          decoration: InputDecoration(
            labelText: NewsletterLayoutStrings.label,
            border: const OutlineInputBorder(),
          ),
          onChanged: (_) => _changed(),
        ),
        const SizedBox(height: 8),
        if (_composition != null)
          _compositionAction()
        else
          TextField(
            key: const ValueKey('newsletter-action-url'),
            enabled: _writable,
            controller: _actionUrl,
            keyboardType: TextInputType.url,
            autocorrect: false,
            maxLength: 2048,
            decoration: InputDecoration(
              labelText: NewsletterLayoutStrings.url,
              hintText: 'https://',
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => _changed(),
          ),
      ],
    ],
  );

  Future<void> _showDeliveryHistory() async {
    final campaignId = _campaign['id'] as String;
    _deliveryHistoryOpen = true;
    _statusTimer?.cancel();
    try {
      await showDialog<void>(
        context: context,
        builder: (_) => EmailDeliveryHistory(
          campaignId: campaignId,
          refreshInterval: Duration(seconds: _campaignInFlight ? 5 : 30),
          read: (action, params) => _command(action, params),
        ),
      );
    } finally {
      _deliveryHistoryOpen = false;
      if (mounted) _scheduleStatus();
    }
  }

  Widget _delivery(
    List<Map<String, dynamic>> forms,
    List<Map<String, dynamic>> senders,
    bool senderMissing,
  ) {
    final heading = Theme.of(context).textTheme.titleMedium;
    final externalCount = _externalCount;
    final hasSources = forms.isNotEmpty || (externalCount ?? 0) > 0;
    final unitId = _unitId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_draft) ...[
          Semantics(
            liveRegion: true,
            child: Text(_campaignStateLabel, style: heading),
          ),
          for (final entry in _deliveryCounts.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Expanded(child: Text(_deliveryLabel(entry.key))),
                  Text(formatDisplayNumber(entry.value as int)),
                ],
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              onPressed: _showDeliveryHistory,
              icon: const Icon(Icons.history),
              label: Text(EmailDeliveryStrings.history),
            ),
          ),
          const Divider(height: 28),
        ],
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
              onChanged: !_writable || (externalCount == 0 && !_includeExternal)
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
            const Divider(height: 24),
            Text(newsletterText('forms'), style: heading),
          ],
          if (forms.isEmpty) ...[
            Text(
              externalCount == null
                  ? newsletterText('noForms')
                  : newsletterContactsText('noForms'),
            ),
            if (widget.openForms != null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.icon(
                  onPressed: _busy ? null : () => _close(openForms: true),
                  icon: const Icon(Icons.settings_outlined),
                  label: Text(
                    widget.openFormsLabel ?? newsletterText('openForms'),
                  ),
                ),
              ),
          ] else ...[
            Text(
              externalCount == null
                  ? newsletterText('audienceHint')
                  : newsletterContactsText('formsHelp'),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final form in forms)
                  FilterChip(
                    label: Text(
                      [
                        if (widget.occasionId == null &&
                            form['occasionTitle'] != null)
                          form['occasionTitle'],
                        form['title'] ?? form['id'],
                      ].join(' · '),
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
          const Divider(height: 28),
        ],
        Text(newsletterText('sender'), style: heading),
        if (_senderId != null || senders.any((s) => s['verified'] == true))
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
              for (final s in senders.where((s) => s['verified'] == true))
                DropdownMenuItem(
                  value: s['id'] as String,
                  child: Text(
                    s['address'] as String,
                    overflow: TextOverflow.ellipsis,
                  ),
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
        if (_draft && _catalog?['verified'] == true && unitId != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () async {
                      if (_unitId != unitId) return;
                      await showOrganizerEmailSenders(context, unitId);
                      if (mounted) await _run(_refresh);
                    },
              child: Text(organizerSenderText('title')),
            ),
          ),
      ],
    );
  }

  Widget _reviewRecipients(int selectedCount, int? capacity, bool wide) {
    final showRecipients = _recipients.isNotEmpty && (_showRecipients ?? wide);
    final recipientNames = _preview?['recipientNames'] as List?;
    final exceedsCapacity = capacity != null && selectedCount > capacity;
    final externalCount = _externalCount;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'NewsletterCampaign.recipientCount'.tr(
            args: [
              formatDisplayNumber(selectedCount),
              formatDisplayNumber(_recipients.length),
            ],
          ),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (_recipients.isEmpty)
          Text(
            externalCount == null
                ? newsletterText('noRecipients')
                : newsletterContactsText('noEligibleContacts'),
          ),
        if (_testAvailabilityNote(context) case final note?)
          Semantics(liveRegion: true, child: Text(note)),
        if (selectedCount < _recipients.length)
          Text(BuyerEmailStrings.excluded(_recipients.length - selectedCount)),
        if (_recipients.isNotEmpty)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: _busy
                  ? null
                  : () => setState(() => _showRecipients = !showRecipients),
              icon: Icon(
                showRecipients ? Icons.expand_less : Icons.expand_more,
              ),
              label: Text(
                showRecipients
                    ? BuyerEmailStrings.hideRecipients
                    : BuyerEmailStrings.editRecipients,
              ),
            ),
          ),
        if (showRecipients)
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
                      recipientNames[int.parse(recipient.id)] as String?,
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
        if (capacity != null) ...[
          const Divider(height: 24),
          Text(
            'NewsletterCampaign.capacity'.tr(
              args: [formatDisplayNumber(capacity)],
            ),
          ),
        ],
        if (exceedsCapacity) Text(newsletterText('automatic')),
      ],
    );
  }

  Widget _message(Map message, int selectedCount) {
    final authoring = EmailAuthoringContext(
      senderAddress: message['from'] as String,
      wrapperHtml: message['wrapperHtml'] as String?,
    );
    final imageSources = {
      ...authoring.bannerImageSources,
      ...?(message['imageSources'] as List?)?.whereType<String>(),
    };
    if (_composition != null) {
      return EmailCompositionPreview(
        message: message,
        recipientLabel: BuyerEmailStrings.recipients(selectedCount),
        imageSources: imageSources,
      );
    }
    return Column(
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Text(
            NewsletterLayoutStrings.footer,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: 8),
        EmailReceivedMessage(
          senderAddress: authoring.senderAddress,
          recipientLabel: BuyerEmailStrings.recipients(selectedCount),
          subject: message['subject'] as String,
          html: message['html'] as String,
          preserveMessageColors: true,
          allowedRemoteImageSources: imageSources,
        ),
      ],
    );
  }

  Widget _liveMessage(Map message) {
    final authoring = EmailAuthoringContext(
      senderAddress: message['from'] as String,
      wrapperHtml: message['wrapperHtml'] as String?,
    );
    return EmailCompositionPreview(
      message: message,
      imageSources: {
        ...authoring.bannerImageSources,
        ...?(message['imageSources'] as List?)?.whereType<String>(),
      },
    );
  }

  Widget _livePanel() {
    final message = _livePreview;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                newsletterText('livePreview'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (message != null)
              IconButton(
                tooltip: newsletterText('expandLivePreview'),
                icon: const Icon(Icons.open_in_full),
                onPressed: _liveWaiting
                    ? null
                    : () => showDialog<void>(
                        context: context,
                        builder: (context) => AppAlertDialog(
                          title: Text(newsletterText('livePreview')),
                          content: SizedBox(
                            width: 680,
                            child: SingleChildScrollView(
                              child: _liveMessage(message),
                            ),
                          ),
                        ),
                      ),
              ),
          ],
        ),
        if (_liveWaiting) const LinearProgressIndicator(),
        if (_liveFailed)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: _scheduleLivePreview,
              icon: const Icon(Icons.refresh),
              label: Text(newsletterText('retryLivePreview')),
            ),
          ),
        if (message != null) ...[
          const SizedBox(height: 8),
          _liveMessage(message),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_contextLost) {
      return AppAlertDialog(
        title: Text(newsletterText('title')),
        content: Text(newsletterText('unavailable')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      );
    }
    final forms = _items('forms');
    final hasSources = forms.isNotEmpty || (_externalCount ?? 0) > 0;
    final senders = _items('senders');
    final message = _preview?['preview'] as Map?;
    final capacity = _catalog?['maxRecipients'] as int?;
    final selectedCount = _selectedCount;
    final senderMissing =
        _senderId != null &&
        !senders.any((s) => s['id'] == _senderId && s['verified'] == true);
    final canSave = _writable && !senderMissing && _hasAudience;
    final theme = Theme.of(context);
    final showEditor =
        hasSources ||
        !_draft ||
        _campaign['revision'] != 0 ||
        _dirty ||
        _liveEnabled;
    final title = message != null
        ? 'review'
        : _draft && showEditor
        ? 'compose'
        : 'title';
    final actions = <Widget>[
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
        TextButton(
          onPressed:
              !canSave ||
                  !_canSendTest ||
                  _testInFlight ||
                  (_testAvailability == null && capacity == 0)
              ? null
              : _test,
          child: Text(newsletterText('test')),
        ),
        if (_testAvailability != null && !_canSendTest)
          TextButton(
            onPressed: _busy ? null : _refreshTestAvailability,
            child: Text(newsletterText('refreshTest')),
          ),
        FilledButton(
          onPressed: !canSave || selectedCount == 0 ? null : _confirm,
          child: Text(newsletterText('send')),
        ),
      ],
      if (_canStop)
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
    ];
    return AppDialog(
      onClose: _close,
      dismissible: !_busy,
      insetPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      constraints: BoxConstraints(
        maxWidth: showEditor ? 1060 : 560,
        maxHeight: 840,
      ),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final wide = bounds.maxWidth >= 820;
          final padding = wide ? 24.0 : 16.0;
          final content = message != null
              ? _message(message, selectedCount)
              : showEditor
              ? _compose(inlineLive: !wide)
              : null;
          final settings = Material(
            borderRadius: BorderRadius.circular(12),
            color: theme.colorScheme.surfaceContainerLow,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: message != null
                  ? _reviewRecipients(selectedCount, capacity, wide)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (wide && _liveEnabled) ...[
                          _livePanel(),
                          const Divider(height: 32),
                        ],
                        _delivery(forms, senders, senderMissing),
                      ],
                    ),
            ),
          );
          final footer = Padding(
            padding: EdgeInsets.symmetric(horizontal: padding, vertical: 12),
            child: AppDialogActions(actions: actions),
          );
          final short = bounds.maxHeight < 460;
          final header = Padding(
            padding: EdgeInsets.fromLTRB(padding, 12, 8, 12),
            child: AppDialogHeader(
              onClose: _close,
              closeEnabled: !_busy,
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    newsletterText(title),
                    textAlign: TextAlign.start,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (widget.occasionTitle?.trim().isNotEmpty == true)
                    Text(
                      widget.occasionTitle!,
                      style: theme.textTheme.bodyMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
              actions: [
                if (message == null) ...[
                  if (_items('campaigns').isNotEmpty)
                    if (wide)
                      TextButton.icon(
                        onPressed: _busy ? null : _campaigns,
                        icon: const Icon(Icons.history),
                        label: Text(newsletterText('title')),
                      )
                    else
                      IconButton(
                        onPressed: _busy ? null : _campaigns,
                        icon: const Icon(Icons.history),
                        tooltip: newsletterText('title'),
                      ),
                  if (hasSources && (_campaign['revision'] != 0 || _dirty))
                    IconButton(
                      onPressed: _busy ? null : _newDraft,
                      icon: const Icon(Icons.note_add_outlined),
                      tooltip: newsletterText('newDraft'),
                    ),
                ],
              ],
            ),
          );
          final body = SingleChildScrollView(
            controller: _scroll,
            key: ValueKey((_campaign['id'], message != null, _draft)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (short) header,
                Padding(
                  key: const ValueKey('newsletter-content'),
                  padding: EdgeInsets.all(padding),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_notice != null || _error != null)
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text(
                              _error ?? _notice!,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: _error == null
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.error,
                              ),
                            ),
                          ),
                        ),
                      if (_testState case final testState?)
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text(
                              'NewsletterCampaign.testStatus'.tr(
                                args: [_deliveryLabel(testState)],
                              ),
                            ),
                          ),
                        ),
                      if (_catalog != null && _catalog?['available'] != true)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(newsletterText('unavailable')),
                        ),
                      if (_catalog != null)
                        if (content == null)
                          settings
                        else if (wide)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                flex: message == null || _composition != null
                                    ? 3
                                    : 1,
                                child: content,
                              ),
                              const SizedBox(width: 24),
                              Expanded(
                                flex: message == null || _composition != null
                                    ? 2
                                    : 1,
                                child: settings,
                              ),
                            ],
                          )
                        else ...[
                          if (message == null && _draft) content else settings,
                          const SizedBox(height: 20),
                          if (message == null && _draft) settings else content,
                        ],
                    ],
                  ),
                ),
                if (short && actions.isNotEmpty) footer,
              ],
            ),
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!short) header,
              if (_busy)
                const LinearProgressIndicator()
              else
                const Divider(height: 1),
              Flexible(child: body),
              if (!short && actions.isNotEmpty) ...[
                const Divider(height: 1),
                footer,
              ],
            ],
          );
        },
      ),
    );
  }
}
