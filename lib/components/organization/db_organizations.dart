import 'package:fstapp/components/organization/organization_administrator.dart';
import 'package:fstapp/components/organization/organization_gmail_merge_group.dart';
import 'package:fstapp/components/organization/organization_model.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class DbOrganizations {
  static final _supabase = Supabase.instance.client;

  static Future<bool> hasWebmailMailbox(int organizationId, {String? mobilePlatform}) async {
    final result = await _supabase.rpc<Map<String, dynamic>>(
      'webmail',
      params: {'p_action': 'context'},
    );
    final platformAllowed = switch (mobilePlatform) {
      'ios' => 'mobileIos',
      'android' => 'mobileAndroid',
      _ => null,
    };
    if (mobilePlatform != null && platformAllowed == null) return false;
    return (result['organizations'] as List).whereType<Map>().any(
          (row) => row['id'] == organizationId &&
              row['enabled'] == true &&
              (platformAllowed == null || row[platformAllowed] == true),
        ) &&
        (result['mailboxes'] as List).whereType<Map>().any(
          (row) => row['organization'] == organizationId,
        );
  }

  static Future<Map<String, dynamic>> webmailSettings(int organizationId) =>
      _supabase.rpc<Map<String, dynamic>>('webmail', params: {
        'p_action': 'admin',
        'p_data': {'organization': organizationId, 'classificationSettings': true},
      });

  static Future<void> setWebmailSettings(
    int organizationId, {
    bool? enabled,
    bool? spamEnabled,
    int? budgetCents,
  }) async {
    await _supabase.rpc('webmail', params: {
      'p_action': 'configure',
      'p_data': {
        'organization': organizationId,
        'enabled': ?enabled,
        'spamEnabled': ?spamEnabled,
        'spamBudgetCents': ?budgetCents,
      },
    });
  }

  static Future<OrganizationGmailMergeGroup?> findGmailMergeGroup(
    int organizationId,
    String email,
  ) async {
    final row = await _supabase.rpc(
      'find_organization_gmail_accounts_v1',
      params: {'p_organization': organizationId, 'p_email': email},
    ).maybeSingle();
    return row == null ? null : OrganizationGmailMergeGroup.fromJson(row);
  }

  static Future<void> mergeGmailAccounts(
    int organizationId,
    OrganizationGmailMergeGroup group,
  ) async {
    await _supabase.rpc<void>('merge_organization_gmail_accounts_v1', params: {
      'p_organization': organizationId,
      'p_retained_user': group.retainedUser,
      'p_retired_users': group.retiredUsers,
    });
  }

  static Future<List<PlatformModel>> getAvailablePlatforms(
      {required int organizationId}) async {
    try {
      final response = await _supabase.rpc(
        'get_available_platforms',
        params: {
          'organization_id': organizationId,
        },
      );

      if (response == null || response is! List) {
        return [];
      }

      final List<dynamic> data = response;

      final platforms = data
          .whereType<Map<String, dynamic>>()
          .map((item) => PlatformModel.fromJson(item))
          .toList();

      return platforms;
    } catch (e) {
      AppLogger.error("Failed to fetch available platforms: $e");
      throw Exception("Failed to fetch available platforms: $e");
    }
  }

  static Future<List<OrganizationAdministrator>> listAdministrators(
    int organizationId,
  ) async {
    final rows = await _supabase.rpc<List<dynamic>>(
      'list_organization_admins',
      params: {'p_organization': organizationId},
    );
    return rows
        .map(
          (row) =>
              OrganizationAdministrator.fromJson(row as Map<String, dynamic>),
        )
        .toList();
  }

  static Future<OrganizationModel?> getOrganizationAdmin(int id) async {
    try {
      final response = await _supabase.rpc('get_organization_admin',
          params: {'organization_id': id}).maybeSingle();

      if (response == null) return null;

      // Merge 'title' into 'data' as getOrganizationAdmin returns a Model not raw JSON.

      Map<String, dynamic> data =
          Map<String, dynamic>.from(response['data'] ?? {});
      data['title'] = response['title'];
      data['PHONE_PREFIXES'] = response['phone_prefixes']; // Add phone_prefixes column to data for parsing

      return OrganizationModel.fromJson(data);
    } catch (e) {
      AppLogger.error("Failed to fetch admin organization: $e");
      return null;
    }
  }

  static Future<void> updateOrganization(
      int id, OrganizationModel organization) async {
    try {
      // Fetch existing data first to merge (using admin RPC)
      final existingModel = await getOrganizationAdmin(id);
      if (existingModel == null) throw Exception("Organization not found");



      final jsonData = organization.toJson();
      jsonData.remove('PHONE_PREFIXES'); // Store only in column, not in data jsonb

      await _supabase.rpc('update_organization_admin', params: {
        'organization_id': id,
        'title':
            organization.title, // Pass title if changed, or null? Model has it.
        'phone_prefixes': organization.phonePrefixes,
        'data': jsonData, // This only contains changed/non-empty fields.
      }).maybeSingle(); // Now that it returns rows, strictly consume it (expect 1 or 0)
    } catch (e) {
      AppLogger.error("Failed to update organization: $e");
      throw Exception("Failed to update organization: $e");
    }
  }
}
