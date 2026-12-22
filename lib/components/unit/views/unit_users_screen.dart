import 'package:fstapp/components/unit/views/unit_passkey_cell.dart';
import 'package:fstapp/components/users/views/member_access_dialog.dart';
import 'package:fstapp/components/users/widgets/manager_passkey_policy.dart';
import 'package:fstapp/components/users/member_access_strings.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/components/unit/unit_model.dart';
import 'package:fstapp/components/users/unit_user_model.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:fstapp/components/users/db_users.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/users/user_columns.dart';
import 'package:fstapp/components/users/user_strings.dart';
import 'package:fstapp/components/users/views/users_tab_helper.dart';

class UnitUsersScreen extends StatefulWidget {
  final UnitModel unit;

  const UnitUsersScreen({super.key, required this.unit});

  @override
  State<UnitUsersScreen> createState() => _UnitUsersScreenState();
}

class _UnitUsersScreenState extends State<UnitUsersScreen> {
  static const List<String> columnIdentifiers = [
    UserColumns.ID,
    UserColumns.UNIT,
    UserColumns.EMAIL,
    UserColumns.NAME,
    UserColumns.SURNAME,
    UserColumns.SEX,
    UserColumns.UNIT_MANAGER,
    UserColumns.UNIT_EDITOR,
    UserColumns.UNIT_EDITOR_VIEW,
  ];

  SingleDataGridController<UnitUserModel>? controller;

  late UnitPasskeys _passkeys;
  late Future<void> _loading;
  bool _initialRows = true;
  bool _showPasskeys = false;
  bool? _managerPasskeyPolicy;

  void _initialize() {
    _showPasskeys = false;
    _managerPasskeyPolicy = null;
    _passkeys = UnitPasskeys(widget.unit.id!, widget.unit.title ?? '');
    _passkeys.addListener(_passkeyVisibilityChanged);
    _loading = _passkeys.refresh();
    _initialRows = true;
  }

  void _passkeyVisibilityChanged() {
    if (mounted &&
        (_showPasskeys != _passkeys.enabled ||
            _managerPasskeyPolicy != _passkeys.managerPolicy)) {
      setState(() {
        _showPasskeys = _passkeys.enabled;
        _managerPasskeyPolicy = _passkeys.managerPolicy;
      });
    }
  }

  Future<void> _openManagerPasskeyPolicy() async {
    final unit = widget.unit;
    final passkeys = _passkeys;
    if (!await passkeys.refresh() || !mounted || passkeys != _passkeys) return;
    final enabled = passkeys.managerPolicy;
    final organization = unit.organization;
    if (enabled == null || organization == null) return;
    await showManagerPasskeyPolicy(
      context,
      organization: organization,
      unit: unit.id!,
      scopeLabel: unit.title ?? '',
      enabled: enabled,
    );
    if (mounted && passkeys == _passkeys) await passkeys.refresh();
  }

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void didUpdateWidget(UnitUsersScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.unit.id != widget.unit.id) {
      _passkeys.dispose();
      _initialize();
    }
  }

  @override
  void dispose() {
    _passkeys.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<void>(
    future: _loading,
    builder: (context, snapshot) =>
        snapshot.connectionState == ConnectionState.done
        ? _grid(context)
        : const Center(child: CircularProgressIndicator()),
  );

  Widget _grid(BuildContext context) {
    controller = SingleDataGridController<UnitUserModel>(
      context: context,
      loadData: () async {
        if (!_initialRows) await _passkeys.refresh();
        _initialRows = false;
        return DbUsers.getAllUsersFromUnit(widget.unit.id!);
      },
      fromPlutoJson: UnitUserModel.fromPlutoJson,
      firstColumnType: DataGridFirstColumn.deleteAndCheck,
      idColumn: Tb.occasion_users.user,
      actionsExtended: DataGridActionsController(
        areAllActionsEnabled: RightsService.canUpdateUnitUsers,
      ),
      getNewObject: () => UnitUserModel.newRow(widget.unit.id!),
      headerChildren: [
        if (_managerPasskeyPolicy case final enabled?)
          DataGridAction(
            name: managerPasskeyPolicyLabel(enabled),
            action: (SingleDataGridController _, [_]) =>
                _openManagerPasskeyPolicy(),
          ),
        if (RightsService.canUpdateUnitUsers())
          DataGridAction(
            name: MemberAccessStrings.text('title'),
            action: (SingleDataGridController p0, [_]) =>
                MemberAccessDialog.show(
                  context,
                  'unit',
                  widget.unit.id!,
                  grid: p0,
                ),
          ),
        if (RightsService.hasCapability(
          AuthorizationCapabilities.unitUsersWrite,
        ))
          DataGridAction(
            name: CommonStrings.addExisting,
            action: (SingleDataGridController p0, [_]) async {
              var users = await DbUsers.getAllUsersFromUnit(widget.unit.id!);
              if (!context.mounted) return;
              await UsersTabHelper.addExistingToUnit(
                context,
                p0,
                users,
                controller!.reloadData,
                widget.unit.id!,
              );
            },
          ),
        DataGridAction(
          name: UserStrings.changePassword,
          requiresSelection: true,
          action: (SingleDataGridController p0, [_]) =>
              UsersTabHelper.setPassword(context, p0),
          isEnabled: RightsService.canUpdateUnitUsers,
        ),
      ],
      columnHelp: UserColumns.columnHelp,
      columns: [
        ...UserColumns.generateColumns(
          columnIdentifiers,
          canEditProfile: RightsService.canUpdateUnitUsers,
        ),
        if (_showPasskeys) _passkeys.column(),
      ],
    );

    return SingleTableDataGrid<UnitUserModel>(
      controller!,
      onCellEnter: _showPasskeys
          ? (grid) => _passkeys.activate(context, grid)
          : null,
    );
  }
}
