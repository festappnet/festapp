import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/data_services/client_sync/client_command_replacements.dart';
import 'package:festapp_core/forms.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:festapp_core/sync.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

class WaitlistCommandException implements Exception {
  WaitlistCommandException(this.data);
  final Map<String, dynamic> data;
  @override
  String toString() =>
      data['errorCode']?.toString() ?? 'WAITLIST_COMMAND_FAILED';
}

/// The buyer may substitute another waiting person from the same registration.
Iterable<int> selectableWaitlistOfferTickets(Map<String, dynamic> bundle) {
  final assigned = {
    for (final slot in bundle['slots'] as List)
      if (slot['outcome'] == 'pending') slot['ticketId'],
  };
  return [
    for (final person in bundle['tickets'] as List)
      if (!const [
            'admitted',
            'withdrawn',
            'cancelled',
          ].contains(person['lifecycle']) &&
          (person['lifecycle'] != 'offered' || assigned.contains(person['id'])))
        person['id'] as int,
  ];
}

/// In-memory command identities: capability data must never be persisted.
class WaitlistCommands {
  WaitlistCommands([SupabaseClient? client])
    : client = client ?? Supabase.instance.client;
  final SupabaseClient client;
  final String _clientId = const Uuid().v4();
  final Map<String, String> _pending = {};

  Future<Map<String, dynamic>> read({
    String? token,
    String? offerId,
    int? orderId,
  }) async {
    final result = Map<String, dynamic>.from(
      await client.rpc(
        'get_waitlist_offer_form',
        params: {
          'p_token': token,
          'p_offer_id': offerId,
          'p_order_id': orderId,
          'p_client_capabilities': [
            'form_pages_v1',
            'product_buyer_fields_v1',
            'contribution_v1',
            'contribution_settings_v1',
            'contribution_currency_settings_v1',
          ],
        },
      ),
    );
    if (result['code'] != 200) throw WaitlistCommandException(result);
    return result;
  }

  Future<CustomerOrderOverview> overview(CustomerOrderScope scope) async =>
      CustomerOrderOverview(
        Map<String, dynamic>.from(
          await client.rpc(
            'get_customer_order_overview',
            params: {
              'input_data': {
                'token': scope.token,
                'order_id': scope.orderId,
                'client_capabilities': [
                  'cash_reservations',
                  'no_payment_deadline',
                ],
              },
            },
          ),
        ),
      );

  Future<String> adminOverviewUrl(int orderId) async {
    final response = await client.functions.invoke(
      'customer-order-access',
      body: {'admin': true, 'orderId': orderId, 'commandId': const Uuid().v4()},
    );
    if (response.data?['code'] != 200 || response.data?['url'] is! String) {
      throw StateError('INVALID_CAPABILITY');
    }
    return response.data['url'] as String;
  }

  Future<CustomerOrderScope> overviewAccess({
    String? token,
    String? offerId,
    int? orderId,
  }) async {
    final response = await client.functions.invoke(
      'customer-order-access',
      body: {
        'token': token,
        'offerId': offerId,
        'orderId': orderId,
        'commandId': const Uuid().v4(),
      },
    );
    if (response.data?['code'] != 200) throw StateError('INVALID_CAPABILITY');
    final scope = CustomerOrderScope.fromUri(Uri.parse(response.data['url']));
    if (scope == null) throw StateError('INVALID_CAPABILITY');
    return scope;
  }

  Future<Map<String, dynamic>> preview(int formId) async =>
      Map<String, dynamic>.from(
        await client.rpc(
          'get_waitlist_offer_email_preview',
          params: {'p_form_id': formId},
        ),
      );
  Future<Map<String, dynamic>> proposal(int formId) async =>
      Map<String, dynamic>.from(
        await client.rpc(
          'get_waitlist_offer_proposal',
          params: {'p_form_id': formId},
        ),
      );
  Future<Map<String, dynamic>> detail(int orderId) async =>
      Map<String, dynamic>.from(
        await client.rpc(
          'get_waitlist_order_detail',
          params: {'p_order_id': orderId},
        ),
      );

  Future<Map<String, dynamic>> command(
    String operation,
    Map<String, dynamic> payload,
  ) => _invoke('waitlist-commands', {
    'operation': operation,
    'payload': payload,
  });
  Future<Map<String, dynamic>> accept({
    required String offerId,
    String? token,
    required List<int> ticketIds,
    required Map<String, dynamic> orderDetails,
    bool reusePendingOnly = false,
  }) => _invoke('send-ticket-order', {
    'waitlistAcceptance': {
      'offerId': offerId,
      if (token != null) 'token': token,
      'ticketIds': ticketIds,
    },
    'orderDetails': orderDetails,
  }, reusePendingOnly: reusePendingOnly);
  Future<Map<String, dynamic>> _invoke(
    String endpoint,
    Map<String, dynamic> body, {
    bool reusePendingOnly = false,
  }) async {
    final snapshot = jsonDecode(jsonEncode(body)) as Map<String, dynamic>;
    String principal() => client.auth.currentUser?.id ?? 'anonymous';
    final identity =
        '${principal()}:$endpoint:${ClientCommandIdentity.fingerprint(snapshot)}';
    if (reusePendingOnly && !_pending.containsKey(identity))
      throw WaitlistCommandException({
        'code': 409,
        'errorCode': 'ORDER_RECOVERY_REQUIRED',
      });
    final commandId = _pending.putIfAbsent(identity, () => const Uuid().v4());
    final transport = ClientCommandTransport((_, parameters) async {
      final request = Map<String, dynamic>.from(parameters);
      final id = request.remove('p_command_id');
      try {
        final response = await client.functions.invoke(
          endpoint,
          body: {...request, 'commandId': id, 'clientId': _clientId},
        );
        return response.data;
      } on FunctionsFetchException catch (error) {
        // Normalize SDK-wrapped network failures for the shared retry policy.
        final cause = error.details;
        if (cause is TimeoutException || cause is http.ClientException) {
          throw cause;
        }
        rethrow;
      }
    }, principalProvider: principal);
    final ClientCommandResponse response;
    try {
      final raw = await transport.invoke(
        endpoint,
        snapshot,
        commandId: commandId,
      );
      response = ClientCommandResponse.from(raw);
    } catch (_) {
      throw WaitlistCommandException({
        'errorCode': 'WAITLIST_RESULT_UNCERTAIN',
        'commandId': commandId,
      });
    }
    if (response.code == 200 ||
        (response.code >= 400 &&
            response.code < 500 &&
            response.code != 408 &&
            response.code != 429) ||
        (response.code == 429 &&
            response.status == 'rejected' &&
            response.data['errorCode'] == 'ABUSE_LIMIT_EXCEEDED')) {
      _pending.remove(identity);
    }
    if (response.code != 200)
      throw WaitlistCommandException({
        ...response.data,
        'code': response.code,
        'commandId': response.mutation['commandId'],
      });
    await applyClientCommandReplacements(response);
    return response.data;
  }
}
