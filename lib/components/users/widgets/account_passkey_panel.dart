import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:material_ui/material_ui.dart';

import 'account_mfa_settings.dart';

String _text(String key) => 'UnitPasskey.$key'.tr();

class AccountPasskeyPanel extends StatefulWidget {
  const AccountPasskeyPanel({
    required this.alignment,
    required this.scopeLabel,
    required this.identity,
    required this.recovery,
    this.organizationScope = false,
    this.requiredElsewhere = false,
    this.previewImpact,
    this.unavailableMessage,
    this.showReason = true,
    this.configuration,
    this.previewLabel,
    this.previewEnabled = true,
    required this.assign,
    required this.change,
    super.key,
  });
  final Alignment alignment;
  final String scopeLabel;
  final String identity;
  final WidgetBuilder? recovery;
  final bool organizationScope;
  final bool requiredElsewhere;
  final bool assign;
  final String Function()? previewImpact;
  final String? unavailableMessage;
  final bool showReason;
  final Widget? configuration;
  final String? previewLabel;
  final bool previewEnabled;
  final Future<String> Function(bool preview, String reason)? change;

  @override
  State<AccountPasskeyPanel> createState() => _PasskeyPanelState();
}

class _PasskeyPanelState extends State<AccountPasskeyPanel> {
  bool confirming = false;
  bool busy = false;
  String? error;
  String reason = '';

  Future<void> _submit() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      var outcome = await widget.change!(!confirming, reason);
      if (!mounted) return;
      if (outcome == 'proof_required') {
        if (!await showFreshAccountProof(context) || !mounted) {
          error = 'proof';
          return;
        }
        outcome = await widget.change!(!confirming, reason);
      }
      if (!mounted) return;
      if (outcome == 'preview') {
        confirming = true;
      } else if (outcome == 'saved' || outcome == 'unchanged') {
        Navigator.pop(context);
      } else {
        error = switch (outcome) {
          'proof_required' => 'proof',
          'passkey_enrollment_channel_unavailable' ||
          'passkey_initial_proof_unavailable' => 'unavailable',
          _ => 'failed',
        };
      }
    } catch (_) {
      error = 'failed';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Dialog(
      alignment: widget.alignment,
      child: SizedBox(
        width: 350,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              Text(
                widget.identity,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              Text(widget.scopeLabel),
              if (widget.requiredElsewhere) Text(_text('requiredElsewhere')),
              if (!confirming && widget.configuration != null)
                IgnorePointer(ignoring: busy, child: widget.configuration!),
              if (!confirming && widget.recovery != null)
                IgnorePointer(
                  ignoring: busy,
                  child: Builder(builder: widget.recovery!),
                ),
              if (confirming)
                Text(
                  widget.previewImpact?.call() ??
                      (widget.organizationScope && !widget.assign
                          ? 'OrganizationPasskeys.impactRemove'.tr()
                          : _text(
                              widget.assign ? 'impactAdd' : 'impactRemove',
                            )),
                ),
              if (confirming && widget.showReason)
                TextField(
                  autofocus: true,
                  enabled: !busy,
                  maxLength: 1000,
                  decoration: InputDecoration(labelText: _text('reason')),
                  onChanged: (value) => setState(() => reason = value.trim()),
                ),
              if (error != null)
                Text(
                  error == 'unavailable'
                      ? widget.unavailableMessage ?? _text('unavailable')
                      : _text(error!),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (widget.change != null)
                FilledButton(
                  onPressed: busy || (!confirming && !widget.previewEnabled)
                      ? null
                      : _submit,
                  child: Text(
                    confirming
                        ? CommonStrings.confirm
                        : widget.previewLabel ??
                              _text(widget.assign ? 'add' : 'remove'),
                  ),
                ),
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: Text(CommonStrings.cancel),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
