import 'package:festapp_core/sync.dart';
import 'package:fstapp/data_services/client_sync/client_command_replacements.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

typedef CancellationData = Map<String, dynamic>;

class CancellationApi {
  CancellationApi(this._client)
    : _transport = ClientCommandTransport.supabase(_client);

  final SupabaseClient _client;
  final ClientCommandTransport _transport;

  Future<CancellationData> _read(String rpc, CancellationData params) async =>
      CancellationData.from(await _client.rpc(rpc, params: params) as Map);

  Future<CancellationData> policy(int unit, {String? profile}) =>
      _read('get_cancellation_policy', {'p_unit': unit, 'p_profile': profile});

  Future<void> renamePolicy(int unit, String profile, String name) async {
    await _client.rpc<void>(
      'rename_cancellation_policy',
      params: {'p_unit': unit, 'p_profile': profile, 'p_name': name},
    );
  }

  Future<CancellationData> policyContext(
    int? unit,
    int occasion, {
    int? form,
  }) => _read('get_cancellation_policy_context', {
    'p_unit': unit,
    'p_occasion': occasion,
    'p_form': form,
  });

  CancellationData _backfillInput(
    int unit,
    String profile,
    int version,
    DateTime from,
  ) => {
    'p_unit': unit,
    'p_profile': profile,
    'p_version': version,
    // Preserve the selected policy-local calendar day across client time zones.
    'p_from': from.toIso8601String().split('T').first,
  };

  Future<CancellationData> previewBackfill(
    int unit,
    String profile,
    int version,
    DateTime from,
  ) => _read(
    'preview_cancellation_policy_backfill',
    _backfillInput(unit, profile, version, from),
  );

  Future<CancellationData> applyBackfill(
    int unit,
    String profile,
    int version,
    DateTime from, {
    required String evidence,
    required String confirmation,
  }) => _read('apply_cancellation_policy_backfill', {
    ..._backfillInput(unit, profile, version, from),
    'p_evidence': evidence,
    'p_confirmation': confirmation,
  });

  Future<CancellationData> previewPublication(
    int unit,
    DateTime effectiveAt,
    CancellationData rules,
  ) => _read('preview_cancellation_policy_publication', {
    'p_unit': unit,
    'p_effective_at': effectiveAt.toUtc().toIso8601String(),
    'p_rules': rules,
  });

  Future<CancellationData> publish(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    int expectedDraft = 0,
  }) => _read(
    'publish_cancellation_policy',
    _policyInput(unit, version, effectiveAt, rules, expectedDraft),
  );

  Future<CancellationData> savePolicyDraft(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    required int expectedDraft,
  }) => _read(
    'save_cancellation_policy_draft',
    _policyInput(unit, version, effectiveAt, rules, expectedDraft),
  );

  CancellationData _policyInput(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules,
    int draft,
  ) => {
    'p_unit': unit,
    'p_expected_version': version,
    'p_effective_at': effectiveAt.toUtc().toIso8601String(),
    'p_rules': rules,
    'p_expected_draft': draft,
  };

  Future<CancellationData> simulate({
    required int unit,
    required CancellationData rules,
    required DateTime startsAt,
    required DateTime effectiveAt,
    required String reason,
    required List<CancellationData> lines,
    required List<CancellationData> movements,
  }) => _read('simulate_cancellation_policy', {
    'p_unit': unit,
    'p_rules': rules,
    'p_starts_at': startsAt.toUtc().toIso8601String(),
    'p_effective_at': effectiveAt.toUtc().toIso8601String(),
    'p_reason': reason,
    'p_tickets': [1],
    'p_lines': lines,
    'p_movements': movements,
  });

  Future<CancellationData> context(int order) =>
      _read('get_cancellation_context', {'p_order': order});

  Future<CancellationData> preview(
    int order,
    CancellationData input, {
    String? caseId,
  }) => _read('preview_cancellation_settlement', {
    'p_order': order,
    'p_input': input,
    'p_case': caseId,
  });

  Future<CancellationData> previewEmail(
    int order,
    CancellationData input,
    String fingerprint, {
    String? caseId,
  }) async {
    final response = await _client.functions.invoke(
      'send-email',
      body: {
        'action': 'previewCancellation',
        'orderId': order,
        'input': input,
        'caseId': caseId,
        'fingerprint': fingerprint,
      },
    );
    final data = response.data;
    if (data is! Map ||
        (data['skipped'] != true &&
            (data['from'] is! String ||
                data['to'] is! String ||
                data['subject'] is! String ||
                data['html'] is! String ||
                (data['wrapper'] != null && data['wrapper'] is! String)))) {
      throw const FormatException('Invalid cancellation email preview');
    }
    return CancellationData.from(data);
  }

  Future<void> checkFixing(String date) async {
    await _client.functions.invoke(
      'report-exchange-rates',
      queryParameters: {'date': date},
    );
  }

  Future<CancellationData> confirm(
    int order,
    CancellationData input,
    String fingerprint,
    String command, {
    String? caseId,
  }) async {
    final result = CancellationData.from(
      await _transport.invoke('confirm_cancellation_settlement', {
        'p_order': order,
        'p_input': input,
        'p_fingerprint': fingerprint,
        'p_case': caseId,
      }, commandId: command) as Map,
    );
    if (caseId == null && result['replayed'] != true) {
      await ClientCommandResponse.from(result).applyConfirmedReplacements();
    }
    return result;
  }

  Future<int> recordContract(
    int order,
    int version,
    DateTime firstService,
    List<CancellationData> lines,
    String document,
  ) async => await _client.rpc<int>(
    'record_cancellation_contract_document',
    params: {
      'p_order': order,
      'p_expected_version': version,
      'p_starts_at': firstService.toUtc().toIso8601String(),
      'p_lines': lines,
      'p_document': document,
    },
  );

  Future<void> saveReview(
    int order,
    CancellationData input,
    String fingerprint,
  ) async {
    await _client.rpc(
      'save_cancellation_review',
      params: {
        'p_order': order,
        'p_input': input,
        'p_fingerprint': fingerprint,
      },
    );
  }

  Future<int> recordCashReceipt(
    int order,
    String command,
    String currency,
    String amount,
    DateTime receivedAt,
    String evidence,
  ) async => await _client.rpc<int>(
    'record_cancellation_external_receipt',
    params: {
      'p_order': order,
      'p_command_id': command,
      'p_currency': currency,
      'p_amount': amount,
      'p_received_at': receivedAt.toUtc().toIso8601String(),
      'p_evidence': evidence,
    },
  );

  Future<CancellationData> confirmInvoiceAccounting(
    int order,
    String caseId,
    int revision,
  ) => _read('confirm_cancellation_invoice_accounting', {
    'p_order': order,
    'p_case': caseId,
    'p_revision': revision,
  });

  Future<void> resend(
    int order,
    String caseId,
    int revision,
    String request,
  ) async {
    await _read('resend_cancellation_settlement', {
      'p_order': order,
      'p_case': caseId,
      'p_revision': revision,
      'p_request': request,
    });
  }
}
