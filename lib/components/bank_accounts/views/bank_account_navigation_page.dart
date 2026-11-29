import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';

import '../../eshop/orders_strings.dart';

import 'package:fstapp/app_router.gr.dart';

import 'bank_accounts_load_scope.dart';
import 'unit_incoming_payments_view.dart';

import 'package:fstapp/components/bank_accounts/views/unit_bank_accounts_screen.dart';
import 'package:fstapp/components/bank_accounts/bank_account_strings.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/bank_accounts/db_bank_accounts.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_settings_screen.dart';
import 'package:fstapp/components/unit/views/unit_admin_page.dart';

@RoutePage()
class UnitIncomingPaymentsPage extends StatelessWidget {
  const UnitIncomingPaymentsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final unitId = UnitAdministrationScope.of(context).unit.id!;
    if (!RightsService.hasCapability(
      AuthorizationCapabilities.bankAccountsUnitManage,
    )) {
      return const SizedBox.shrink();
    }
    final query = context.routeData.queryParams;
    final accountId = int.tryParse(query.optString('accountId') ?? '');
    final hasConnectionIssue = query.optString('connectionIssue') == 'true';
    return UnitIncomingPaymentsView(
      key: ValueKey((unitId, RightsService.currentUser()?.id)),
      unitId: unitId,
      bank: DbBankAccounts.current,
      focusedAccountId: accountId,
      connectionSettingsAccountId:
          hasConnectionIssue &&
              RightsService.hasBankCapability(
                accountId,
                AuthorizationCapabilities.bankSyncManage,
              )
          ? accountId
          : null,
    );
  }
}

@RoutePage()
class UnitBankAccountsNavigationPage extends StatelessWidget {
  const UnitBankAccountsNavigationPage({super.key});
  @override
  Widget build(BuildContext context) => const BankAccountsNavigationView();
}

class BankAccountsNavigationView extends StatefulWidget {
  final WidgetBuilder? listBuilder;
  final Future<List<BankAccountModel>> Function(int)? loadAccounts;
  const BankAccountsNavigationView({
    super.key,
    this.listBuilder,
    this.loadAccounts,
  });
  @override
  State<BankAccountsNavigationView> createState() =>
      _BankAccountsNavigationViewState();
}

class _BankAccountsNavigationViewState
    extends State<BankAccountsNavigationView> {
  bool _hadDetail = false;
  int _listRevision = 0;
  Future<List<BankAccountModel>>? _accounts;
  int? _loadedUnitId;
  @override
  Widget build(BuildContext context) => AutoRouter(
    builder: (context, navigator) {
      final unit = UnitAdministrationScope.of(context).unit;
      final hasDetail =
          context.router.current.name == BankAccountDetailRoute.name;
      if (_loadedUnitId != unit.id) {
        _loadedUnitId = unit.id;
        _accounts = null;
      }
      if (_hadDetail && !hasDetail) {
        _listRevision++;
        _accounts = null;
      }
      _hadDetail = hasDetail;
      return BankAccountsLoadScope(
        load: (refresh) {
          if (refresh) _accounts = null;
          return _accounts ??=
              (widget.loadAccounts ??
              DbBankAccounts.current.getBankAccountsForUnit)(unit.id!);
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            KeyedSubtree(
              key: ValueKey(_listRevision),
              child: Builder(
                builder: (context) =>
                    widget.listBuilder?.call(context) ??
                    UnitBankAccountsScreen(unitId: unit.id!),
              ),
            ),
            // The empty native list route must not intercept its underlay's
            // edit/add buttons. Detail routes keep their normal pointer handling.
            IgnorePointer(ignoring: !hasDetail, child: navigator),
          ],
        ),
      );
    },
  );
}

// The list stays underneath the routed dialog, including on a direct deep link.
@RoutePage(name: 'UnitBankAccountsListRoute')
class UnitBankAccountsListPage extends StatelessWidget {
  const UnitBankAccountsListPage({super.key});
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

@RoutePage()
class BankAccountDetailPage extends StatefulWidget {
  final String accountId;
  final Future<List<BankAccountModel>> Function(int)? loadAccounts;
  const BankAccountDetailPage({
    super.key,
    @pathParam required this.accountId,
    this.loadAccounts,
  });
  @override
  State<BankAccountDetailPage> createState() => _BankAccountDetailPageState();
}

class _BankAccountDetailPageState extends State<BankAccountDetailPage> {
  BankAccountModel? _account;
  bool _failed = false;
  int _generation = 0;
  int? _unitId;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final id = UnitAdministrationScope.of(context).unit.id!;
    if (_unitId != id) {
      _unitId = id;
      _load();
    }
  }

  @override
  void didUpdateWidget(BankAccountDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountId != widget.accountId) {
      _account = null;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final id = _unitId!;
    if (int.tryParse(widget.accountId) == null) {
      setState(() => _failed = true);
      return;
    }
    try {
      final scope = BankAccountsLoadScope.maybeOf(context);
      final accounts = await (widget.loadAccounts != null
          ? widget.loadAccounts!(id)
          : scope?.load(false) ??
                DbBankAccounts.current.getBankAccountsForUnit(id));
      if (!mounted || generation != _generation) return;
      BankAccountModel? account;
      for (final candidate in accounts) {
        if (candidate.id == int.tryParse(widget.accountId)) account = candidate;
      }
      setState(() {
        // The loaded route scope owns this unit. Global rights may temporarily
        // change while the enclosing boundary refreshes; it gates visibility.
        _account = account;
        _failed = _account == null;
      });
    } catch (_) {
      if (mounted && generation == _generation) setState(() => _failed = true);
    }
  }

  void _back() {
    RetainedDraftGuard.instance.leaveOwner(
      context,
      () => context.router.replaceAll([UnitBankAccountsListRoute()]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return RoutedBankAccountDialog(
      title: _account?.title ?? BankAccountStrings.bankAccountSettingsTitle,
      onClose: _back,
      child: _failed || _account == null
          ? Center(
              child: _failed
                  ? const Text('Not found or access denied')
                  : const CircularProgressIndicator(),
            )
          : BankAccountSettingsScreen(
              key: ValueKey(widget.accountId),
              unitId: _unitId!,
              account: _account!,
              onUpdated: (account) => setState(() => _account = account),
              readOnly: !RightsService.hasBankCapability(
                _account!.id,
                AuthorizationCapabilities.bankAccountsWrite,
              ),
              routed: true,
            ),
    );
  }
}

/// The direct entry point uses the same account and linked-unit capability.
@RoutePage()
class BankAccountConnectionSettingsPage extends StatefulWidget {
  final String accountId;
  const BankAccountConnectionSettingsPage({
    super.key,
    @pathParam required this.accountId,
  });
  @override
  State<BankAccountConnectionSettingsPage> createState() =>
      _BankAccountConnectionSettingsPageState();
}

class _BankAccountConnectionSettingsPageState
    extends State<BankAccountConnectionSettingsPage> {
  BankAccountModel? _account;
  bool _failed = false;
  int _generation = 0;
  @override
  void initState() {
    super.initState();
    RightsService.occasionLinkModelNotifier.addListener(_rightsChanged);
    _load();
  }

  @override
  void didUpdateWidget(BankAccountConnectionSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountId != widget.accountId) _load();
  }

  void _rightsChanged() => _load();
  @override
  void dispose() {
    _generation++;
    RightsService.occasionLinkModelNotifier.removeListener(_rightsChanged);
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _account = null;
      _failed = false;
    });
    try {
      final id = int.tryParse(widget.accountId);
      if (id == null || id <= 0) throw const FormatException('invalid_account');
      final unitId = RightsService.currentUnit()?.id;
      if (unitId == null ||
          !RightsService.hasCapability(
            AuthorizationCapabilities.bankAccountsUnitManage,
          ))
        throw StateError('PAYMENT_BANK_SCOPE_UNAVAILABLE');
      final accounts = await DbBankAccounts.current.getBankAccountsForUnit(
        unitId,
      );
      if (unitId != RightsService.currentUnit()?.id ||
          !RightsService.hasCapability(
            AuthorizationCapabilities.bankAccountsUnitManage,
          ))
        throw StateError('PAYMENT_BANK_SCOPE_CHANGED');
      BankAccountModel? account;
      for (final candidate in accounts) {
        // The server RPC returns only accounts administered by this user.
        if (candidate.id == id &&
            RightsService.hasBankCapability(
              id,
              AuthorizationCapabilities.bankSyncManage,
            )) {
          account = candidate.copyWith(isAdmin: true);
        }
      }
      if (!mounted || generation != _generation) return;
      setState(() {
        _account = account;
        _failed = account == null;
      });
    } catch (_) {
      if (mounted && generation == _generation) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) => _account != null
      ? BankAccountSettingsScreen.connection(
          key: ValueKey(_account!.id),
          account: _account!,
        )
      : Scaffold(
          appBar: AppBar(
            title: Text(BankAccountStrings.bankAccountSettingsTitle),
          ),
          body: Center(
            child: _failed
                ? Text(OrdersStrings.bankSyncWarningSettingsUnavailable)
                : const CircularProgressIndicator(),
          ),
        );
}
