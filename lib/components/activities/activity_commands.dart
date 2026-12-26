import 'package:fstapp/data_services/client_sync/client_command_replacements.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:festapp_core/sync.dart';
import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/data_services/client_sync/client_sync_runtime.dart';

enum ActivityWrite {
  draft('save_activity_draft_client_sync_v1'),
  discard('discard_activity_draft_client_sync_v1'),
  publish('publish_activities_client_sync_v1');

  const ActivityWrite(this.rpc);
  final String rpc;
}

class PublishActivitiesResult {
  const PublishActivitiesResult({
    required this.status,
    required this.version,
    required this.historyId,
    this.draftId,
    this.latestPublishId,
    this.draftConsumed = false,
    this.rejectionReason,
    this.rejectedShiftId,
    this.acknowledgeExpired,
  });

  final String status;
  final int version;
  final int? historyId;
  final int? draftId;
  final int? latestPublishId;
  final bool draftConsumed;
  final String? rejectionReason;
  final String? rejectedShiftId;
  final Future<void> Function()? acknowledgeExpired;
  bool get confirmed => status == 'applied' || status == 'unchanged';
  bool get conflicted => status == 'conflict';
}

abstract interface class ActivityCommands {
  Future<PublishActivitiesResult> saveDraft({
    required int occasionId,
    required int expectedVersion,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  });
  Future<PublishActivitiesResult> discardDraft({
    required int occasionId,
    required int? expectedDraftId,
  });
  Future<PublishActivitiesResult> publish({
    required int occasionId,
    required int expectedVersion,
    required List<Map<String, dynamic>> activities,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  });
}

class SupabaseActivityCommands implements ActivityCommands {
  SupabaseActivityCommands(SupabaseClient client)
    : _transport = ClientCommandTransport.supabase(client, durable: true),
      _actorId = (() => client.auth.currentUser?.id);

  SupabaseActivityCommands.withTransport(
    this._transport, {
    String? Function()? actorId,
  }) : _actorId = actorId ?? (() => null);

  final ClientCommandTransport _transport;
  final String? Function() _actorId;

  @override
  Future<PublishActivitiesResult> saveDraft({
    required int occasionId,
    required int expectedVersion,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  }) => _invoke(ActivityWrite.draft.rpc, {
    'p_occasion': occasionId,
    'p_expected_version': expectedVersion,
    'p_history_data': history,
    'p_parent_history_id': parentHistoryId,
  });
  @override
  Future<PublishActivitiesResult> discardDraft({
    required int occasionId,
    required int? expectedDraftId,
  }) => _invoke(ActivityWrite.discard.rpc, {
    'p_occasion': occasionId,
    'p_expected_draft_id': expectedDraftId,
  });

  @override
  Future<PublishActivitiesResult> publish({
    required int occasionId,
    required int expectedVersion,
    required List<Map<String, dynamic>> activities,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  }) async {
    return _invoke(ActivityWrite.publish.rpc, {
      'p_occasion': occasionId,
      'p_expected_version': expectedVersion,
      'p_activities_data': activities,
      'p_history_data': history,
      'p_parent_history_id': parentHistoryId,
    });
  }

  Future<PublishActivitiesResult> _invoke(
    String name,
    Map<String, dynamic> parameters,
  ) async {
    return _receipt(
      () => _transport.invokeIntent(
        '${_actorId()}:${parameters['p_occasion']}:$name',
        name,
        parameters,
      ),
    );
  }

  Future<ClientCommandIntent?> pending(int occasionId) async {
    if (_transport.principalBinding == null) return null;
    for (final write in ActivityWrite.values) {
      final intent = await _transport.pendingIntent(write.rpc, {
        'p_occasion': occasionId,
      });
      if (intent != null) return intent;
    }
    return null;
  }

  Future<PublishActivitiesResult> resume(ClientCommandIntent intent) =>
      _receipt(() => _transport.resume(intent), intent: intent);

  Future<PublishActivitiesResult> _receipt(
    Future<Object?> Function() send, {
    ClientCommandIntent? intent,
  }) async {
    final token = ClientSyncRuntime.mutationContextToken;
    final actor = _actorId();
    final raw = await send();
    if (intent != null &&
        raw is Map &&
        raw['status'] == 'expired' &&
        raw['code'] == 410) {
      return PublishActivitiesResult(
        status: 'expired',
        version: 0,
        historyId: null,
        acknowledgeExpired: () => _transport.acknowledgeExpired(intent, raw),
      );
    }
    final response = ClientCommandResponse.from(raw);
    final data = response.data;
    if (actor == _actorId()) {
      try {
        await response.applyConfirmedReplacements(expectedContextToken: token);
      } catch (error) {
        // A confirmed command remains confirmed when local cache activation fails.
        AppLogger.error('Could not activate activity command receipt: $error');
      }
    }
    return PublishActivitiesResult(
      status: response.status,
      version: (data['version'] as num).toInt(),
      historyId: (data['historyId'] as num?)?.toInt(),
      draftId: (data['draftId'] as num?)?.toInt(),
      latestPublishId: (data['latestPublishId'] as num?)?.toInt(),
      draftConsumed: data['draftConsumed'] == true,
      rejectionReason: data['reason'] as String?,
      rejectedShiftId: data['shiftId'] as String?,
    );
  }
}
