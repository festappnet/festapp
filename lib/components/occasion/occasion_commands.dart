import 'package:fstapp/data_services/client_sync/client_command_replacements.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:festapp_core/sync.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

abstract interface class OccasionCommands {
  Future<OccasionModel> create(OccasionModel occasion);
  Future<OccasionModel> saveSettings(
    OccasionModel occasion,
    List<Map<String, dynamic>> featureChanges,
  );
  Future<OccasionModel> saveFeature(
    int occasionId,
    int expectedVersion,
    Map<String, dynamic> change,
  );
  Future<OccasionModel> saveTicketLayout(
    int occasionId,
    int expectedVersion,
    Map<String, dynamic> change, {
    String? commandId,
  });
  Future<int> duplicate(
    int occasionId, {
    int? targetUnitId,
    String locale = 'en',
    String? commandId,
  });
  Future<void> delete(int occasionId);
  Future<Map<String, dynamic>> deleteService(
    int occasionId,
    String type,
    String code,
    bool force,
  );
  Future<Map<String, dynamic>> createService(
    int occasionId,
    String type,
    String code,
    String title,
    int? reference,
  );
  Future<Map<String, dynamic>> updateService(
    int occasionId,
    String type,
    String code,
    String title,
    int? reference,
  );
  Future<Map<String, dynamic>> updateGameSettings(
    int occasionId,
    DateTime? start,
    DateTime? end, {
    required int expectedVersion,
  });
}

class SupabaseOccasionCommands implements OccasionCommands {
  SupabaseOccasionCommands(SupabaseClient client)
    : _transport = ClientCommandTransport.supabase(client),
      _lifecycleTransport = ClientCommandTransport.supabase(
        client,
        durable: true,
      );

  SupabaseOccasionCommands.withTransport(this._transport)
    : _lifecycleTransport = _transport;

  final ClientCommandTransport _transport;
  final ClientCommandTransport _lifecycleTransport;

  @override
  Future<OccasionModel> create(OccasionModel occasion) async {
    if (occasion.id != null) {
      throw ArgumentError('The create command requires an unsaved occasion');
    }
    final response = ClientCommandResponse.from(
      await _transport.invoke('create_occasion_client_sync_v1', {
        'p_config': occasion.toSaveJson(),
      }),
    );
    if (response.code != 200 || response.data['occasion'] is! Map) {
      throw StateError('Occasion creation was rejected');
    }
    return OccasionModel.fromJson(
      (response.data['occasion'] as Map).cast<String, dynamic>(),
    );
  }

  @override
  Future<OccasionModel> saveSettings(
    OccasionModel occasion,
    List<Map<String, dynamic>> featureChanges,
  ) async {
    final id = occasion.id;
    if (id == null) {
      throw ArgumentError(
        'The v1 occasion command updates an existing occasion',
      );
    }
    return _saveConfig(
      id,
      occasion.aggregateVersion,
      occasion.toSettingsSaveJson(featureChanges),
    );
  }

  @override
  Future<OccasionModel> saveFeature(
    int occasionId,
    int expectedVersion,
    Map<String, dynamic> change,
  ) => _saveConfig(occasionId, expectedVersion, {
    'id': occasionId,
    'feature_changes': [change],
  });

  Future<OccasionModel> _saveConfig(
    int id,
    int expectedVersion,
    Map<String, dynamic> config,
  ) async {
    final response = ClientCommandResponse.from(
      await _transport.invoke('save_occasion_client_sync_v1', {
        'p_occasion': id,
        'p_expected_version': expectedVersion,
        'p_config': config,
      }),
    );
    if (response.status == 'conflict') {
      throw StateError('Occasion was changed by another editor');
    }
    if (response.status == 'rejected') {
      throw StateError('Occasion save was rejected');
    }
    await applyClientCommandReplacements(response);
    return OccasionModel.fromJson(
      (response.data['occasion'] as Map).cast<String, dynamic>(),
    );
  }

  @override
  Future<OccasionModel> saveTicketLayout(
    int occasionId,
    int expectedVersion,
    Map<String, dynamic> change, {
    String? commandId,
  }) async {
    final response = ClientCommandResponse.from(
      await _transport.invoke('save_occasion_client_sync_v1', {
        'p_occasion': occasionId,
        'p_expected_version': expectedVersion,
        'p_config': {'id': occasionId, 'ticket_layout_change': change},
        'p_command_id': ?commandId,
      }),
    );
    if (response.code != 200) {
      throw StateError('Ticket layout save was rejected');
    }
    await applyClientCommandReplacements(response);
    return OccasionModel.fromJson(
      (response.data['occasion'] as Map).cast<String, dynamic>(),
    );
  }

  @override
  Future<int> duplicate(
    int occasionId, {
    int? targetUnitId,
    String locale = 'en',
    String? commandId,
  }) async {
    final response = ClientCommandResponse.from(
      await _lifecycleTransport.invoke('start_occasion_lifecycle', {
        'p_unit': null,
        'p_organization': null,
        'p_action': 'copy',
        'p_occasion': occasionId,
        'p_target_unit': targetUnitId,
        'p_locale': locale,
      }, commandId: commandId),
    );
    if (response.code != 200 || response.data['occasionId'] is! num) {
      throw StateError('Occasion duplication was rejected');
    }
    return (response.data['occasionId'] as num).toInt();
  }

  @override
  Future<void> delete(int occasionId) async {
    final response = ClientCommandResponse.from(
      await _lifecycleTransport.invoke('start_occasion_lifecycle', {
        'p_unit': null,
        'p_organization': null,
        'p_action': 'delete',
        'p_occasion': occasionId,
      }),
    );
    if (response.code != 200) {
      throw StateError('Occasion deletion was rejected');
    }
  }

  @override
  Future<Map<String, dynamic>> deleteService(
    int occasionId,
    String type,
    String code,
    bool force,
  ) async {
    final response = ClientCommandResponse.from(
      await _transport.invoke('delete_service_item_client_sync_v1', {
        'p_occasion': occasionId,
        'p_type': type,
        'p_code': code,
        'p_force': force,
      }),
    );
    await applyClientCommandReplacements(response);
    return {'code': response.code, ...response.data};
  }

  @override
  Future<Map<String, dynamic>> createService(
    int occasionId,
    String type,
    String code,
    String title,
    int? reference,
  ) => _configurationCommand('create_service_item_client_sync_v1', {
    'p_occasion': occasionId,
    'p_type': type,
    'p_code': code,
    'p_title': title,
    'p_reference': reference,
  });

  @override
  Future<Map<String, dynamic>> updateService(
    int occasionId,
    String type,
    String code,
    String title,
    int? reference,
  ) => _configurationCommand('update_service_item_client_sync_v1', {
    'p_occasion': occasionId,
    'p_type': type,
    'p_code': code,
    'p_title': title,
    'p_reference': reference,
  });

  @override
  Future<Map<String, dynamic>> updateGameSettings(
    int occasionId,
    DateTime? start,
    DateTime? end, {
    required int expectedVersion,
  }) => _configurationCommand('game_update_settings_client_sync_v1', {
    'p_occasion': occasionId,
    'p_start': start?.toIso8601String(),
    'p_end': end?.toUtc().toIso8601String(),
    'p_expected_version': expectedVersion,
  });

  Future<Map<String, dynamic>> _configurationCommand(
    String functionName,
    Map<String, dynamic> parameters,
  ) async {
    final response = ClientCommandResponse.from(
      await _transport.invoke(functionName, parameters),
    );
    await applyClientCommandReplacements(response);
    return {'code': response.code, ...response.data};
  }
}
