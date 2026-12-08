import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/_shared/admin_strings.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_gmail_merge_group.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

class OrganizationGmailMergeDialog extends StatefulWidget {
  const OrganizationGmailMergeDialog({super.key, required this.organizationId});

  final int organizationId;

  static String get title => 'Administration.gmailMergeTitle'.tr();
  static String get success => 'Administration.gmailMergeSuccess'.tr();

  @override
  State<OrganizationGmailMergeDialog> createState() =>
      _OrganizationGmailMergeDialogState();
}

class _OrganizationGmailMergeDialogState
    extends State<OrganizationGmailMergeDialog> {
  final _email = TextEditingController();
  OrganizationGmailMergeGroup? _group;
  String? _message;
  bool _searching = false;
  bool _saving = false;

  bool get _busy => _searching || _saving;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  void _clearResult() {
    setState(() {
      _group = null;
      _message = null;
    });
  }

  Future<void> _search() async {
    final email = _email.text.trim();
    if (_busy || email.isEmpty) return;
    setState(() {
      _searching = true;
      _group = null;
      _message = null;
    });
    try {
      final match = await DbOrganizations.findGmailMergeGroup(
        widget.organizationId,
        email,
      );
      if (!mounted) return;
      setState(() {
        _group = match;
        _message = match == null ? 'Administration.gmailMergeEmpty'.tr() : null;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'Administration.gmailMergeLoadError'.tr());
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _merge() async {
    final group = _group;
    if (_busy || group == null || !group.canMerge) return;
    setState(() => _saving = true);
    try {
      await DbOrganizations.mergeGmailAccounts(widget.organizationId, group);
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _group = null;
        _saving = false;
        _message = 'Administration.gmailMergeError'.tr();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final group = _group;
    return PopScope(
      canPop: !_saving,
      child: AppAlertDialog(
        title: Text(OrganizationGmailMergeDialog.title),
        dismissible: !_saving,
        scrollable: true,
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _email,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.search,
                autocorrect: false,
                enabled: !_busy,
                onChanged: (_) => _clearResult(),
                onSubmitted: (_) => _search(),
                decoration: InputDecoration(
                  labelText: 'Administration.gmailMergeEmail'.tr(),
                  suffixIcon: IconButton(
                    tooltip: 'Administration.gmailMergeSearch'.tr(),
                    onPressed: _busy || _email.text.trim().isEmpty
                        ? null
                        : _search,
                    icon: const Icon(Icons.search),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (_searching) const LinearProgressIndicator(),
              if (_message case final message?) Text(message),
              if (group != null) ...[
                if (group.canMerge) ...[
                  Text('Administration.gmailMergeDescription'.tr()),
                  const SizedBox(height: 8),
                  Text(
                    'Administration.gmailMergeKeep'.tr(
                      args: [group.retainedEmail],
                    ),
                  ),
                  for (final email in group.retiredEmails)
                    Text('Administration.gmailMergeRetire'.tr(args: [email])),
                ] else ...[
                  Text(
                    (group.retiredEmails.isEmpty
                            ? 'Administration.gmailMergeSingle'
                            : 'Administration.gmailMergeUnavailable')
                        .tr(),
                  ),
                  const SizedBox(height: 8),
                  Text(group.retainedEmail),
                  for (final email in group.retiredEmails) Text(email),
                ],
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: Text(AdministrationStrings.cancelButton),
          ),
          FilledButton(
            onPressed: _busy || group?.canMerge != true ? null : _merge,
            child: _saving
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text('Administration.gmailMergeAction'.tr()),
          ),
        ],
      ),
    );
  }
}
