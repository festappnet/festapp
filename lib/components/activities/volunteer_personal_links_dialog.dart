import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class VolunteerPersonalLinksDialog extends StatefulWidget {
  const VolunteerPersonalLinksDialog({
    super.key,
    required this.occasionId,
    required this.signupUrl,
  });

  final int occasionId;
  final Uri signupUrl;

  @override
  State<VolunteerPersonalLinksDialog> createState() =>
      _VolunteerPersonalLinksDialogState();
}

class _VolunteerPersonalLinksDialogState
    extends State<VolunteerPersonalLinksDialog> {
  SupabaseClient get client => Supabase.instance.client;

  late Future<Map> settings = load();
  bool busy = false;

  Future<Map> load() async => (await client.rpc(
    'get_volunteer_signup_links',
    params: {'p_occasion': widget.occasionId},
  )) as Map;

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('VolunteerSignup.loadFailed'.tr())),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          settings = load();
          busy = false;
        });
      }
    }
  }

  Future<void> changeLink(Map member, bool issue) async {
    if (member['expiresAt'] != null) {
      final action = issue ? 'replaceLink' : 'revokeLink';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AppAlertDialog(
          title: Text('VolunteerSignup.$action'.tr()),
          content: Text('VolunteerSignup.invalidateLinkHint'.tr()),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text('Common.cancel'.tr()),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('VolunteerSignup.$action'.tr()),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }
    final result = await client.rpc<Map>(
      'set_volunteer_signup_link',
      params: {
        'p_occasion': widget.occasionId,
        'p_member': member['id'],
        'p_issue': issue,
        'p_expected_link': member['linkId'],
      },
    );
    if (!mounted || !issue) return;
    final token = result['token'] as String;
    final url = widget.signupUrl.replace(fragment: 'invite=$token').toString();
    await showDialog<void>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text('VolunteerSignup.personalLink'.tr()),
        content: SelectableText(url),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: url));
              if (context.mounted) Navigator.of(context).pop();
            },
            child: Text('VolunteerSignup.copyLink'.tr()),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AppAlertDialog(
    title: Text('VolunteerSignup.personalLinks'.tr()),
    content: SizedBox(
      width: 520,
      child: FutureBuilder<Map>(
        future: settings,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return TextButton(
              onPressed: () => setState(() => settings = load()),
              child: Text('VolunteerSignup.retry'.tr()),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final data = snapshot.requireData;
          final volunteers = (data['volunteers'] as List).cast<Map>();
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchListTile(
                  title: Text('VolunteerSignup.personalOnly'.tr()),
                  value: data['personalOnly'] == true,
                  onChanged: busy
                      ? null
                      : (value) => run(() async {
                          await client.rpc(
                            'set_volunteer_signup_link_mode',
                            params: {
                              'p_occasion': widget.occasionId,
                              'p_personal_only': value,
                            },
                          );
                        }),
                ),
                Text('VolunteerSignup.personalLinksHelp'.tr()),
                if (volunteers.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      'VolunteerSignup.noPersonalLinkVolunteers'.tr(),
                    ),
                  ),
                for (final member in volunteers)
                  ListTile(
                    dense: true,
                    title: Text(member['name'] as String),
                    subtitle: member['eligible'] == true
                        ? null
                        : Text('VolunteerSignup.ineligible'.tr()),
                    trailing: Wrap(
                      children: [
                        if (member['expiresAt'] != null)
                          IconButton(
                            tooltip: 'VolunteerSignup.revokeLink'.tr(),
                            icon: const Icon(Icons.link_off),
                            onPressed: busy
                                ? null
                                : () => run(() => changeLink(member, false)),
                          ),
                        IconButton(
                          tooltip:
                              (member['expiresAt'] == null
                                      ? 'VolunteerSignup.createLink'
                                      : 'VolunteerSignup.replaceLink')
                                  .tr(),
                          icon: const Icon(Icons.add_link),
                          onPressed: busy || member['eligible'] != true
                              ? null
                              : () => run(() => changeLink(member, true)),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    ),
  );
}
