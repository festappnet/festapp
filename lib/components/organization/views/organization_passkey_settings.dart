import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/unit/views/unit_recovery.dart';
import 'package:fstapp/components/users/widgets/account_passkey_panel.dart';
import 'package:fstapp/components/users/widgets/manager_passkey_policy.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

String _text(String key) => 'OrganizationPasskeys.$key'.tr();

class OrganizationPasskeySettings extends StatefulWidget {
  const OrganizationPasskeySettings({
    required this.organizationId,
    required this.organizationTitle,
    super.key,
  });

  final int organizationId;
  final String organizationTitle;

  @override
  State<OrganizationPasskeySettings> createState() =>
      _OrganizationPasskeySettingsState();
}

class _OrganizationPasskeySettingsState
    extends State<OrganizationPasskeySettings> {
  final _client = Supabase.instance.client;
  final _search = TextEditingController();
  StreamSubscription<AuthState>? _authChanges;
  String? _actor;
  List<Map<String, dynamic>> _accounts = [];
  Timer? _debounce;
  int _revision = 0;
  bool? _enabled;
  bool? _managerPolicy;
  String? _managerPolicyRole;
  bool _visible = false;
  bool _loading = false;
  bool _failed = false;
  String? _nextCursor;

  bool _isCurrent(String? actor, int organization) =>
      mounted &&
      actor != null &&
      actor == _client.auth.currentUser?.id &&
      organization == widget.organizationId &&
      organization == AppConfig.organization &&
      RightsService.hasCapability(
        AuthorizationCapabilities.organizationSettingsWrite,
      );

  @override
  void initState() {
    super.initState();
    _actor = _client.auth.currentUser?.id;
    _authChanges = _client.auth.onAuthStateChange.listen((_) {
      final actor = _client.auth.currentUser?.id;
      if (!mounted || actor == _actor) return;
      _actor = actor;
      _debounce?.cancel();
      _revision++;
      setState(() {
        _enabled = null;
        _managerPolicy = null;
        _visible = false;
        _accounts = [];
        _nextCursor = null;
        _loading = false;
        _failed = false;
      });
      _load();
    });
    _load();
  }

  @override
  void dispose() {
    _authChanges?.cancel();
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _searchChanged(String _) {
    _debounce?.cancel();
    _revision++;
    setState(() {
      _accounts = [];
      _nextCursor = null;
      _loading = true;
      _failed = false;
    });
    _debounce = Timer(const Duration(milliseconds: 250), _load);
  }

  Future<void> _load({bool append = false}) async {
    final revision = ++_revision;
    final actor = _client.auth.currentUser?.id;
    final organization = widget.organizationId;
    if (!_isCurrent(actor, organization)) return;
    setState(() {
      _loading = true;
      _failed = false;
      if (!append) {
        _accounts = [];
        _nextCursor = null;
      }
    });
    try {
      final result = await _client.rpc<Map<String, dynamic>>(
        'get_organization_passkeys_v1',
        params: {
          'p_organization': organization,
          'p_query': _search.text.trim(),
          if (append) 'p_after': _nextCursor,
        },
      );
      if (revision != _revision || !_isCurrent(actor, organization)) return;
      final rows = (result['accounts'] as List).cast<Map<String, dynamic>>();
      setState(() {
        _enabled = result['enabled'] == true;
        _managerPolicy = result['managerPolicy'] as bool?;
        _managerPolicyRole = _managerPolicy == true
            ? (result['managerPolicyRole'] as String? ?? 'manager')
            : null;
        _visible = result['visible'] != false;
        _accounts = [..._accounts, ...rows];
        _nextCursor = result['nextCursor'] as String?;
      });
    } catch (_) {
      if (mounted && revision == _revision) {
        setState(() {
          _failed = true;
          _managerPolicy = null;
          _visible = true;
          _accounts = [];
          _nextCursor = null;
        });
      }
    } finally {
      if (mounted && revision == _revision) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _openManagerPolicy() async {
    final actor = _client.auth.currentUser?.id;
    final organization = widget.organizationId;
    if (!_isCurrent(actor, organization)) return;
    await showManagerPasskeyPolicy(
      context,
      organization: organization,
      scopeLabel: widget.organizationTitle,
      accessLevel: _managerPolicyRole,
    );
    if (_isCurrent(actor, organization)) await _load();
  }

  Future<void> _open(Map<String, dynamic> account) async {
    final actor = _client.auth.currentUser?.id;
    final organization = widget.organizationId;
    if (!_isCurrent(actor, organization)) return;
    final String? name = account['name'];
    final String email = account['email'] ?? '';
    final identity = name == null ? email : '$name · $email';
    final userId = account['id'] as String;
    final assign = account['required'] != true;
    final recovery = UnitRecovery.organization(organization, actor, {
      ...account,
      'user_id': userId,
    });
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AccountPasskeyPanel(
        alignment: Alignment.center,
        scopeLabel: widget.organizationTitle,
        organizationScope: true,
        requiredElsewhere: account['requiredByPolicy'] == true,
        identity: identity,
        assign: assign,
        recovery: (context) => recovery.panel(context, identity, () {}),
        change: (preview, reason) async {
          if (!_isCurrent(actor, organization)) {
            throw StateError('Account changed');
          }
          final assurance = await _client.rpc<String>(
            'get_account_assurance_v1',
            params: {
              'p_organization': organization,
              'p_account_security': true,
            },
          );
          if (!_isCurrent(actor, organization)) {
            throw StateError('Account changed');
          }
          if (assurance != 'allowed') {
            return assurance == 'mfa_required' ? 'proof_required' : assurance;
          }
          final result = await _client.rpc<List<dynamic>>(
            'manage_account_passkey_assignment_v1',
            params: {
              'p_organization': organization,
              'p_users': [userId],
              'p_assign': assign,
              'p_reason': reason,
              'p_preview': preview,
            },
          );
          if (!_isCurrent(actor, organization)) {
            throw StateError('Account changed');
          }
          final outcome = (result.single as Map)['outcome'];
          return switch (outcome) {
            'would_assign' || 'would_remove' => 'preview',
            'assigned' || 'removed' => 'saved',
            'already_assigned' || 'not_assigned' => 'unchanged',
            _ => outcome as String,
          };
        },
      ),
    );
    if (_isCurrent(actor, organization)) await _load();
  }

  @override
  Widget build(BuildContext context) => !_visible
      ? const SizedBox.shrink()
      : Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Text(
              _text('title'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (_enabled == false) Text(_text('disabled')),
            if (_enabled == true) ...[
              if (_managerPolicy != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: OutlinedButton.icon(
                    onPressed: _loading ? null : _openManagerPolicy,
                    icon: const Icon(Icons.vpn_key),
                    label: Text(managerPasskeyPolicyLabel()),
                  ),
                ),
              Text(_text('description')),
              TextField(
                controller: _search,
                onChanged: _searchChanged,
                maxLength: 200,
                decoration: InputDecoration(
                  labelText: _text('search'),
                  prefixIcon: const Icon(Icons.search),
                  counterText: '',
                ),
              ),
            ],
            if (_loading) const LinearProgressIndicator(),
            if (_failed)
              Row(
                children: [
                  Expanded(child: Text(_text('loadFailed'))),
                  TextButton(
                    onPressed: () => _load(),
                    child: Text(CommonStrings.retry),
                  ),
                ],
              ),
            if (_enabled == true && !_loading && !_failed && _accounts.isEmpty)
              Text(_text(_search.text.trim().isEmpty ? 'empty' : 'noMatch')),
            for (final account in _accounts)
              ListTile(
                title: Text(account['name'] ?? account['email'] ?? ''),
                subtitle: Text(
                  [
                    if (account['name'] != null) account['email'] ?? '',
                    if (account['required'] == true ||
                        account['requiredByPolicy'] != true)
                      _text(
                        account['required'] == true ? 'required' : 'optional',
                      ),
                    if (account['requiredByPolicy'] == true)
                      'UnitPasskey.requiredByOrganization'.tr(),
                    if (account['granted'] == true) _text('reviewer'),
                    if (account['can_review'] == true)
                      'UnitPasskey.${account['approved_at'] == null ? 'pending' : 'approved'}'
                          .tr(),
                  ].join(' · '),
                ),
                leading: Icon(
                  (account['required'] == true ||
                          account['requiredByPolicy'] == true)
                      ? Icons.vpn_key
                      : Icons.vpn_key_outlined,
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _loading ? null : () => _open(account),
              ),
            if (_nextCursor != null && !_loading)
              OutlinedButton(
                onPressed: () => _load(append: true),
                child: Text(_text('more')),
              ),
          ],
        );
}
