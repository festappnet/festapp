import 'dart:async';

import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'cancellation_api.dart';
import 'cancellation_policy_editor.dart';
import 'cancellation_strings.dart';

class CancellationPolicySettings extends StatelessWidget {
  const CancellationPolicySettings({
    super.key,
    required this.occasion,
    this.unit,
    this.form,
    this.title,
  });

  final int occasion;
  final int? unit;
  final int? form;
  final String? title;

  @override
  Widget build(BuildContext context) {
    if (!RightsService.hasCapability(
      AuthorizationCapabilities.unitSettingsWrite,
    )) {
      return const SizedBox.shrink();
    }
    return ListTile(
      key: ValueKey(
        'cancellation-settings-${form == null ? 'event' : 'form'}-${form ?? occasion}',
      ),
      contentPadding: EdgeInsets.zero,
      title: Text(CancellationStrings.text(context, 'policies')),
      subtitle: Text(
        CancellationStrings.text(
          context,
          form == null ? 'eventPolicyHelp' : 'formPolicyHelp',
        ),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => CancellationPolicyDialog(
          unit: unit,
          occasion: occasion,
          form: form,
          title: title,
        ),
      ),
    );
  }
}

/// One guarded editor window for organizer, event and form settings.
class CancellationPolicyDialog extends StatefulWidget {
  const CancellationPolicyDialog({
    super.key,
    required this.unit,
    this.occasion,
    this.form,
    this.title,
    this.api,
    this.beforeClose,
    this.onOpenForm,
  });

  final int? unit;
  final int? occasion;
  final int? form;
  final String? title;
  final CancellationApi? api;
  final Future<void> Function()? beforeClose;
  final Future<void> Function(CancellationData)? onOpenForm;

  @override
  State<CancellationPolicyDialog> createState() =>
      _CancellationPolicyDialogState();
}

class _CancellationPolicyDialogState extends State<CancellationPolicyDialog> {
  final _editor = GlobalKey<CancellationPolicyEditorState>();
  bool _checkingClose = false;
  bool _backfill = false;

  Future<void> _close() async {
    if (_checkingClose) return;
    _checkingClose = true;
    try {
      if (await _editor.currentState?.canLeave() == false || !mounted) return;
      await widget.beforeClose?.call();
      if (mounted) Navigator.of(context).pop();
    } finally {
      _checkingClose = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final fullscreen = MediaQuery.sizeOf(context).width < 650;
    final compact = _backfill && !fullscreen;
    final heading = _backfill
        ? 'backfill'
        : widget.occasion == null
        ? 'policies'
        : widget.form == null
        ? 'eventPolicies'
        : 'formPolicies';
    final content = SafeArea(
      child: Column(
        mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
            child: AppDialogHeader(
              title: Text(
                [
                  CancellationStrings.text(context, heading),
                  if (!_backfill && widget.title?.trim().isNotEmpty == true)
                    widget.title!,
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onClose: _close,
            ),
          ),
          const Divider(height: 1),
          Flexible(
            fit: compact ? FlexFit.loose : FlexFit.tight,
            child: CancellationPolicyEditor(
              api: widget.api,
              onBackfillChanged: (active) => setState(() => _backfill = active),
              key: _editor,
              unit: widget.unit,
              occasion: widget.occasion,
              form: widget.form,
              onOpenForm: widget.onOpenForm,
              onOpenOrganizer: widget.occasion == null
                  ? null
                  : (unit) => showDialog<void>(
                      context: context,
                      barrierDismissible: false,
                      builder: (_) =>
                          CancellationPolicyDialog(unit: unit, api: widget.api),
                    ),
            ),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: fullscreen
          ? AppDialog.fullscreen(onClose: _close, child: content)
          : AppDialog(
              constraints: BoxConstraints(
                maxWidth: compact ? 660 : 960,
                maxHeight: 840,
              ),
              insetPadding: const EdgeInsets.all(24),
              clipBehavior: Clip.antiAlias,
              onClose: _close,
              child: content,
            ),
    );
  }
}
