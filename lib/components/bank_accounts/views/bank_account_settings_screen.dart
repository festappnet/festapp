import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import '../bank_email_queue_summary.dart';
import '../supabase_bank_accounts.dart';
import 'bank_account_dialog_scope.dart';
import 'ticket_resale_payouts_dialog.dart';
import 'dart:async';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:festapp_core/eshop.dart';
import 'package:collection/collection.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/navigation/routed_tab_scaffold.dart';
import 'package:fstapp/components/bank_accounts/db_bank_accounts.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/components/bank_accounts/bank_account_strings.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_general_tab.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_incoming_payments_view.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_connection_tab.dart';
import 'package:fstapp/components/bank_accounts/views/bank_account_users_tab.dart';
import 'package:timeago/timeago.dart' as timeago;

class BankAccountSettingsScreen extends StatefulWidget {
  final int? unitId;
  final bool connectionOnly;
  final int? organizationId;
  final BankAccountModel account;
  final bool readOnly;

  final bool isDialog;
  final bool routed;
  final ValueChanged<BankAccountModel>? onUpdated;

  const BankAccountSettingsScreen({
    super.key,
    required int unitId,
    this.organizationId,
    required this.account,
    this.readOnly = false,
    this.isDialog = false,
    this.routed = false,
    this.onUpdated,
  })  : unitId = unitId,
        connectionOnly = false;

  /// Account administrators can open connection settings without unit rights.
  const BankAccountSettingsScreen.connection({
    super.key,
    required this.account,
  })  : unitId = null,
        organizationId = null,
        readOnly = false,
        isDialog = false,
        routed = false,
        onUpdated = null,
        connectionOnly = true;

  @override
  State<BankAccountSettingsScreen> createState() =>
      _BankAccountSettingsScreenState();
}

class _BankAccountSettingsScreenState extends State<BankAccountSettingsScreen>
    with SingleTickerProviderStateMixin {
  late BankAccountInputMode _inputMode;
  late bool _useSuggestedCurrency;

  late TextEditingController _ibanController;
  final _nationalDrafts = {
    for (final mode in [BankAccountInputMode.czech, BankAccountInputMode.slovak])
      mode: (
        number: TextEditingController(),
        bankCode: TextEditingController(),
      ),
  };

  late TextEditingController _titleController;
  late TextEditingController _creditorNameController;
  late TextEditingController _priorityController;
  late TextEditingController _tokenController;
  TabController? _tabController;
  (int, int, String?)? _incomingPaymentsScope;
  Future<BankEmailQueueSummary?>? _incomingPaymentsSummary;
  bool _incomingPaymentsCleared = false;
  DateTime? _expiryDate;

  late BankAccountModel _account;

  String? _pairingCode;
  List<String> _supportedCurrencies = [];
  bool _isSaving = false;
  List<Object?> _savedGeneral = [];
  List<Object?> _savedConnection = [];
  List<Object?> get _generalValues => [
    _titleController.text,
    _creditorNameController.text,
    _ibanController.text,
    for (final draft in _nationalDrafts.values) ...[
      draft.number.text,
      draft.bankCode.text,
    ],
    _supportedCurrencies.join(','),
    _inputMode,
  ];
  List<Object?> get _connectionValues => [_tokenController.text, _expiryDate];
  bool get _hasDraft =>
      !const ListEquality<Object?>().equals(_generalValues, _savedGeneral) ||
      !const ListEquality<Object?>().equals(
        _connectionValues,
        _savedConnection,
      );

  final _formKey = GlobalKey<FormState>();

  bool get _isReadOnly =>
      widget.readOnly ||
      _account.type == 'CASH' ||
      (_account.id != 0 &&
          !RightsService.hasBankCapability(
              _account.id, AuthorizationCapabilities.bankAccountsWrite));

  @override
  void initState() {
    super.initState();
    _account = widget.account;
    if (_account.id != 0 && !widget.readOnly) _loadBankSyncConnection();
    _titleController = TextEditingController(text: _account.title);
    _creditorNameController = TextEditingController(
      text: _account.creditorName,
    );
    _priorityController = TextEditingController(
      text: _account.priority.toString(),
    );
    _tokenController = TextEditingController();

    final accountNumber = _account.accountNumber ?? '';
    _ibanController = TextEditingController(text: accountNumber);
    final domesticMode = _syncNationalFieldsFromIban();

    _pairingCode = _account.pairingCode;
    _inputMode = BankAccountInputMode.iban;
    if (accountNumber.isEmpty) {
      _inputMode = BankAccountInputMode.czech;
    } else if (domesticMode != null &&
        _nationalIban(domesticMode) == IbanUtils.normalizeIban(accountNumber)) {
      _inputMode = domesticMode;
    }
    _supportedCurrencies = List.from(_account.supportedCurrencies);
    _expiryDate = _account.tokenExpiryDate;

    _initTabController();

    _useSuggestedCurrency = _account.id == 0 && _supportedCurrencies.isEmpty;
    if (_supportedCurrencies.isEmpty) {
      _supportedCurrencies.add(_suggestedCurrency);
    }

    _savedGeneral = _generalValues;
    _savedConnection = _connectionValues;
    timeago.setLocaleMessages('cs', timeago.CsMessages());
  }

  bool _isLoadingConnection = false;
  Timer? _connectionRefreshBurst;

  Future<void> _loadBankSyncConnection({bool background = false}) async {
    if (_isLoadingConnection || !mounted || (background && _isSaving)) return;
    _isLoadingConnection = true;
    Future<void> load() async {
      final connection =
          await DbBankAccounts.current.getConnection(_account.id);
      if (mounted && connection != null) {
        setState(() {
          _account = _account.copyWith(bankSync: connection);
          _pairingCode = connection.receivingAddress?.split('@').first;
        });
        widget.onUpdated?.call(_account);
      }
    }

    try {
      if (background) {
        await load();
      } else {
        await ExceptionHandler.guard(context, futureFunction: load);
      }
    } catch (error) {
      AppLogger.error('Could not refresh bank connection: $error');
    } finally {
      _isLoadingConnection = false;
    }
  }

  void _refreshAfterSynchronization() {
    _connectionRefreshBurst?.cancel();
    var remaining = 12;
    _connectionRefreshBurst =
        Timer.periodic(const Duration(seconds: 5), (timer) {
      if (!mounted || --remaining < 0) {
        timer.cancel();
        return;
      }
      // Read status while the bank service's own cooldown/polling and signed
      // webhook delivery finish. This never requests another Fio pull.
      _loadBankSyncConnection(background: true);
    });
  }

  Future<void> _connectBankSync(String mode) async {
    if (_isSaving) return;
    if (mode == 'email' && !_account.supportsEmailConnection) {
      _showError(BankAccountStrings.emailBankUnsupported);
      return;
    }
    setState(() => _isSaving = true);
    try {
      await DbBankAccounts.current
          .manage(_account.id, 'create', values: {'mode': mode});
      await _loadBankSyncConnection();
    } on BankSyncError catch (error) {
      if (mounted) _showError(BankAccountStrings.syncError(error.code));
    } catch (error) {
      if (mounted) ExceptionHandler.handle(context, error: error);
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  bool _isChangingSynchronization = false;

  Future<void> _changeSynchronization(bool enabled) async {
    if (_isSaving ||
        _isReadOnly ||
        !RightsService.hasBankCapability(
            _account.id, AuthorizationCapabilities.bankSyncManage)) return;
    setState(() {
      _isSaving = true;
      _isChangingSynchronization = true;
    });
    try {
      final result = await DbBankAccounts.current
          .manage(_account.id, enabled ? 'resume' : 'suspend');
      if (enabled) {
        _refreshAfterSynchronization();
        if (mounted && result['sync_pending'] == true) {
          ToastHelper.Show(context, BankAccountStrings.synchronizationPending);
        }
      } else {
        _connectionRefreshBurst?.cancel();
      }
    } catch (error) {
      _showError(
        BankAccountStrings.syncError(
          error is BankSyncError ? error.code : null,
        ),
      );
    } finally {
      await _loadBankSyncConnection();
      if (mounted) {
        setState(() {
          _isSaving = false;
          _isChangingSynchronization = false;
        });
      }
    }
  }

  String? get _enteredIban => _inputMode == BankAccountInputMode.iban
      ? _ibanController.text.trim()
      : _nationalIban(_inputMode);

  bool get _isFio => isFioBank(_enteredIban);

  String get _suggestedCurrency =>
      _inputMode == BankAccountInputMode.slovak ||
          (_inputMode == BankAccountInputMode.iban &&
              _domesticModeForIban() == BankAccountInputMode.slovak)
      ? 'EUR'
      : 'CZK';

  void _refreshSuggestedCurrency() {
    if (_account.id == 0 && _useSuggestedCurrency) {
      _supportedCurrencies = [_suggestedCurrency];
    }
  }

  @override
  void dispose() {
    _connectionRefreshBurst?.cancel();
    _ibanController.dispose();
    for (final draft in _nationalDrafts.values) {
      draft.number.dispose();
      draft.bankCode.dispose();
    }

    _titleController.dispose();
    _creditorNameController.dispose();
    _priorityController.dispose();
    _tokenController.dispose();
    _tabController?.dispose();
    super.dispose();
  }

  static final _nationalPattern = RegExp(
    r'^(?:(\d{1,6})\s*-\s*)?(\d{1,10})$',
  );

  String? _nationalIban(BankAccountInputMode mode) {
    final draft = _nationalDrafts[mode]!;
    final parts = _nationalPattern.firstMatch(draft.number.text.trim());
    final bankCode = draft.bankCode.text.trim();
    if (parts == null || !mode.banks.containsKey(bankCode)) return null;

    final generate = mode == BankAccountInputMode.slovak
        ? IbanUtils.generateSkIban
        : IbanUtils.generateCzIban;
    try {
      return generate(bankCode, parts[1] ?? '', parts[2]!);
    } on FormatException {
      return null;
    }
  }

  BankAccountInputMode? _domesticModeForIban() {
    final iban = IbanUtils.normalizeIban(_ibanController.text);
    if (iban.startsWith('CZ')) return BankAccountInputMode.czech;
    if (iban.startsWith('SK')) return BankAccountInputMode.slovak;
    return null;
  }

  BankAccountInputMode? _syncNationalFieldsFromIban() {
    final iban = _ibanController.text;
    final mode = _domesticModeForIban();
    if (mode == null) return null;

    final account = mode == BankAccountInputMode.slovak
        ? IbanUtils.parseSkIban(iban)
        : IbanUtils.parseCzIban(iban);
    if (account == null || !mode.banks.containsKey(account.bankCode)) {
      return null;
    }

    final draft = _nationalDrafts[mode]!;
    final prefix = account.prefix == '0' ? '' : '${account.prefix}-';
    draft.number.text = '$prefix${account.number}';
    draft.bankCode.text = account.bankCode;
    return mode;
  }

  String? _nationalFormat(String iban) {
    final parsed = IbanUtils.parseCzIban(iban);
    if (parsed == null || !czBanks.containsKey(parsed.bankCode)) return null;
    final draft = _nationalDrafts[BankAccountInputMode.czech]!;
    final number = draft.number.text.replaceAll(RegExp(r'\s'), '');
    return '$number/${parsed.bankCode}';
  }

  void _changeInputMode(BankAccountInputMode mode) {
    if (mode == _inputMode) return;

    setState(() {
      if (mode == BankAccountInputMode.iban) {
        final iban = _nationalIban(_inputMode);
        if (iban != null) {
          _ibanController.text = iban;
        }
      }
      _inputMode = mode;
      _refreshSuggestedCurrency();
    });
  }

  void _onIbanChanged() {
    setState(() {
      _syncNationalFieldsFromIban();
      _refreshSuggestedCurrency();
    });
  }

  void _onNationalAccountChanged() {
    setState(() {
      if (_domesticModeForIban() == _inputMode &&
          _nationalIban(_inputMode) == null) {
        _ibanController.clear();
      }
    });
  }

  String? _validateIban(String? value) {
    final iban = IbanUtils.normalizeIban(value ?? '');
    if (iban.isEmpty) return CommonStrings.fieldCannotBeEmpty;
    return IbanUtils.isValidIban(iban) ? null : CommonStrings.invalidFormat;
  }

  String? _validateAccountNumber(String? value) {
    final number = value?.trim() ?? '';
    if (number.isEmpty) return CommonStrings.fieldCannotBeEmpty;
    final bankCode = _nationalDrafts[_inputMode]!.bankCode.text.trim();
    if (!_nationalPattern.hasMatch(number) ||
        (_inputMode.banks.containsKey(bankCode) &&
            _nationalIban(_inputMode) == null)) {
      return _inputMode == BankAccountInputMode.slovak
          ? BankAccountStrings.invalidSlovakAccount
          : BankAccountStrings.invalidNationalAccount;
    }
    return null;
  }

  String? _validateBankCode(String? value) {
    final code = value?.trim() ?? '';
    if (code.isEmpty) return CommonStrings.fieldCannotBeEmpty;
    return _inputMode.banks.containsKey(code)
        ? null
        : CommonStrings.invalidFormat;
  }

  Future<void> _saveGeneralInfo() async {
    if (!_formKey.currentState!.validate()) return;

    final enteredIban = _enteredIban!;
    final normalizedIban = IbanUtils.normalizeIban(enteredIban);
    final existingIban = _account.accountNumber;
    // Existing connections compare the stored account identity verbatim.
    final iban =
        existingIban != null &&
            IbanUtils.normalizeIban(existingIban) == normalizedIban
        ? existingIban
        : normalizedIban.startsWith('SK')
        ? normalizedIban
        : enteredIban;
    final generalValues = _generalValues;
    final isCreation = _account.id == 0;

    setState(() => _isSaving = true);
    try {
      final updatedAccount = BankAccountModel(
        id: _account.id,
        title: _titleController.text,
        creditorName: _creditorNameController.text.trim().isEmpty
            ? null
            : _creditorNameController.text.trim(),
        accountNumber: iban,
        priority: int.tryParse(_priorityController.text) ?? _account.priority,
        type: _account.bankSync != null
            ? _account.type
            : (isFioBank(iban) ? 'FIO' : 'OTHER'),
        isAdmin: _account.isAdmin,
        supportedCurrencies: _supportedCurrencies,
        accountNumberHumanReadable: _nationalFormat(iban),
        tokenMasked: _account.tokenMasked,
        lastFetchTime: _account.lastFetchTime,
        lastFioFetchTime: _account.lastFioFetchTime,
        tokenExpiryDate: _account.tokenExpiryDate,
        pairingCode: _pairingCode,
        bankSync: _account.bankSync,
      );
      final newId = await DbBankAccounts.current.updateBankAccount(
        updatedAccount,
        unitId: widget.unitId,
        organizationId: widget.organizationId,
      );
      final savedAccount = updatedAccount.copyWith(id: newId);
      if (isCreation) await RightsService.refreshAfterAuthorizationChange();

      if (!mounted) return;

      setState(() {
        _account = savedAccount;
        _savedGeneral = generalValues;
      });
      widget.onUpdated?.call(savedAccount);

      if (isCreation) {
        if (widget.routed) {
          context.router.navigate(
            BankAccountDetailRoute(
              accountId: _account.id.toString(),
              children: [
                const BankAccountTabsRoute(
                  children: [BankAccountConnectionRoute()],
                ),
              ],
            ),
          );
        } else {
          _tabController?.animateTo(1);
        }
        ToastHelper.Show(
          context,
          savedAccount.supportsEmailConnection || savedAccount.type == 'FIO'
              ? "${CommonStrings.saved}. ${BankAccountStrings.setupConnectionNow}"
              : CommonStrings.saved,
        );
      } else {
        ToastHelper.Show(context, CommonStrings.saved);
      }

      if (widget.isDialog && _account.pairingCode == null) {
        if (!isCreation) {
          Navigator.pop(context, savedAccount);
        }
      } else if (!isCreation && widget.isDialog) {
        Navigator.pop(context, savedAccount);
      }
    } catch (e) {
      if (e.toString().contains("ACCOUNT_NUMBER_EXISTS")) {
        _showError(BankAccountStrings.accountNumberExists);
      } else if (e
          .toString()
          .contains('BANK_SYNC_ACCOUNT_IDENTITY_IMMUTABLE')) {
        _showError(BankAccountStrings.linkedAccountIdentity);
      } else if (e is BankSyncError) {
        _showError(BankAccountStrings.detailsSyncPending);
      } else {
        _showError("$e");
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  void _initTabController() {
    if (!widget.routed && !widget.connectionOnly)
      _tabController = TabController(length: 3, vsync: this);
  }

  void _showError(String message, {String? title}) {
    if (!mounted) return;
    showDialog(
      context: BankAccountDialogScope.contextOf(context),
      useRootNavigator: false,
      builder: (context) => AppAlertDialog(
        constraints: const BoxConstraints(maxWidth: 560),
        scrollable: true,
        title: Text(title ?? BankAccountStrings.errorTitle),
        content: SelectableText(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _rememberSavedToken() {
    final newToken = _tokenController.text;
    if (newToken.isNotEmpty) {
      final mask =
          "************${newToken.length >= 4 ? newToken.substring(newToken.length - 4) : newToken}";
      setState(() {
        _account = _account.copyWith(tokenMasked: mask);
      });
    }
  }

  Future<void> _saveToken() async {
    setState(() => _isSaving = true);
    try {
      await DbBankAccounts.current.updateBankAccountToken(
        _account.id,
        _tokenController.text,
        _expiryDate,
      );
      if (!mounted) return;

      _rememberSavedToken();
      _refreshAfterSynchronization();

      await _loadBankSyncConnection();
      if (!mounted) return;
      ToastHelper.Show(context, BankAccountStrings.tokenUpdated);
      _tokenController.clear();
      _savedConnection = _connectionValues;
    } catch (e) {
      if (!mounted) return;
      if (e is BankSyncError && e.tokenSaved) {
        _rememberSavedToken();
        _refreshAfterSynchronization();
        _tokenController.clear();
        _savedConnection = _connectionValues;
      }
      await _loadBankSyncConnection();
      if (mounted) {
        _showError(
          e is BankSyncError
              ? BankAccountStrings.syncError(e.code)
              : BankAccountStrings.syncError(null),
          title: e is BankSyncError && e.tokenSaved
              ? (e.code == 'fio_token_invalid_or_inactive'
                  ? BankAccountStrings.tokenAwaitingActivation
                  : BankAccountStrings.tokenSavedNeedsVerification)
              : BankAccountStrings.errorSavingToken,
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _regenerateToken({bool silent = false}) async {
    if (!silent) {
      bool? confirm = await showDialog<bool>(
        context: BankAccountDialogScope.contextOf(context),
        useRootNavigator: false,
        builder: (context) => AppAlertDialog(
          title: Text(BankAccountStrings.regenerateToken),
          content: Text(BankAccountStrings.regenerateTokenConfirmation),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(BankAccountStrings.cancel),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: Text(BankAccountStrings.regenerateToken),
            ),
          ],
        ),
      );
      if (confirm != true) return;
    }

    setState(() => _isSaving = true);
    try {
      final newToken =
          await DbBankAccounts.current.regenerateBankAccountPairingCode(
        _account.id,
      );
      setState(() {
        _pairingCode = newToken;
        _account = _account.copyWith(pairingCode: newToken);
      });
      await _loadBankSyncConnection();
      if (!silent) {
        if (!mounted) return;
        ToastHelper.Show(context, BankAccountStrings.tokenUpdated);
      }
    } catch (e) {
      _showError("${BankAccountStrings.errorSavingToken}: $e");
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _showAddCurrencyDialog() async {
    final controller = TextEditingController();
    await showDialog(
      context: BankAccountDialogScope.contextOf(context),
      useRootNavigator: false,
      builder: (context) => AppAlertDialog(
        title: Text(BankAccountStrings.addCurrency),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              children: ['CZK', 'EUR']
                  .where((c) => !_supportedCurrencies.contains(c))
                  .map(
                    (c) => ActionChip(
                      label: Text(c),
                      onPressed: () => Navigator.pop(context, c),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: controller,
              decoration: InputDecoration(
                labelText: BankAccountStrings.currencyCodeLabel,
                hintText: BankAccountStrings.currencyHint,
              ),
              textCapitalization: TextCapitalization.characters,
              maxLength: 3,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(BankAccountStrings.cancel),
          ),
          ElevatedButton(
            onPressed: () {
              final val = controller.text.toUpperCase();
              if (val.length == 3) {
                Navigator.pop(context, val);
              } else {
                ToastHelper.Show(
                  context,
                  BankAccountStrings.invalidCurrencyCode,
                );
              }
            },
            child: Text(BankAccountStrings.addCurrency),
          ),
        ],
      ),
    ).then((val) {
      if (val != null && val is String && val.length == 3) {
        if (!_supportedCurrencies.contains(val)) {
          setState(() {
            _useSuggestedCurrency = false;
            _supportedCurrencies.add(val);
          });
        }
      }
    });
  }

  Widget _general(BuildContext context) {
    final draft = _nationalDrafts[_inputMode] ??
        _nationalDrafts[BankAccountInputMode.czech]!;
    final general = BankAccountGeneralTab(
      isReadOnly: _isReadOnly,
      isSaving: _isSaving,
      formKey: _formKey,
      titleController: _titleController,
      creditorNameController: _creditorNameController,
      ibanController: _ibanController,
      nationalAccountController: draft.number,
      bankCodeController: draft.bankCode,
      inputMode: _inputMode,
      onInputModeChanged: _changeInputMode,
      validateIban: _validateIban,
      validateAccountNumber: _validateAccountNumber,
      validateBankCode: _validateBankCode,
      supportedCurrencies: _supportedCurrencies,
      onAddCurrency: _showAddCurrencyDialog,
      onRemoveCurrency: (currency) => setState(() {
        _useSuggestedCurrency = false;
        _supportedCurrencies.remove(currency);
      }),
      onSave: _saveGeneralInfo,
      onIbanChanged: _onIbanChanged,
      onNationalAccountChanged: _onNationalAccountChanged,
    );
    if (_account.id == 0 || _isReadOnly || !_account.resalePayoutsAvailable) {
      return general;
    }
    return Column(
      children: [
        Expanded(child: general),
        Padding(
          padding: const EdgeInsets.all(12),
          child: OutlinedButton.icon(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => TicketResalePayoutsDialog(
                accountId: _account.id,
                bank: DbBankAccounts.current,
              ),
            ),
            icon: const Icon(Icons.payments_outlined),
            label: Text(TicketResalePayoutsDialog.title),
          ),
        ),
      ],
    );
  }
  Widget _connection(BuildContext context) {
    return BankAccountConnectionTab(
        account: _account,
        isReadOnly: _isReadOnly,
        isFio: _isFio,
        isSaving: _isSaving,
        pairingCode: _pairingCode,
        onConnectEmail:
            _account.id == 0 ? null : () => _connectBankSync('email'),
        onRegenerateToken: _regenerateToken,
        tokenController: _tokenController,
        expiryDate: _expiryDate,
        onExpiryDateChanged: (d) => setState(() => _expiryDate = d),
        onSaveToken: _saveToken,
        onSynchronizationChanged: _changeSynchronization,
        isChangingSynchronization: _isChangingSynchronization,
        onRefreshConnection: widget.readOnly || _account.id == 0
            ? null
            : () => _loadBankSyncConnection(background: true),
      );
  }
  bool get _canReviewIncomingPayments =>
      !_isReadOnly &&
      RightsService.hasCapability(
        AuthorizationCapabilities.bankAccountsUnitManage,
      ) &&
      RightsService.hasBankCapability(
        _account.id,
        AuthorizationCapabilities.bankSyncManage,
      );

  Future<BankEmailQueueSummary?> _loadIncomingPayments(
    SupabaseBankAccounts bank,
    int unitId,
    int accountId,
  ) async {
    try {
      final groups = await bank.getUnitEmailQueueSummary(unitId);
      return groups.firstWhereOrNull(
        (group) => group.accounts.any((account) => account.id == accountId),
      );
    } catch (error, stack) {
      AppLogger.error('Could not load pending bank payments: $error\n$stack');
      return null;
    }
  }

  Widget _routedEditor() {
    final scope = _canReviewIncomingPayments
        ? (widget.unitId!, _account.id, RightsService.currentUser()?.id)
        : null;
    if (_incomingPaymentsScope != scope) {
      _incomingPaymentsScope = scope;
      _incomingPaymentsCleared = false;
      _incomingPaymentsSummary = scope == null
          ? null
          : _loadIncomingPayments(DbBankAccounts.current, scope.$1, scope.$2);
    }
    final summary = _incomingPaymentsSummary;
    return FutureBuilder(
      future: summary,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final group = snapshot.data;
        final showIncomingPayments = scope != null &&
            !_incomingPaymentsCleared &&
            group != null &&
            group.pendingCount > 0;
        return BankAccountEditorScope(
          general: _general,
          connection: _connection,
          incomingPayments: showIncomingPayments
              ? (_) => BankAccountIncomingPaymentsView(
                    key: ValueKey(scope),
                    accountId: scope.$2,
                    accounts: group.accounts,
                    bank: DbBankAccounts.current,
                    onEmpty: (feedback) {
                      if (!mounted || _incomingPaymentsSummary != summary) return;
                      if (feedback != null) ToastHelper.Show(context, feedback);
                      setState(() => _incomingPaymentsCleared = true);
                    },
                  )
              : null,
          users: _users,
          child: const AutoRouter(),
        );
      },
    );
  }

  Widget _users(BuildContext context) => BankAccountUsersTab(
        accountId: _account.id,
        unitId: widget.unitId!,
        isReadOnly: _isReadOnly,
      );
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: RightsService.occasionLinkModelNotifier,
        builder: (context, _, __) => _buildContent(context),
      );

  Widget _buildContent(BuildContext context) {
    if (widget.connectionOnly) {
      return NavigationDraftBoundary(
        isDirty: () => _hasDraft,
        child: Scaffold(
          appBar: AppBar(
              title: Text(_account.title ??
                  BankAccountStrings.bankAccountSettingsTitle)),
          body: _connection(context),
        ),
      );
    }
    if (widget.routed) {
      return NavigationDraftBoundary(
        isDirty: () => _hasDraft,
        child: _routedEditor(),
      );
    }
    final content = Column(
      children: [
        if (widget.isDialog)
          _BankAccountDialogHeader(
            title:
                _account.title ?? BankAccountStrings.bankAccountSettingsTitle,
            onClose: () => Navigator.pop(context),
          ),
        TabBar(
          controller: _tabController,
          labelColor: Theme.of(context).primaryColor,
          tabs: [
            Tab(text: BankAccountStrings.generalTab),
            Tab(text: BankAccountStrings.bankConnectionTab),
            Tab(text: BankAccountStrings.usersTab),
          ],
        ),
        Expanded(
          child: TabBarView(
            controller: _tabController,
            children: [
              _general(context),
              _connection(context),
              _users(context),
            ],
          ),
        ),
        if (widget.isDialog)
          Padding(
            padding: const EdgeInsets.all(8.0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(BankAccountStrings.cancel),
                ),
              ],
            ),
          ),
      ],
    );

    if (widget.isDialog) {
      return AppDialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 800),
          child: content,
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _account.title ?? BankAccountStrings.bankAccountSettingsTitle,
        ),
      ),
      body: content,
    );
  }
}

class _BankAccountDialogHeader extends StatelessWidget {
  final String title;
  final VoidCallback onClose;
  const _BankAccountDialogHeader({required this.title, required this.onClose});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(16),
        child: AppDialogHeader(
          title: Text(title, style: Theme.of(context).textTheme.titleLarge),
          onClose: onClose,
        ),
      );
}

/// URL-backed editor with the same compact presentation as the creation dialog.
class RoutedBankAccountDialog extends StatefulWidget {
  final String title;
  final Widget child;
  final VoidCallback onClose;
  const RoutedBankAccountDialog({
    super.key,
    required this.title,
    required this.child,
    required this.onClose,
  });
  @override
  State<RoutedBankAccountDialog> createState() =>
      _RoutedBankAccountDialogState();
}

class _RoutedBankAccountDialogState extends State<RoutedBankAccountDialog> {
  final _overlay = OverlayPortalController();
  final _dialogNavigator = GlobalKey<NavigatorState>();
  bool _visible = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Retained inactive tabs and denied administration scopes must hide the modal.
    final visible =
        TickerMode.of(context) && (ModalRoute.of(context)?.isCurrent ?? true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_visible != visible) setState(() => _visible = visible);
      // Keep the native child router mounted while a retained section is hidden.
      if (!_overlay.isShowing) _overlay.show();
    });
  }

  @override
  Widget build(BuildContext context) => OverlayPortal.targetsRootOverlay(
        controller: _overlay,
        overlayChildBuilder: _buildDialog,
        child: const SizedBox.shrink(),
      );
  Widget _buildDialog(BuildContext context) => Offstage(
        offstage: !_visible,
        child: NavigatorPopHandler<Object?>(
          enabled: _visible,
          onPopWithResult: (result) =>
              _dialogNavigator.currentState?.maybePop(result),
          child: Navigator(
            key: _dialogNavigator,
            pages: [
              MaterialPage<void>(
                child: Builder(
                  builder: (dialogContext) => BankAccountDialogScope(
                    dialogContext: dialogContext,
                    child: _buildDialogShell(dialogContext),
                  ),
                ),
              ),
            ],
            onDidRemovePage: (_) {},
          ),
        ),
      );

  Widget _buildDialogShell(BuildContext context) => BlockSemantics(
        child: FocusScope(
          autofocus: true,
          canRequestFocus: _visible,
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                ModalBarrier(
                  color: Colors.black54,
                  onDismiss: widget.onClose,
                  semanticsLabel: MaterialLocalizations.of(context)
                      .modalBarrierDismissLabel,
                ),
                AppDialog(
                  onClose: widget.onClose,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 600,
                      maxHeight: 800,
                    ),
                    child: Column(
                      children: [
                        _BankAccountDialogHeader(
                          title: widget.title,
                          onClose: widget.onClose,
                        ),
                        Expanded(child: widget.child),
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                onPressed: widget.onClose,
                                child: Text(BankAccountStrings.cancel),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}

class BankAccountEditorScope extends InheritedWidget {
  final WidgetBuilder general;
  final WidgetBuilder connection;
  final WidgetBuilder? incomingPayments;
  final WidgetBuilder users;
  const BankAccountEditorScope({
    super.key,
    required this.general,
    required this.connection,
    required this.incomingPayments,
    required this.users,
    required super.child,
  });
  static BankAccountEditorScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BankAccountEditorScope>()!;
  @override
  bool updateShouldNotify(BankAccountEditorScope oldWidget) => true;
}

@RoutePage()
class BankAccountGeneralPage extends StatelessWidget {
  const BankAccountGeneralPage({super.key});
  @override
  Widget build(BuildContext context) =>
      BankAccountEditorScope.of(context).general(context);
}

@RoutePage()
class BankAccountConnectionPage extends StatelessWidget {
  const BankAccountConnectionPage({super.key});
  @override
  Widget build(BuildContext context) =>
      BankAccountEditorScope.of(context).connection(context);
}

@RoutePage()
class BankAccountIncomingPaymentsPage extends StatelessWidget {
  const BankAccountIncomingPaymentsPage({super.key});
  @override
  Widget build(BuildContext context) =>
      BankAccountEditorScope.of(context).incomingPayments?.call(context) ??
      const SizedBox.shrink();
}

@RoutePage()
class BankAccountUsersPage extends StatelessWidget {
  const BankAccountUsersPage({super.key});
  @override
  Widget build(BuildContext context) =>
      BankAccountEditorScope.of(context).users(context);
}

@RoutePage()
class BankAccountTabsPage extends StatelessWidget {
  const BankAccountTabsPage({super.key});
  @override
  Widget build(BuildContext context) {
    Localizations.localeOf(context);
    final tabs = [
      RoutedTabDefinition(
        slug: NavigationPaths.general,
        route: const BankAccountGeneralRoute(),
        label: BankAccountStrings.generalTab,
        icon: Icons.account_balance,
      ),
      if (BankAccountEditorScope.of(context).incomingPayments != null)
        RoutedTabDefinition(
          slug: NavigationPaths.incomingPayments,
          route: const BankAccountIncomingPaymentsRoute(),
          label: BankAccountStrings.incomingPayments,
          icon: Icons.inbox_outlined,
        ),
      RoutedTabDefinition(
        slug: NavigationPaths.connection,
        route: const BankAccountConnectionRoute(),
        label: BankAccountStrings.bankConnectionTab,
        icon: Icons.link,
      ),
      RoutedTabDefinition(
        slug: NavigationPaths.users,
        route: const BankAccountUsersRoute(),
        label: BankAccountStrings.usersTab,
        icon: Icons.people,
      ),
    ];
    return RoutedTabScaffold(
      tabs: tabs,
      builder: (context, child, controller) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final minTabWidth = MediaQuery.textScalerOf(context).scale(120);
              final scrollable = constraints.maxWidth < tabs.length * minTabWidth;
              return TabBar(
                controller: controller,
                isScrollable: scrollable,
                tabAlignment: scrollable ? TabAlignment.start : TabAlignment.fill,
                labelColor: Theme.of(context).primaryColor,
                tabs: [for (final tab in tabs) Tab(text: tab.label)],
              );
            },
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}
