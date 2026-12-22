import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/users/widgets/account_passkey_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

String managerPasskeyPolicyLabel(bool enabled) =>
    'ManagerPasskeyPolicy.${enabled ? 'enabled' : 'disabled'}'.tr();

Future<void> showManagerPasskeyPolicy(
  BuildContext context, {
  required int organization,
  required String scopeLabel,
  required bool enabled,
  int? unit,
}) {
  final client = Supabase.instance.client;
  final actor = client.auth.currentUser?.id;
  var affectedCount = 0;
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => AccountPasskeyPanel(
      alignment: Alignment.center,
      scopeLabel: scopeLabel,
      identity: 'ManagerPasskeyPolicy.title'.tr(),
      recovery: null,
      organizationScope: true,
      showReason: false,
      assign: !enabled,
      unavailableMessage: 'ManagerPasskeyPolicy.unavailable'.tr(),
      previewImpact: () => enabled
          ? 'ManagerPasskeyPolicy.impactRemove'.tr()
          : 'ManagerPasskeyPolicy.${unit == null ? 'impactOrganization' : 'impactUnit'}'
                .tr(namedArgs: {'count': affectedCount.toString()}),
      change: (preview, _) async {
        if (actor == null ||
            actor != client.auth.currentUser?.id ||
            organization != AppConfig.organization) {
          throw StateError('Account changed');
        }
        final result = await client.rpc<Map<String, dynamic>>(
          'manage_manager_passkey_policy_v1',
          params: {
            'p_organization': organization,
            'p_unit': unit,
            'p_assign': !enabled,
            'p_preview': preview,
          },
        );
        affectedCount = result['affectedCount'] as int? ?? 0;
        return result['outcome'] as String;
      },
    ),
  );
}
