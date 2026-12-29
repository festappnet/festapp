import 'dart:async';

import 'package:fstapp/components/_shared/admin_strings.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_administrator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class OrganizationAdminDirectory extends StatefulWidget {
  final int organizationId;
  final String? selectedId;
  final ValueChanged<String?> onSelectionChanged;

  const OrganizationAdminDirectory({
    super.key,
    required this.organizationId,
    required this.selectedId,
    required this.onSelectionChanged,
  });

  @override
  State<OrganizationAdminDirectory> createState() =>
      _OrganizationAdminDirectoryState();
}

class _OrganizationAdminDirectoryState
    extends State<OrganizationAdminDirectory> {
  final _auth = Supabase.instance.client.auth;
  late final StreamSubscription<AuthState> _authSubscription;
  String? _identity;
  Future<List<OrganizationAdministrator>>? _administrators;

  @override
  void initState() {
    super.initState();
    _load();
    _authSubscription = _auth.onAuthStateChange.listen((_) {
      if (_auth.currentUser?.id != _identity) setState(_load);
    });
  }

  @override
  void dispose() {
    _authSubscription.cancel();
    super.dispose();
  }

  void _load() {
    _identity = _auth.currentUser?.id;
    _administrators = _identity == null
        ? null
        : DbOrganizations.listAdministrators(widget.organizationId);
  }

  @override
  Widget build(BuildContext context) {
    if (_identity == null || _identity != _auth.currentUser?.id) {
      return const SizedBox.shrink();
    }
    return FutureBuilder(
      key: ObjectKey(_administrators),
      future: _administrators,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(AdministrationStrings.platformAdministratorsLoadError),
                TextButton(
                  onPressed: () => setState(_load),
                  child: Text(CommonStrings.retry),
                ),
              ],
            ),
          );
        }
        return _buildDirectory(snapshot.requireData);
      },
    );
  }

  Widget _buildDirectory(List<OrganizationAdministrator> administrators) {
    if (administrators.isEmpty) {
      return Center(
        child: Text(AdministrationStrings.platformAdministratorsEmpty),
      );
    }
    final selected = administrators
        .where((entry) => entry.id == widget.selectedId)
        .firstOrNull;
    final list = ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: administrators.length,
      itemBuilder: (context, index) {
        final administrator = administrators[index];
        return ListTile(
          title: Text(_displayName(administrator)),
          subtitle: administrator.isHidden
              ? Text(AdministrationStrings.platformAdministratorHidden)
              : null,
          selected: selected == administrator,
          onTap: () => widget.onSelectionChanged(administrator.id),
        );
      },
    );
    final detail = selected == null
        ? Center(
            child: Text(
              widget.selectedId == null
                  ? AdministrationStrings.platformAdministratorSelect
                  : AdministrationStrings.platformAdministratorUnavailable,
            ),
          )
        : ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text(
                _displayName(selected),
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              if (selected.name != null && selected.email != null)
                SelectableText(selected.email!),
              if (selected.isHidden)
                Text(AdministrationStrings.platformAdministratorHidden),
            ],
          );
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 740) {
              return Row(
                children: [
                  SizedBox(width: 300, child: list),
                  const VerticalDivider(width: 1),
                  Expanded(child: detail),
                ],
              );
            }
            if (widget.selectedId == null) return list;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () => widget.onSelectionChanged(null),
                    icon: const Icon(Icons.arrow_back),
                    label: Text(AdministrationStrings.platformAdministrators),
                  ),
                ),
                Expanded(child: detail),
              ],
            );
          },
        ),
      ),
    );
  }

  String _displayName(OrganizationAdministrator administrator) =>
      administrator.name ??
      administrator.email ??
      AdministrationStrings.platformAdministratorUnnamed;
}
