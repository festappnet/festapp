import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/services/launch_url_service.dart';
import 'package:material_ui/material_ui.dart';

class OrganizationWebmailSettings extends StatefulWidget {
  final int organizationId;

  const OrganizationWebmailSettings({super.key, required this.organizationId});

  @override
  State<OrganizationWebmailSettings> createState() =>
      _OrganizationWebmailSettingsState();
}

class _OrganizationWebmailSettingsState
    extends State<OrganizationWebmailSettings> {
  bool? _enabled;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final enabled = await DbOrganizations.webmailEnabled(
        widget.organizationId,
      );
      if (mounted) setState(() => _enabled = enabled);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _update(bool value) async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await DbOrganizations.setWebmailEnabled(widget.organizationId, value);
      if (mounted) setState(() => _enabled = value);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final copy =
        organizationWebmailCopy[context.locale.languageCode] ??
        organizationWebmailCopy['cs']!;
    return ExpansionTile(
      title: Text(copy['title']!),
      leading: const Icon(Icons.mail_outline),
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_failed)
          ListTile(
            title: Text(copy['error']!),
            trailing: IconButton(
              onPressed: _busy ? null : _load,
              icon: const Icon(Icons.refresh),
            ),
          ),
        SwitchListTile(
          title: Text(copy['enabled']!),
          value: _enabled ?? false,
          onChanged: _enabled == null || _busy ? null : _update,
        ),
        ListTile(
          title: Text(copy['userAccess']!),
          trailing: const Icon(Icons.open_in_new),
          enabled: _enabled == true && !_busy,
          onTap: _enabled != true || _busy
              ? null
              : () => LaunchUrlService.openExternalUrl(
                  Uri.https('mail.festapp.net', '/', {
                    'view': 'admin',
                    'organization': widget.organizationId.toString(),
                  }).toString(),
                ),
        ),
      ],
    );
  }
}
