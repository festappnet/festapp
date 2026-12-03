import 'package:festapp_core/sync.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:flutter/foundation.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:festapp_core/eshop.dart';
import 'package:uuid/uuid.dart';

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:fstapp/services/app_logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../eshop/db_orders.dart';
import 'bank_email_queue_summary.dart';

bool isBankAccountOrderConflict(Object error) =>
    error is _BankAccountOrderChanged;

class _BankAccountOrderChanged implements Exception {
  const _BankAccountOrderChanged();
}

class SupabaseBankAccounts {
  SupabaseBankAccounts(this._supabase);
  final SupabaseClient _supabase;
  final Map<int, int> _accountUnitContexts = {};

  Future<List<Map<String, dynamic>>> getTicketResalePayouts(int accountId) async {
    final rows = await _rpc(
      'get_ticket_resale_payouts',
      params: {'p_bank_account': accountId},
    ) as List;
    return rows.cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> getTicketResalePayoutInstructions(
    int accountId,
    String transferId,
  ) => DbOrders.bankTransferInstructions({
    'bankAccountId': accountId,
    'transferId': transferId,
  }, client: _supabase);

  Future<List<Map<String, dynamic>>> getTicketResaleFinanceReviews(
    int accountId,
  ) async {
    final rows = await _rpc(
      'get_ticket_resale_finance_reviews',
      params: {'p_bank_account': accountId},
    ) as List;
    return rows.cast<Map<String, dynamic>>();
  }

  Future<List<BankEmailQueueSummary>> getUnitEmailQueueSummary(int unitId) async {
    final rows = await _rpc(
      'get_unit_bank_email_queue_summary_v1',
      params: {'p_unit_id': unitId},
    ) as List;
    return rows
        .cast<Map<String, dynamic>>()
        .map(BankEmailQueueSummary.fromJson)
        .toList();
  }

  Future<Map<String, dynamic>> getEmailQueuePage(
    int accountId,
    Map<String, dynamic>? cursor,
  ) async => Map<String, dynamic>.from(
    await _rpc(
      'get_bank_sync_email_queue_page_v1',
      params: {'p_bank_account_id': accountId, 'p_cursor': cursor},
    ) as Map,
  );

  Future<List<Map<String, dynamic>>> findEmailTargets(
    int accountId,
    Map<String, dynamic> facts,
    String query,
  ) async => (await _rpc(
    'find_bank_sync_email_targets_v1',
    params: {
      'p_bank_account_id': accountId,
      'p_facts': facts,
      'p_query': query,
    },
  ) as List).map((row) => Map<String, dynamic>.from(row as Map)).toList();

  Future<void> dismissEmail(
    int accountId,
    Map<String, dynamic> row,
    String reason,
  ) async {
    await _rpc(
      'dismiss_bank_sync_email_observation',
      params: {
        'p_bank_account_id': accountId,
        'p_delivery_id': row['delivery_id'],
        'p_expected_body_sha256': row['body_sha256'],
        'p_reason': reason,
      },
    );
  }

  Future<Map<String, dynamic>> confirmEmail(
    int accountId,
    Map<String, dynamic> row,
    int paymentInfoId, {
    bool notDuplicate = false,
  }) async => Map<String, dynamic>.from(
    await _rpc(
      'confirm_bank_sync_email_observation',
      params: {
        'p_bank_account_id': accountId,
        'p_delivery_id': row['delivery_id'],
        'p_payment_info_id': paymentInfoId,
        'p_expected_body_sha256': row['body_sha256'],
        'p_checked_internet_banking': true,
        'p_not_duplicate': notDuplicate,
        'p_duplicate_review_token': notDuplicate
            ? row['duplicate_review_token']
            : null,
      },
    ) as Map,
  );

  Future<Map<String, dynamic>> _bankCommand(
    String action,
    Map<String, dynamic> payload, {
    int? unitId,
  }) async {
    final unit = unitId ?? _accountUnitContexts[payload['accountId']];
    const operation = 'manage_bank_authoring';
    final parameters = {
      'p_unit': unit,
      'p_organization': null,
      'p_action': action,
      'p_payload': payload,
    };
    final transport = ClientCommandTransport.supabase(_supabase, durable: true);
    final pending = action == 'reorder'
        ? await transport.pendingIntent(operation, parameters)
        : null;
    // Recover the original outcome without dispatching an earlier move.
    // A different move needs a fresh displayed order.
    final resumesReorder = pending != null &&
        jsonDecode(pending.requestJson)['p_action'] == 'reorder';
    final response = ClientCommandResponse.from(
      resumesReorder
          ? await transport.resume(pending, recoveryFunction: 'recover_bank_reorder')
          : await transport.invoke(operation, parameters),
    );
    if (action == 'reorder' &&
        response.status == 'conflict' &&
        response.data['reason'] == 'BANK_ACCOUNT_ORDER_CHANGED') {
      throw const _BankAccountOrderChanged();
    }
    if (response.code != 200) throw StateError('Bank command rejected');
    if (resumesReorder &&
        !listEquals(
          response.data['accountOrder'] as List?,
          payload['accountOrder'] as List?,
        )) {
      throw const _BankAccountOrderChanged();
    }
    return response.data;
  }

  Future<dynamic> _rpc(String function, {Map<String, dynamic>? params}) async {
    try {
      return await _supabase.rpc(function, params: params);
    } on PostgrestException catch (error) {
      if (error.code == '42501') {
        await RightsService.refreshAfterAuthorizationDenial(error: error);
      }
      rethrow;
    }
  }

  Future<FunctionResponse> _invokeBankSync({
    required Map<String, dynamic> body,
  }) async {
    try {
      final response = await _supabase.functions.invoke(
        'bank-sync-manage',
        body: body,
      );
      if (response.status == 403) {
        await RightsService.refreshAfterAuthorizationDenial();
      }
      return response;
    } on FunctionException catch (error) {
      if (error.status == 403) {
        await RightsService.refreshAfterAuthorizationDenial(error: error);
      }
      rethrow;
    }
  }

  final connectionChanges = ValueNotifier<({int accountId, int revision})>((
    accountId: 0,
    revision: 0,
  ));
  final Map<int, String> _connectionSnapshots = {};

  void _connectionChanged(int accountId) {
    connectionChanges.value = (
      accountId: accountId,
      revision: connectionChanges.value.revision + 1,
    );
  }

  final Map<String, String> _operationIds = {};
  Future<Map<String, dynamic>> manage(
    int accountId,
    String operation, {
    Map<String, dynamic> values = const {},
  }) async {
    final payloadHash = sha256.convert(utf8.encode(jsonEncode(values)));
    final key = '$accountId:$operation:$payloadHash';
    final operationId = _operationIds.putIfAbsent(key, () => const Uuid().v4());
    late final FunctionResponse response;
    try {
      response = await _invokeBankSync(
        body: {
          'account_id': accountId,
          'operation': operation,
          'operation_id': operationId,
          ...values,
        },
      );
    } on FunctionException catch (error) {
      throw BankSyncError.fromResponse(
        error.details is Map ? error.details as Map : const {},
      );
    }
    final result = Map<String, dynamic>.from(response.data as Map);
    if (response.status >= 400 || result.containsKey('error')) {
      throw BankSyncError.fromResponse(result);
    }
    _operationIds.remove(key);
    if ([
      'resume',
      'suspend',
      'sync',
      'set_token',
      'create',
    ].contains(operation)) {
      _connectionChanged(accountId);
    }
    if (result.containsKey('verification_error')) {
      throw BankSyncError.fromResponse(result);
    }
    return result;
  }

  Future<BankSyncConnection?> getConnection(int accountId) async {
    final response = await _invokeBankSync(
      body: {'account_id': accountId, 'operation': 'status'},
    );
    if (response.status >= 400) {
      throw BankSyncError.fromResponse(
        response.data is Map ? response.data as Map : const {},
      );
    }
    if (response.data == null) return null;
    final connection = BankSyncConnection.fromJson(
      Map<String, dynamic>.from(response.data as Map),
    );
    final snapshot = jsonEncode(connection.toJson());
    final previous = _connectionSnapshots[accountId];
    _connectionSnapshots[accountId] = snapshot;
    if (previous != null && previous != snapshot) _connectionChanged(accountId);
    return connection;
  }

  Future<List<BankAccountModel>> getBankAccountsForUnit(int unitId) async {
    final response = await _rpc(
      'get_bank_accounts_for_unit_management',
      params: {'p_unit_id': unitId},
    );
    final accounts =
        (response as List).map((e) => BankAccountModel.fromJson(e)).toList();
    for (final account in accounts) {
      _accountUnitContexts[account.id] = unitId;
    }
    return accounts;
  }

  Future<int> updateBankAccount(
    BankAccountModel account, {
    int? unitId,
    int? organizationId,
  }) async {
    // Account details remain owned by Festapp; SQL queues the BankSync update.
    final response = await _bankCommand('save', {
      'accountId': account.id == 0 ? null : account.id,
      'accountNumber': account.accountNumber,
      'title': account.title,
      'creditorName': account.creditorName,
      'type': account.type,
      'currencies': account.supportedCurrencies,
      'displayNumber': account.accountNumberHumanReadable,
    }, unitId: unitId);
    final id = response['accountId'] as int;
    if (account.id != 0) await manage(id, 'update_details');
    return id;
  }

  Future<String> regenerateBankAccountPairingCode(int bankAccountId) async {
    final result = await manage(bankAccountId, 'rotate_pairing');
    return (result['receiving_address'] as String).split('@').first;
  }

  Future<List<BankAccountUser>> getBankAccountUsers(
    int bankAccountId, {
    int? unitId,
  }) async {
    final response = await _rpc(
      "get_bank_account_users",
      params: {"p_bank_account_id": bankAccountId, "p_unit_id": unitId},
    );
    return (response as List).map((e) => BankAccountUser.fromJson(e)).toList();
  }

  Future<void> updateBankAccountUser(
    int bankAccountId,
    String email,
    bool isAdmin,
    bool isSupport,
  ) async {
    await _bankCommand('user', {
      'accountId': bankAccountId,
      'email': email,
      'isAdmin': isAdmin,
      'isSupport': isSupport,
    });
  }

  Future<void> removeBankAccountUser(int bankAccountId, String email) =>
      updateBankAccountUser(bankAccountId, email, false, false);

  Future<void> updateBankAccountToken(
    int bankAccountId,
    String token,
    DateTime? expiryDate,
  ) async {
    if (await getConnection(bankAccountId) == null) {
      await manage(bankAccountId, 'create', values: {'mode': 'api'});
    }
    await manage(
      bankAccountId,
      'set_token',
      values: {'token': token, 'expiry': expiryDate?.toIso8601String()},
    );
  }

  Future<List<BankAccountModel>> getLinkableBankAccounts(int unitId) async {
    final response = await _rpc(
      'get_linkable_bank_accounts',
      params: {'p_unit_id': unitId},
    );
    return (response as List).map((e) => BankAccountModel.fromJson(e)).toList();
  }

  Future<void> reorderUnitBankAccounts(
    int unitId,
    List<int> expectedOrder,
    List<int> accountOrder,
  ) async {
    await _bankCommand('reorder', {
      'expectedOrder': expectedOrder,
      'accountOrder': accountOrder,
    }, unitId: unitId);
  }

  Future<void> linkBankAccountToUnit(
    int unitId,
    int bankAccountId,
    int? priority, {
    bool hard = false,
  }) async {
    try {
      await _bankCommand('link', {
        'accountId': bankAccountId,
        'priority': priority,
        'force': hard,
      }, unitId: unitId);
    } on PostgrestException catch (e) {
      if (e.message.contains('LINK_DEPENDENCY_ERROR')) {
        try {
          // Extract JSON part if mixed with other text or just parse message
          final msg = e.message;
          final start = msg.indexOf('{');
          final end = msg.lastIndexOf('}');
          if (start != -1 && end != -1) {
            final jsonStr = msg.substring(start, end + 1);
            final data = json.decode(jsonStr);
            if (data['code'] == 'LINK_DEPENDENCY_ERROR') {
              throw LinkDependencyException(data['conflicts']);
            }
          }
        } catch (parsingError) {
          AppLogger.error("Error parsing dependency error: $parsingError");
        }
      }
      rethrow;
    }
  }
}

class LinkDependencyException implements Exception {
  final List<dynamic> conflicts;
  LinkDependencyException(this.conflicts);
}
