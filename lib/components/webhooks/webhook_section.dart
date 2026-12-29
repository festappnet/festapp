import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/_shared/copy_button.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/widgets/warning_panel.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';

import 'webhook_service.dart';
import 'webhook_strings.dart';

String _date(BuildContext context, dynamic value) {
  final date = DateTime.tryParse(value?.toString() ?? '');
  return date == null
      ? '—'
      : DateFormat.yMd(context.locale.toString())
            .add_jm()
            .format(date.toLocal());
}

String _result(
  Map row, {
  String statusKey = 'httpStatus',
  String errorKey = 'error',
}) => [
  if (row[statusKey] != null) 'HTTP ${row[statusKey]}',
  if (row[errorKey] != null) WebhookStrings.value(row[errorKey]),
].join(' · ');

TextStyle? _muted(BuildContext context) {
  final theme = Theme.of(context);
  return theme.textTheme.bodySmall?.copyWith(
    color: theme.colorScheme.onSurfaceVariant,
    height: 1.45,
  );
}

BoxDecoration _outline(BuildContext context) => BoxDecoration(
  borderRadius: BorderRadius.circular(8),
  border: Border.all(color: Theme.of(context).dividerColor),
);

const _buttonSize = Size(48, 48);

/// Subscription and delivery states share one icon and color vocabulary.
Widget _stateIcon(BuildContext context, String state, {double size = 20}) {
  final (icon, color) = switch (state) {
    'active' || 'succeeded' => (
      Icons.check_circle_outline,
      ThemeConfig.greenColor(context),
    ),
    'paused' => (Icons.pause_circle_outline, ThemeConfig.warningColor(context)),
    'disabled' ||
    'exhausted' ||
    'blocked' => (Icons.error_outline, ThemeConfig.redColor(context)),
    _ => (Icons.schedule, Theme.of(context).colorScheme.onSurfaceVariant),
  };
  return Icon(icon, color: color, size: size);
}

class _StateLabel extends StatelessWidget {
  final String state;
  const _StateLabel(this.state);
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _stateIcon(context, state),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          WebhookStrings.value(state),
          style: Theme.of(context).textTheme.titleSmall,
        ),
      ),
    ],
  );
}

/// Binds all routes in one webhook flow to the original authorization context.
class _WebhookAccess extends ValueNotifier<bool> {
  final int occasionId;
  final String? actor = RightsService.currentUser()?.id;

  _WebhookAccess(this.occasionId) : super(true) {
    _check();
    RightsService.occasionLinkModelNotifier.addListener(_check);
  }

  static bool canManage(int occasionId) =>
      RightsService.currentOccasionId() == occasionId &&
      RightsService.currentUser()?.id != null &&
      RightsService.hasCapability(
        AuthorizationCapabilities.ordersWebhooksWrite,
      );

  void _check() {
    if (value &&
        (!canManage(occasionId) || actor != RightsService.currentUser()?.id)) {
      value = false;
    }
  }

  Future<T?> show<T>(
    BuildContext context,
    WidgetBuilder builder, {
    bool barrierDismissible = false,
  }) async {
    if (!value) return null;
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (context) => ValueListenableBuilder<bool>(
        valueListenable: this,
        builder: (context, allowed, _) => allowed
            ? builder(context)
            : AppAlertDialog(
                title: Text(WebhookStrings.title),
                content: Text(WebhookStrings.forbidden),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(WebhookStrings.close),
                  ),
                ],
              ),
      ),
    );
  }

  @override
  void dispose() {
    RightsService.occasionLinkModelNotifier.removeListener(_check);
    super.dispose();
  }
}

class WebhookSection extends StatelessWidget {
  final int occasionId;
  final WebhookService service;
  const WebhookSection({
    super.key,
    required this.occasionId,
    this.service = const WebhookService(),
  });
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: RightsService.occasionLinkModelNotifier,
    builder: (context, _, child) => _WebhookAccess.canManage(occasionId)
        ? _WebhookList(
            key: ValueKey((occasionId, RightsService.currentUser()?.id)),
            occasionId: occasionId,
            service: service,
          )
        : const SizedBox.shrink(),
  );
}

class _WebhookList extends StatefulWidget {
  final int occasionId;
  final WebhookService service;
  const _WebhookList({
    super.key,
    required this.occasionId,
    required this.service,
  });
  @override
  State<_WebhookList> createState() => _WebhookListState();
}

class _WebhookListState extends State<_WebhookList> {
  Map<String, dynamic>? data;
  bool failed = false, forbidden = false, loading = true;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      failed = false;
    });
    final failure = await WebhookService.read(() async {
      final value = await widget.service.load(widget.occasionId);
      if (mounted) {
        setState(() {
          data = value;
          forbidden = false;
        });
      }
    });
    if (!mounted) return;
    setState(() {
      loading = false;
      if (failure != null) {
        forbidden = failure == WebhookReadFailure.forbidden;
        data = null;
        failed = !forbidden;
      }
    });
  }

  Future<void> create() => _open(
    (access) => _CreateDialog(
      access: access,
      service: widget.service,
      forms: data!['forms'] as List,
      catalog: WebhookCatalog.fromSettings(data!),
    ),
  );

  Future<void> _open(Widget Function(_WebhookAccess) builder) async {
    final access = _WebhookAccess(widget.occasionId);
    try {
      await access.show<void>(context, (_) => builder(access));
    } finally {
      access.dispose();
    }
    if (mounted && _WebhookAccess.canManage(widget.occasionId)) await load();
  }

  @override
  Widget build(BuildContext context) {
    if (forbidden) return const SizedBox.shrink();
    final rows = data?['webhooks'] as List? ?? [];
    final ready = data?['ready'] == true;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(WebhookStrings.title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(WebhookStrings.intro, style: _muted(context)),
          const SizedBox(height: 16),
          if (loading && data == null)
            const Center(child: CircularProgressIndicator())
          else if (failed) ...[
            Text(WebhookStrings.loadFailed),
            const SizedBox(height: 12),
            _button(WebhookStrings.retry, load),
          ] else ...[
            if (!ready) ...[
              WarningPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(WebhookStrings.unavailable),
                    const SizedBox(height: 8),
                    _button(WebhookStrings.refresh, loading ? null : load),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
            if (rows.isEmpty)
              Text(WebhookStrings.empty)
            else
              for (final (index, row) in rows.indexed) ...[
                if (index > 0) const SizedBox(height: 8),
                _card(context, Map<String, dynamic>.from(row)),
              ],
            if (rows.length < (data?['limit'] as int? ?? 10)) ...[
              const SizedBox(height: 16),
              _button(
                WebhookStrings.add,
                ready && !loading ? create : null,
                icon: Icons.add,
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _button(String label, VoidCallback? onPressed, {IconData? icon}) =>
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: _buttonSize),
          onPressed: onPressed,
          icon: icon == null ? null : Icon(icon),
          label: Text(label),
        ),
      );

  Future<void> open(Map<String, dynamic> row) => _open(
    (access) => _DetailDialog(
      access: access,
      service: widget.service,
      webhook: row,
      catalog: WebhookCatalog.fromSettings(data!),
      ready: data!['ready'] == true && row['deliveryReady'] != false,
    ),
  );

  Widget _card(BuildContext context, Map<String, dynamic> row) {
    final last = row['lastAttemptAt'] == null
        ? WebhookStrings.noAttempt
        : '${WebhookStrings.lastResult}: '
              '${row['lastError'] == null ? '${WebhookStrings.succeeded} · ' : ''}'
              '${_result(row, statusKey: 'lastStatus', errorKey: 'lastError')} · '
              '${_date(context, row['lastAttemptAt'])}';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => open(row),
        child: Ink(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
          decoration: _outline(context),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          row['label'],
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        _StateLabel(row['state']),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${row['destinationHost']} · ${row['formTitle'] ?? WebhookStrings.allForms}',
                    ),
                    const SizedBox(height: 2),
                    Text(
                      last,
                      style: _muted(context)?.copyWith(
                        color: row['lastError'] == null
                            ? null
                            : ThemeConfig.redColor(context),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              const Icon(Icons.chevron_right),
            ],
          ),
        ),
      ),
    );
  }
}

EdgeInsets _insets(BuildContext context) => EdgeInsets.symmetric(
  horizontal: MediaQuery.sizeOf(context).width < 650 ? 16 : 40,
  vertical: 24,
);

Future<void> _secret(
  BuildContext context,
  _WebhookAccess access,
  String key,
  dynamic expires,
) => access.show<void>(
  context,
  (context) => PopScope(
    canPop: false,
    child: AppAlertDialog(
      dismissible: false,
      insetPadding: _insets(context),
      title: Text(WebhookStrings.secret),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: _outline(context),
                child: SelectableText(key),
              ),
              const SizedBox(height: 12),
              CopyButton(
                value: key,
                primaryLabel: WebhookStrings.copy,
                allowManualFallback: false,
              ),
              const SizedBox(height: 16),
              WarningPanel(
                child: Text(
                  [
                    WebhookStrings.secretWarning,
                    if (expires != null)
                      '${WebhookStrings.overlap}: ${_date(context, expires)}',
                  ].join('\n'),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(WebhookStrings.saved),
        ),
      ],
    ),
  ),
);

class _CreateDialog extends StatefulWidget {
  final _WebhookAccess access;
  int get occasionId => access.occasionId;
  final WebhookService service;
  final List forms;
  final WebhookCatalog catalog;
  const _CreateDialog({
    required this.access,
    required this.service,
    required this.forms,
    required this.catalog,
  });
  @override
  State<_CreateDialog> createState() => _CreateDialogState();
}

class _CreateDialogState extends State<_CreateDialog> {
  final name = TextEditingController(), url = TextEditingController();
  final form = GlobalKey<FormState>();
  int? formId;
  late final selectedTypes = {...widget.catalog.defaults};
  bool busy = false, uncertain = false, alreadyCreated = false;
  String? error;
  WebhookCommand? command;
  @override
  void dispose() {
    name.dispose();
    url.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (busy ||
        selectedTypes.isEmpty ||
        !widget.access.value ||
        !form.currentState!.validate()) {
      return;
    }
    command ??= WebhookCommand(
      widget.catalog.supported == null
          ? 'create_event_webhook'
          : 'create_event_webhook_v2',
      {
        'p_occasion': widget.occasionId,
        'p_id': const Uuid().v4(),
        'p_label': name.text.trim(),
        'p_url': url.text.trim(),
        'p_form': formId,
        if (widget.catalog.supported != null)
          'p_event_types': [
            for (final id in widget.catalog.supported!)
              if (selectedTypes.contains(id)) id,
          ],
      },
    );
    setState(() {
      busy = true;
      error = null;
    });
    final result = await ExceptionHandler.guard<Map<String, dynamic>>(
      context,
      defaultErrorMessage: WebhookStrings.actionFailed,
      futureFunction: () async {
        try {
          return await widget.service.execute(command!);
        } catch (failure) {
          if (!mounted || !widget.access.value) return {};
          if (failure is PostgrestException && failure.code == '42501') {
            widget.access.value = false;
            return {};
          }
          var message = WebhookService.failureMessage(failure);
          var keep = !WebhookService.rejected(failure);
          if (!keep && uncertain) {
            // An earlier try may have created it before its response was lost.
            final failure = await WebhookService.read(() async {
              final data = await widget.service.load(widget.occasionId);
              if (!mounted || !widget.access.value) return;
              alreadyCreated = (data['webhooks'] as List).any(
                (w) => w['id'] == command!.params['p_id'],
              );
              if (alreadyCreated) message = WebhookStrings.alreadyCreated;
            });
            if (!mounted || !widget.access.value) return {};
            if (failure == WebhookReadFailure.forbidden) {
              widget.access.value = false;
              return {};
            }
            if (failure != null) keep = true;
          }
          uncertain = keep;
          if (mounted) {
            setState(() {
              error = message;
              if (!keep && !alreadyCreated) command = null;
            });
          }
          throw Exception(message);
        }
      },
    );
    if (!mounted || !widget.access.value) return;
    if (result != null) {
      await _secret(
        context,
        widget.access,
        result['signingSecret'] as String,
        null,
      );
      if (mounted && widget.access.value) Navigator.of(context).pop();
    } else {
      setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: AppAlertDialog(
      dismissible: !busy,
      onClose: () => Navigator.of(context).pop(),
      insetPadding: _insets(context),
      title: Text(WebhookStrings.add),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          // Keeps the first floating label inside the clipped dialog body.
          padding: const EdgeInsets.only(top: 8),
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: name,
                  autofocus: true,
                  enabled: command == null,
                  maxLength: 100,
                  decoration: InputDecoration(
                    labelText: WebhookStrings.name,
                    border: const OutlineInputBorder(),
                    counterText: '',
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.singleLineFormatter,
                    FilteringTextInputFormatter.deny(
                      RegExp(r'[\x00-\x1f\x7f]'),
                    ),
                  ],
                  validator: (v) => v == null || v.trim().isEmpty
                      ? WebhookStrings.required
                      : null,
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: url,
                  enabled: command == null,
                  keyboardType: TextInputType.url,
                  maxLength: 2048,
                  decoration: InputDecoration(
                    labelText: WebhookStrings.url,
                    hintText: 'https://example.com/webhook',
                    border: const OutlineInputBorder(),
                    counterText: '',
                    errorMaxLines: 5,
                  ),
                  validator: (v) => WebhookService.validUrl(v?.trim() ?? '')
                      ? null
                      : WebhookStrings.urlHint,
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<int>(
                  initialValue: formId,
                  hint: Text(WebhookStrings.allForms),
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: WebhookStrings.form,
                    border: const OutlineInputBorder(),
                  ),
                  items: [
                    DropdownMenuItem<int>(
                      value: null,
                      child: Text(WebhookStrings.allForms),
                    ),
                    for (final f in widget.forms)
                      DropdownMenuItem<int>(
                        value: f['id'],
                        child: Text(
                          f['title'],
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: command != null
                      ? null
                      : (v) => setState(() => formId = v),
                ),
                const SizedBox(height: 16),
                if (widget.catalog.supported case final types?) ...[
                  Text(WebhookStrings.eventTypes),
                  for (final type in types)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(
                        widget.catalog.label(type, context.locale.languageCode),
                      ),
                      value: selectedTypes.contains(type),
                      onChanged: command != null
                          ? null
                          : (checked) => setState(() {
                              if (checked == true) {
                                selectedTypes.add(type);
                              } else {
                                selectedTypes.remove(type);
                              }
                            }),
                    ),
                  const SizedBox(height: 8),
                ],
                Text(WebhookStrings.rules, style: _muted(context)),
                const SizedBox(height: 8),
                Text(WebhookStrings.addressWarning, style: _muted(context)),
                if (error != null) ...[
                  const SizedBox(height: 16),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      error!,
                      style: TextStyle(color: ThemeConfig.redColor(context)),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.of(context).pop(),
          child: Text(
            alreadyCreated ? WebhookStrings.close : WebhookStrings.cancel,
          ),
        ),
        if (!alreadyCreated)
          FilledButton(
            onPressed: busy || selectedTypes.isEmpty ? null : submit,
            child: Text(
              command == null || error == null
                  ? WebhookStrings.create
                  : WebhookStrings.retry,
            ),
          ),
      ],
    ),
  );
}

class _DetailDialog extends StatefulWidget {
  final _WebhookAccess access;
  int get occasionId => access.occasionId;
  final WebhookService service;
  final Map<String, dynamic> webhook;
  final WebhookCatalog catalog;
  final bool ready;
  const _DetailDialog({
    required this.access,
    required this.service,
    required this.webhook,
    required this.catalog,
    required this.ready,
  });
  @override
  State<_DetailDialog> createState() => _DetailDialogState();
}

class _DetailDialogState extends State<_DetailDialog> {
  late Map<String, dynamic> row;
  late WebhookCatalog catalog;
  late bool ready;
  Map<String, dynamic>? activity;
  final List<Map> deliveries = [];
  bool busy = false, loading = false, failed = false;
  String? message, testId;
  Timer? timer;
  int polls = 0;
  WebhookCommand? command;
  @override
  void initState() {
    super.initState();
    row = widget.webhook;
    catalog = widget.catalog;
    ready = widget.ready;
    load();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> load({bool more = false, bool refresh = false}) async {
    if (loading || !widget.access.value) return;
    setState(() {
      loading = true;
      failed = false;
    });
    final failure = await WebhookService.read(() async {
      if (refresh) {
        final data = await widget.service.load(widget.occasionId);
        final rows = (data['webhooks'] as List).where(
          (w) => w['id'] == row['id'],
        );
        if (!mounted || !widget.access.value) return;
        if (rows.isEmpty) {
          widget.access.value = false;
          return;
        }
        row = Map<String, dynamic>.from(rows.first);
        catalog = WebhookCatalog.fromSettings(data);
        ready = data['ready'] == true && row['deliveryReady'] != false;
      }
      final value = await widget.service.activity(
        widget.occasionId,
        row['id'],
        more ? (activity?['next'] as Map?) : null,
      );
      if (!mounted || !widget.access.value) return;
      setState(() {
        if (!more) deliveries.clear();
        deliveries.addAll((value['deliveries'] as List).cast<Map>());
        activity = {...value, if (more) 'changes': activity?['changes'] ?? []};
        if (testId != null) {
          final matches = deliveries.where((d) => d['id'] == testId);
          if (matches.isNotEmpty &&
              [
                'succeeded',
                'exhausted',
                'blocked',
              ].contains(matches.first['state'])) {
            message =
                '${WebhookStrings.test}: ${WebhookStrings.value(matches.first['state'])} '
                '${_result(matches.first)}';
            testId = null;
            timer?.cancel();
          }
        }
      });
    });
    if (!mounted || !widget.access.value) return;
    if (failure == WebhookReadFailure.forbidden) {
      widget.access.value = false;
      return;
    }
    setState(() {
      loading = false;
      failed = failure != null;
    });
  }

  Future<bool> confirm(
    String title,
    String text, {
    bool destructive = false,
  }) async =>
      await widget.access.show<bool>(
        context,
        (context) => AppAlertDialog(
          insetPadding: _insets(context),
          title: Text(title),
          onClose: () => Navigator.of(context).pop(false),
          content: SizedBox(width: 400, child: Text(text)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(WebhookStrings.cancel),
            ),
            FilledButton(
              style: destructive
                  ? FilledButton.styleFrom(
                      backgroundColor: Theme.of(context).colorScheme.error,
                      foregroundColor: Theme.of(context).colorScheme.onError,
                    )
                  : null,
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(title),
            ),
          ],
        ),
        barrierDismissible: true,
      ) ==
      true;
  Future<void> perform(
    String operation, [
    Map<String, dynamic> input = const {},
  ]) async {
    if (busy || !widget.access.value) return;
    if (command == null) {
      if (operation == 'rotate_event_webhook_secret' &&
          !await confirm(WebhookStrings.rotate, WebhookStrings.rotateConfirm)) {
        return;
      }
      if (input['p_state'] == 'paused' &&
          !await confirm(WebhookStrings.pause, WebhookStrings.pauseConfirm)) {
        return;
      }
      if (operation == 'delete_event_webhook' &&
          !await confirm(
            WebhookStrings.delete,
            WebhookStrings.deleteConfirm,
            destructive: true,
          )) {
        return;
      }
      command = WebhookCommand(operation, {
        'p_occasion': widget.occasionId,
        'p_id': row['id'],
        if (operation != 'test_event_webhook')
          'p_expected_version': row['version'],
        ...input,
      });
    }
    if (!mounted || !widget.access.value) return;
    setState(() {
      busy = true;
      message = null;
    });
    final result = await ExceptionHandler.guard<Map<String, dynamic>>(
      context,
      defaultErrorMessage: WebhookStrings.actionFailed,
      futureFunction: () async {
        try {
          return await widget.service.execute(command!);
        } on PostgrestException catch (error) {
          if (!mounted || !widget.access.value) return {};
          if (error.code == 'PT409') {
            command = null;
            await load(refresh: true);
            if (mounted) setState(() => message = WebhookStrings.conflict);
            return {};
          }
          if (error.code == '42501') {
            widget.access.value = false;
            return {};
          }
          if (WebhookService.rejected(error)) command = null;
          throw Exception(WebhookService.failureMessage(error));
        } catch (_) {
          throw Exception(WebhookStrings.actionFailed);
        }
      },
    );
    if (!mounted || !widget.access.value) return;
    setState(() => busy = false);
    if (result == null || result.isEmpty) return;
    command = null;
    if (operation == 'delete_event_webhook') {
      Navigator.of(context).pop();
      return;
    }
    if (result['webhook'] != null) {
      setState(() => row = Map<String, dynamic>.from(result['webhook']));
    }
    if (result['signingSecret'] != null) {
      await _secret(
        context,
        widget.access,
        result['signingSecret'],
        row['previousKeyExpiresAt'],
      );
      if (!mounted || !widget.access.value) return;
    }
    if (operation == 'test_event_webhook') {
      timer?.cancel();
      polls = 0;
      testId = result['deliveryId'];
      setState(() => message = WebhookStrings.waiting);
      timer = Timer.periodic(const Duration(seconds: 2), (_) async {
        polls++;
        await load(refresh: true);
        if (polls >= 15) {
          timer?.cancel();
          if (mounted && widget.access.value && testId != null) {
            setState(() {
              message = WebhookStrings.testTimeout;
              testId = null;
            });
          }
        }
      });
    }
    await load(refresh: true);
  }

  VoidCallback? _run(
    String operation, [
    Map<String, dynamic> input = const {},
  ]) => busy || command != null ? null : () => perform(operation, input);

  Widget _actions(BuildContext context) {
    final active = row['state'] == 'active';
    final style = OutlinedButton.styleFrom(minimumSize: _buttonSize);
    final filled = FilledButton.styleFrom(minimumSize: _buttonSize);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (active && ready)
          FilledButton.icon(
            style: filled,
            onPressed: testId == null ? _run('test_event_webhook') : null,
            icon: const Icon(Icons.send_outlined),
            label: Text(WebhookStrings.sendTest),
          ),
        if (active)
          OutlinedButton.icon(
            style: style,
            onPressed: _run('set_event_webhook_state', {'p_state': 'paused'}),
            icon: const Icon(Icons.pause),
            label: Text(WebhookStrings.pause),
          )
        else
          FilledButton.icon(
            style: filled,
            onPressed: _run('set_event_webhook_state', {'p_state': 'active'}),
            icon: const Icon(Icons.play_arrow),
            label: Text(WebhookStrings.resume),
          ),
        OutlinedButton.icon(
          style: style,
          onPressed: _run('rotate_event_webhook_secret'),
          icon: const Icon(Icons.key_outlined),
          label: Text(WebhookStrings.rotate),
        ),
      ],
    );
  }

  Widget _counts(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 12),
    decoration: _outline(context),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (label, count, alert) in [
          (WebhookStrings.succeeded, row['succeeded'], false),
          (WebhookStrings.queued, row['queued'], false),
          (WebhookStrings.failed, row['failed'], true),
        ])
          Expanded(
            child: MergeSemantics(
              child: Column(
                children: [
                  Text(
                    '$count',
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: alert && count != 0
                          ? ThemeConfig.redColor(context)
                          : null,
                    ),
                  ),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: _muted(context),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );

  Widget _delivery(BuildContext context, Map d) {
    final icon = _stateIcon(context, d['state']);
    final event = d['eventType'] is String && d['type'] != 'test'
        ? catalog.label(d['eventType'], context.locale.languageCode)
        : WebhookStrings.value(d['type']);
    final title = Text('$event · ${WebhookStrings.value(d['state'])}');
    final subtitle = Text(
      [
        _date(context, d['createdAt']),
        if (d['orderId'] != null) '${WebhookStrings.orderId} ${d['orderId']}',
        '${WebhookStrings.attempts}: ${d['attempts']}',
        if (_result(d).isNotEmpty) _result(d),
      ].join(' · '),
      style: _muted(context),
    );
    final history = d['history'] as List;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(left: 32, bottom: 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      shape: const Border(),
      leading: icon,
      title: title,
      subtitle: subtitle,
      children: [
        Text(WebhookStrings.deliveryId, style: _muted(context)),
        SelectableText(d['id'] as String, style: _muted(context)),
        CopyButton(value: d['id'] as String, primaryLabel: WebhookStrings.copy),
        for (final h in history)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              '#${h['attempt']} · ${_date(context, h['at'])} · ${_result(h, statusKey: 'status')}',
              style: _muted(context),
            ),
          ),
      ],
    );
  }

  List<Widget> _body(BuildContext context) {
    final titles = Theme.of(context).textTheme.titleMedium;
    final changes = activity?['changes'] as List? ?? [];
    final notes = [
      if (row['state'] == 'paused') WebhookStrings.pauseWarning,
      if (row['state'] == 'disabled') WebhookStrings.disabledHint,
      if (!ready) WebhookStrings.unavailable,
      if (row['previousKeyExpiresAt'] != null)
        '${WebhookStrings.overlap}: ${_date(context, row['previousKeyExpiresAt'])}',
    ];
    return [
      _StateLabel(row['state']),
      const SizedBox(height: 4),
      Text(
        '${row['destinationHost']} · ${row['formTitle'] ?? WebhookStrings.allForms}',
      ),
      Text(
        (row['eventTypes'] as List?)
                ?.whereType<String>()
                .map((id) => catalog.label(id, context.locale.languageCode))
                .join(' · ') ??
            WebhookStrings.value('payment'),
      ),
      for (final note in notes) ...[
        const SizedBox(height: 12),
        WarningPanel(child: Text(note)),
      ],
      const SizedBox(height: 16),
      _counts(context),
      const SizedBox(height: 16),
      _actions(context),
      if (command != null && !busy) ...[
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => perform(command!.operation),
            child: Text(WebhookStrings.retry),
          ),
        ),
      ],
      if (message != null) ...[
        const SizedBox(height: 12),
        Semantics(
          liveRegion: true,
          child: Row(
            children: [
              if (testId != null) ...[
                const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(child: Text(message!)),
            ],
          ),
        ),
      ],
      const SizedBox(height: 24),
      Text(WebhookStrings.history, style: titles),
      const SizedBox(height: 4),
      if (activity != null && deliveries.isEmpty)
        Text(WebhookStrings.noAttempt, style: _muted(context)),
      for (final (index, d) in deliveries.indexed) ...[
        if (index > 0) const Divider(height: 1),
        _delivery(context, d),
      ],
      if (failed) ...[
        Text(WebhookStrings.loadFailed),
        TextButton(
          onPressed: loading ? null : () => load(),
          child: Text(WebhookStrings.retry),
        ),
      ],
      if (loading && activity == null)
        const Center(child: CircularProgressIndicator()),
      if (activity?['next'] != null)
        TextButton(
          onPressed: loading ? null : () => load(more: true),
          child: Text(WebhookStrings.more),
        ),
      if (changes.isNotEmpty) ...[
        const SizedBox(height: 16),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 12),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          shape: const Border(),
          title: Text(WebhookStrings.changes, style: titles),
          children: [
            for (final change in changes)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '${_date(context, change['at'])} · ${WebhookStrings.value(change['action'])}${change['action'] == 'disabled_by_receiver' ? '' : ' · ${change['actorName'] ?? change['actorReference'] ?? WebhookStrings.unknown}'}',
                  style: _muted(context),
                ),
              ),
          ],
        ),
      ],
      const SizedBox(height: 16),
      Text(WebhookStrings.addressWarning, style: _muted(context)),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          style: TextButton.styleFrom(
            foregroundColor: ThemeConfig.redColor(context),
            minimumSize: _buttonSize,
          ),
          onPressed: _run('delete_event_webhook'),
          icon: const Icon(Icons.delete_outline),
          label: Text(WebhookStrings.delete),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final fullscreen = MediaQuery.sizeOf(context).width < 650;
    void close() => Navigator.of(context).pop();
    final content = SafeArea(
      child: Column(
        mainAxisSize: fullscreen ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
            child: AppDialogHeader(
              title: Text(
                row['label'],
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              closeEnabled: !busy,
              onClose: close,
            ),
          ),
          const Divider(height: 1),
          Flexible(
            fit: fullscreen ? FlexFit.tight : FlexFit.loose,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: _body(context),
              ),
            ),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: !busy,
      child: fullscreen
          ? AppDialog.fullscreen(
              dismissible: !busy,
              onClose: close,
              child: content,
            )
          : AppDialog(
              constraints: const BoxConstraints(maxWidth: 640, maxHeight: 840),
              insetPadding: const EdgeInsets.all(24),
              clipBehavior: Clip.antiAlias,
              dismissible: !busy,
              onClose: close,
              child: content,
            ),
    );
  }
}
