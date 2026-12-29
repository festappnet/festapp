import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/users/widgets/account_passkey_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

String _text(String key) => 'ManagerPasskeyPolicy.$key'.tr();
String managerPasskeyPolicyLabel() => _text('title');
String managerPasskeyPolicyLoadFailed() => _text('loadFailed');

String _previewText(int? unit, int count) =>
    (unit == null
            ? 'ManagerPasskeyPolicy.impactOrganization'
            : 'ManagerPasskeyPolicy.impactUnit')
        .tr(namedArgs: {'count': count.toString()});

enum PasskeyPolicyAccess { off, manager, editor, reader }

class PasskeyPolicyRoles extends StatelessWidget {
  const PasskeyPolicyRoles({
    super.key,
    required this.access,
    required this.onChanged,
  });

  final PasskeyPolicyAccess access;
  final ValueChanged<PasskeyPolicyAccess> onChanged;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final role in PasskeyPolicyAccess.values.skip(1))
        CheckboxListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(_text(role.name)),
          value: access.index >= role.index,
          onChanged: (checked) => onChanged(
            checked == true ? role : PasskeyPolicyAccess.values[role.index - 1],
          ),
        ),
    ],
  );
}

Future<void> showManagerPasskeyPolicy(
  BuildContext context, {
  required int organization,
  required String scopeLabel,
  required String? accessLevel,
  int? unit,
}) async {
  final client = Supabase.instance.client;
  final actor = client.auth.currentUser?.id;
  final initial = PasskeyPolicyAccess.values.byName(accessLevel ?? 'off');
  final selection = ValueNotifier(initial);
  var affectedCount = 0;
  try {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder(
        valueListenable: selection,
        builder: (_, selected, _) => AccountPasskeyPanel(
          alignment: Alignment.center,
          scopeLabel: scopeLabel,
          identity: _text('title'),
          recovery: null,
          organizationScope: true,
          showReason: false,
          assign: selected != PasskeyPolicyAccess.off,
          configuration: PasskeyPolicyRoles(
            access: selected,
            onChanged: (value) => selection.value = value,
          ),
          previewLabel: _text('review'),
          previewEnabled: selected != initial,
          unavailableMessage: _text('unavailable'),
          previewImpact: () => selected == PasskeyPolicyAccess.off
              ? _text('impactRemove')
              : _previewText(unit, affectedCount),
          change: (preview, _) async {
            if (actor == null ||
                actor != client.auth.currentUser?.id ||
                organization != AppConfig.organization) {
              throw StateError('Account changed');
            }
            final result = await client.rpc<Map<String, dynamic>>(
              'manage_passkey_role_policy_v2',
              params: {
                'p_organization': organization,
                'p_unit': unit,
                'p_access_level': selected == PasskeyPolicyAccess.off
                    ? null
                    : selected.name,
                'p_preview': preview,
              },
            );
            affectedCount = result['affectedCount'] as int? ?? 0;
            return result['outcome'] as String;
          },
        ),
      ),
    );
  } finally {
    selection.dispose();
  }
}
