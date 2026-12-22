import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/users/user_columns.dart';
import 'package:fstapp/components/users/widgets/account_passkey_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:trina_grid/trina_grid.dart';

import 'unit_recovery.dart';

String _text(String key) => 'UnitPasskey.$key'.tr();

class UnitPasskeys extends ChangeNotifier {
  UnitPasskeys(this.unit, this.title);

  final int unit;
  final String title;
  final _client = Supabase.instance.client;
  String? _actor;
  Map<String, dynamic> _members = {};
  Map<String, UnitRecovery> _recovery = {};
  int _revision = 0;
  bool enabled = false;
  bool? managerPolicy;
  String? managerPolicyRole;
  bool get canOpenManagerPolicy =>
      managerPolicy != null && _actor == _client.auth.currentUser?.id;
  bool _opening = false;
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _revision++;
    super.dispose();
  }

  Future<bool> refresh() async {
    if (_disposed) return false;
    final revision = ++_revision;
    final actor = _client.auth.currentUser?.id;
    Map<String, dynamic> result = {};
    Map<String, UnitRecovery> recovery = {};
    try {
      result = await _client.rpc(
        'get_unit_passkeys_v1',
        params: {'p_unit': unit},
      );
      if (result['enabled'] == true) recovery = await UnitRecovery.load(unit);
    } catch (_) {
      // Preserve the last confirmed state on a transient error. The caller
      // must not open actions from a stale projection.
      if (result.isEmpty && actor == _actor) return false;
    }
    if (revision != _revision) return false;
    _actor = actor;
    enabled =
        actor != null &&
        actor == _client.auth.currentUser?.id &&
        result['enabled'] == true;
    _members = enabled ? Map<String, dynamic>.from(result['members']) : {};
    _recovery = enabled ? recovery : {};
    managerPolicy = enabled ? result['managerPolicy'] as bool? : null;
    managerPolicyRole = managerPolicy == true
        ? (result['managerPolicyRole'] as String? ?? 'manager')
        : null;
    notifyListeners();
    return enabled;
  }

  TrinaColumn column() => TrinaColumn(
    field: UserColumns.unitPasskey,
    title: _text('title'),
    titleSpan: WidgetSpan(
      child: Tooltip(
        message: _text('title'),
        child: const Icon(Icons.vpn_key, size: 18),
      ),
    ),
    titleTextAlign: TrinaColumnTextAlign.center,
    type: TrinaColumnType.text(),
    width: 138,
    minWidth: 60,
    cellPadding: EdgeInsets.zero,
    readOnly: true,
    enableEditingMode: false,
    enableSorting: false,
    enableContextMenu: false,
    renderer: (cell) => ListenableBuilder(
      listenable: this,
      builder: (context, _) {
        final user = cell.row.cells[UserColumns.ID]?.value;
        final member = _members[user];
        if (member == null || _actor != _client.auth.currentUser?.id) {
          return const SizedBox.shrink();
        }
        final recovery = _recovery[user];
        final unitRequiresPasskey = member['required'] == true;
        final requiredElsewhere = member['requiredElsewhere'] == true;
        final requiredByOrganization = member['requiredByOrganization'] == true;
        final requiredByUnitPolicy = member['requiredByUnitPolicy'] == true;
        final badge = recovery?.badge;
        final label = [
          if (unitRequiresPasskey || !requiredElsewhere)
            _text(unitRequiresPasskey ? 'required' : 'optional'),
          if (requiredByOrganization) _text('requiredByOrganization'),
          if (requiredByUnitPolicy) _text('requiredByUnitPolicy'),
          if (requiredElsewhere &&
              !requiredByOrganization &&
              !requiredByUnitPolicy)
            _text('requiredElsewhere'),
          if (badge != null) _text(badge),
        ].join('. ');
        final icon = Stack(
          clipBehavior: Clip.none,
          children: [
            Icon(
              unitRequiresPasskey || requiredElsewhere
                  ? Icons.vpn_key
                  : Icons.vpn_key_outlined,
              size: 22,
            ),
            if (badge != null)
              Positioned(
                right: -7,
                top: -5,
                child: ColoredBox(
                  color: Theme.of(context).colorScheme.surface,
                  child: Icon(
                    badge == 'pending' ? Icons.error : Icons.schedule,
                    size: 14,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
          ],
        );
        final control = member['canManage'] != true && recovery == null
            ? Tooltip(message: label, child: icon)
            : IconButton(
                tooltip: label,
                icon: icon,
                onPressed: () => _open(context, user as String),
              );
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            control,
            if (requiredByOrganization)
              Flexible(
                child: Tooltip(
                  message: _text('requiredByOrganization'),
                  child: Text(
                    _text('applicationPolicyShort'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );

  bool activate(BuildContext context, TrinaGridStateManager grid) {
    if (grid.currentColumnField != UserColumns.unitPasskey) return false;
    final user = grid.currentRow?.cells[UserColumns.ID]?.value;
    if (user is! String ||
        (_members[user]?['canManage'] != true &&
            !_recovery.containsKey(user))) {
      return false;
    }
    _open(context, user);
    return true;
  }

  Future<void> _open(BuildContext context, String user) async {
    if (_opening) return;
    _opening = true;
    try {
      await _show(context, user);
    } finally {
      _opening = false;
    }
  }

  Future<void> _show(BuildContext context, String user) async {
    final actor = _actor;
    if (!await refresh()) return;
    final member = _members[user];
    final recovery = _recovery[user];
    if (!context.mounted ||
        member == null ||
        actor != _actor ||
        (member['canManage'] != true && recovery == null)) {
      return;
    }
    final box = context.findRenderObject() as RenderBox;
    final center = box.localToGlobal(box.size.center(Offset.zero));
    final size = MediaQuery.sizeOf(context);
    final alignment = Alignment(
      2 * center.dx / size.width - 1,
      2 * center.dy / size.height - 1,
    );
    await showDialog<void>(
      context: context,
      builder: (_) => AccountPasskeyPanel(
        alignment: alignment,
        scopeLabel: title,
        identity: member['identity'],
        requiredElsewhere: member['requiredElsewhere'] == true,
        recovery: recovery == null
            ? null
            : (context) => recovery.panel(context, member['identity'], refresh),
        assign: member['required'] != true,
        change: member['canManage'] != true
            ? null
            : (preview, reason) async {
                if (_disposed ||
                    actor == null ||
                    actor != _client.auth.currentUser?.id ||
                    actor != _actor) {
                  throw StateError('Account changed');
                }
                final result = await _client.rpc(
                  'manage_unit_passkey_assignment_v1',
                  params: {
                    'p_unit': unit,
                    'p_user': user,
                    'p_preview': preview,
                    'p_assign': member['required'] != true,
                    'p_reason': reason,
                  },
                );
                if (!_disposed &&
                    result['required'] is bool &&
                    result['outcome'] != 'preview' &&
                    actor == _actor &&
                    identical(member, _members[user])) {
                  member['required'] = result['required'];
                  notifyListeners();
                }
                return result['outcome'] as String;
              },
      ),
    );
  }
}
