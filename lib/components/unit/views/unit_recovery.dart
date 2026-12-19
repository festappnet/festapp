import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/users/widgets/account_mfa_settings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class UnitRecovery {
  UnitRecovery._(this.unit, this.actor, this.row) : organization = null;

  UnitRecovery.organization(this.organization, this.actor, this.row)
    : unit = null;

  final int? unit;
  final int? organization;
  final String? actor;
  final Map<String, dynamic> row;

  static Future<Map<String, UnitRecovery>> load(int unitId) async {
    final client = Supabase.instance.client;
    final actor = client.auth.currentUser?.id;
    final rows = await client.rpc(
      'unit_passkey_recoveries_v1',
      params: {'p_unit': unitId},
    ) as List;
    return {
      for (final row in rows)
        row['user_id'] as String: UnitRecovery._(unitId, actor, row),
    };
  }

  String? get badge => row['request_id'] == null
      ? null
      : row['approved_at'] == null
      ? 'pending'
      : 'approved';

  Widget panel(BuildContext context, String identity, VoidCallback refresh) {
    var confirming = false;
    var busy = false;
    var failed = false;
    String text(String key) => 'AccountSecurity.$key'.tr();
    String time(DateTime value) =>
        DateFormat.yMd(context.locale.languageCode)
            .add_Hm()
            .format(value.toLocal());
    return StatefulBuilder(
      builder: (context, update) {
        Future<void> save({bool? grant}) async {
          update(() {
            busy = true;
            failed = false;
          });
          try {
            final client = Supabase.instance.client;
            if (!await showFreshAccountProof(context) || !context.mounted) {
              return;
            }
            if (actor == null || actor != client.auth.currentUser?.id) {
              throw StateError('Account changed');
            }
            if (grant == null) {
              await client.rpc(
                'approve_passkey_recovery_v1',
                params: {
                  if (unit != null) 'p_unit': unit,
                  'p_request': row['request_id'],
                },
              );
            } else {
              await client.rpc(
                unit == null
                    ? 'set_organization_passkey_reviewer_v1'
                    : 'set_passkey_reviewer_v1',
                params: {
                  if (unit == null)
                    'p_organization': organization
                  else
                    'p_unit': unit,
                  'p_user': row['user_id'],
                  'p_grant': grant,
                },
              );
            }
            if (context.mounted) Navigator.pop(context);
          } catch (_) {
            failed = true;
          } finally {
            refresh();
            if (context.mounted) update(() => busy = false);
          }
        }

        final expiry = DateTime.tryParse(row['link_expires_at'] ?? '');
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            if (row['can_review'] == true) ...[
              if (badge == null) Text(text('noRecovery')),
              if (badge == 'approved') ...[
                Text(
                  expiry == null || expiry.isBefore(DateTime.now())
                      ? text('linkExpired')
                      : text('awaitingKey'),
                ),
                Text(
                  '${text('approvalUntil')} ${time(DateTime.parse(row['approved_at']).add(const Duration(hours: 24)))}',
                ),
              ],
              if (badge == 'pending') ...[
                if (confirming)
                  Text(
                    'AccountSecurity.confirmRecoveryImpact'.tr(
                      namedArgs: {'account': identity},
                    ),
                  )
                else
                  Text(
                    '${text('verifiedRecovery')} ${time(DateTime.parse(row['requested_at']))}',
                  ),
                FilledButton(
                  onPressed: busy
                      ? null
                      : () => confirming
                            ? save()
                            : update(() => confirming = true),
                  child: Text(
                    text(confirming ? 'approveRecovery' : 'allowReplacement'),
                  ),
                ),
              ],
            ],
            if (!confirming && row['can_grant'] == true)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(text('reviewerGrant')),
                subtitle: Text(
                  unit == null
                      ? 'OrganizationPasskeys.reviewerScope'.tr()
                      : text('reviewerScope'),
                ),
                value: row['granted'] == true,
                onChanged: busy ? null : (value) => save(grant: value),
              ),
            if (failed)
              Text(
                text('recoveryError'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        );
      },
    );
  }
}
