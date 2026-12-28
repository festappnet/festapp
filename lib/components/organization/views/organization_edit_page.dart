import '../../payments/payment_policy_settings.dart';

import 'package:fstapp/components/forms/form_strings.dart';

import '../../unit/verification/verification_queue.dart';
import '../../unit/verification/verification_strings.dart';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:fstapp/app_config.dart';

import 'organization_webmail_settings.dart';
import 'organization_passkey_settings.dart';

import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/services/launch_url_service.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/components/organization/organization_admin_guard.dart';

import 'organization_gmail_merge_dialog.dart';

import 'package:fstapp/components/forms/logic/phone_country_codes.dart';
import 'package:fstapp/components/dialogs/responsive_search_dialog.dart';

import 'package:fstapp/components/_shared/app_panel_helper.dart';
import 'package:fstapp/components/_shared/admin_strings.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/app_router.gr.dart';

import 'organization_admin_directory.dart';

@RoutePage()
class OrganizationEditPage extends StatelessWidget {
  static const String ROUTE = "organizationEdit";

  final int id;

  const OrganizationEditPage({super.key, @PathParam('id') required this.id});

  @override
  Widget build(BuildContext context) => OrganizationAdminGuard(
    targetOrganizationId: id,
    onSignIn: () {
      final router = context.router.root;
      router.replace(LoginRoute(redirect: router.urlState.uri.toString()));
    },
    builder: (context, orgId) => Scaffold(
      appBar: AppPanelHelper.buildAdaptiveAdminAppBar(context),
      body: OrganizationAdminSections(
        key: ValueKey(orgId),
        settings: _OrganizationSettings(organizationId: orgId),
        directoryBuilder: (selectedId, onSelectionChanged) =>
            OrganizationAdminDirectory(
              organizationId: orgId,
              selectedId: selectedId,
              onSelectionChanged: onSelectionChanged,
            ),
      ),
    ),
  );
}

class OrganizationAdminSections extends StatefulWidget {
  final Widget settings;
  final Widget Function(String?, ValueChanged<String?>) directoryBuilder;

  const OrganizationAdminSections({
    super.key,
    required this.settings,
    required this.directoryBuilder,
  });

  @override
  State<OrganizationAdminSections> createState() =>
      _OrganizationAdminSectionsState();
}

class _OrganizationAdminSectionsState extends State<OrganizationAdminSections> {
  bool _settingsOpened = false;

  void _open({required bool directory, String? administrator}) {
    final router = context.router.root;
    final uri = router.urlState.uri;
    final query = Map<String, dynamic>.of(uri.queryParametersAll)
      ..remove('tab')
      ..remove('administrator');
    if (directory) query['tab'] = 'administrators';
    if (administrator != null) query['administrator'] = administrator;
    final target = uri.replace(
      query: query.isEmpty ? '' : Uri(queryParameters: query).query,
    );
    if (target != uri)
      router.navigatePath(target.toString(), includePrefixMatches: false);
  }

  @override
  Widget build(BuildContext context) {
    final router = context.router.root;
    return ListenableBuilder(
      listenable: router.navigationHistory,
      builder: (context, _) =>
          _buildSections(router.urlState.uri.queryParameters),
    );
  }

  Widget _buildSections(Map<String, String> query) {
    final directory = query['tab'] == 'administrators';
    if (!directory) _settingsOpened = true;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: false, label: Text(CommonStrings.settings)),
              ButtonSegment(
                value: true,
                label: Text(AdministrationStrings.platformAdministrators),
              ),
            ],
            selected: {directory},
            onSelectionChanged: (selection) =>
                _open(directory: selection.single),
          ),
        ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_settingsOpened)
                Offstage(
                  offstage: directory,
                  child: TickerMode(
                    enabled: !directory,
                    child: ExcludeFocus(
                      excluding: directory,
                      child: widget.settings,
                    ),
                  ),
                ),
              if (directory)
                widget.directoryBuilder(
                  query['administrator'],
                  (id) => _open(directory: true, administrator: id),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _OrganizationSettings extends StatefulWidget {
  final int organizationId;

  const _OrganizationSettings({required this.organizationId});

  @override
  State<_OrganizationSettings> createState() => _OrganizationSettingsState();
}

class _OrganizationSettingsState extends State<_OrganizationSettings> {
  final _formKey = GlobalKey<FormState>();
  bool _isLoading = true;
  bool _isSaving = false;
  OrganizationModel? _organization;
  int? _orgId;

  // Controllers
  final _titleController = TextEditingController();
  final _appNameController = TextEditingController();
  final _defaultUrlController = TextEditingController();
  final _defaultLanguageController = TextEditingController();
  final _defaultUnitController = TextEditingController();
  final _representativeOccasionController = TextEditingController();
  final _oneSignalAppIdController = TextEditingController();
  final _phonePrefixesController = TextEditingController();

  // Flags
  bool _isRegistrationEnabled = false;
  bool _isGoogleLoginEnabled = false;
  bool _formMeasurementEnabled = false;
  bool _isUnitCreationEnabled = false;
  bool _isAppSupported = false;

  // Platforms
  List<PlatformModel> _platforms = [];

  @override
  void initState() {
    super.initState();
    _loadData(widget.organizationId);
  }

  @override
  void dispose() {
    _titleController.dispose();
    _appNameController.dispose();
    _defaultUrlController.dispose();
    _defaultLanguageController.dispose();
    _defaultUnitController.dispose();
    _representativeOccasionController.dispose();
    _oneSignalAppIdController.dispose();
    _phonePrefixesController.dispose();
    super.dispose();
  }

  Future<void> _loadData(int orgId) async {
    _orgId = orgId;
    try {
      final org = await DbOrganizations.getOrganizationAdmin(orgId);
      if (mounted && org != null) {
        _organization = org;
        _titleController.text = org.title ?? '';
        _appNameController.text = org.appName ?? '';
        _defaultUrlController.text = org.defaultUrl ?? '';
        _defaultLanguageController.text = org.defaultLanguage ?? '';
        _defaultUnitController.text = org.defaultUnit?.toString() ?? '';
        _representativeOccasionController.text =
            org.representativeOccasion?.toString() ?? '';
        _oneSignalAppIdController.text = org.oneSignalAppId ?? '';
        _phonePrefixesController.text = org.phonePrefixes?.join(', ') ?? '';

        _isRegistrationEnabled = org.isRegistrationEnabled ?? false;
        _isGoogleLoginEnabled = org.isGoogleLoginEnabled ?? false;
        _formMeasurementEnabled = org.formMeasurementEnabled == true;
        _isUnitCreationEnabled = org.isUnitCreationEnabled ?? false;
        _isAppSupported = org.isAppSupported ?? false;

        _platforms = org.platforms?.toList() ?? [];
      }
    } catch (e) {
      if (mounted) {
        ToastHelper.Show(
          context,
          "Failed to load organization data.",
          severity: ToastSeverity.NotOk,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    if (_orgId == null) return;

    setState(() {
      _isSaving = true;
    });

    try {
      final updatedOrg = OrganizationModel(
        title: _titleController.text,
        appName: _appNameController.text,
        defaultUrl: _defaultUrlController.text,
        defaultLanguage: _defaultLanguageController.text,
        oneSignalAppId: _oneSignalAppIdController.text,
        defaultUnit: int.tryParse(_defaultUnitController.text),
        representativeOccasion: int.tryParse(
          _representativeOccasionController.text,
        ),
        isRegistrationEnabled: _isRegistrationEnabled,
        isGoogleLoginEnabled: _isGoogleLoginEnabled,
        formMeasurementEnabled: _formMeasurementEnabled,
        isUnitCreationEnabled: _isUnitCreationEnabled,
        isAppSupported: _isAppSupported,
        platforms: _platforms,
        phonePrefixes: _phonePrefixesController.text
            .split(',')
            .where((s) => s.trim().isNotEmpty)
            .map((s) => s.trim())
            .toList(),
      );

      await DbOrganizations.updateOrganization(_orgId!, updatedOrg);
      if (mounted) {
        ToastHelper.Show(context, "Organization saved.");
      }

      // Update local state manually to reflect changes immediately
      RightsService.updateOrganizationLocally(updatedOrg);
    } catch (e) {
      if (mounted) {
        ToastHelper.Show(
          context,
          "Error saving: $e",
          severity: ToastSeverity.NotOk,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSaving = false;
        });
      }
    }
  }

  Future<void> _mergeGmailAccounts(int organizationId) async {
    final merged = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) =>
          OrganizationGmailMergeDialog(organizationId: organizationId),
    );
    if (mounted && merged == true) {
      ToastHelper.Show(context, OrganizationGmailMergeDialog.success);
    }
  }

  Widget _analyticsReport({
    required String label,
    required String siteTags,
    String? host,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 4, right: 16),
            child: Icon(Icons.bar_chart_outlined),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${AdministrationStrings.webAnalytics} - $label',
                  style: Theme.of(context).textTheme.titleMedium,
                  softWrap: true,
                  overflow: TextOverflow.visible,
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final report in [
                      (
                        slug: 'visits',
                        label: AdministrationStrings.analyticsVisits,
                      ),
                      (
                        slug: 'page-views',
                        label: AdministrationStrings.analyticsPages,
                      ),
                    ])
                      TextButton.icon(
                        icon: const Icon(Icons.open_in_new, size: 16),
                        label: Text(
                          report.label,
                          softWrap: true,
                          overflow: TextOverflow.visible,
                        ),
                        onPressed: () => LaunchUrlService.openExternalUrl(
                          Uri.https(
                            'dash.cloudflare.com',
                            '/84b32318ac235bf6738bdf1c8caa0795/web-analytics/overview/${report.slug}',
                            {
                              'siteTag~in': siteTags,
                              if (host != null) 'host': host,
                              'excludeBots': 'Yes',
                            },
                          ).toString(),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final orgId = widget.organizationId;
    return _isLoading
        ? const Center(child: CircularProgressIndicator())
        : Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: StylesConfig.formMaxWidth,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Form(
                  key: _formKey,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (orgId == 3 || orgId == 25)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Text(
                            AdministrationStrings.analyticsCoverage,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      if (orgId == 3) ...[
                        _analyticsReport(
                          label: 'plesy.vstupenky.online',
                          siteTags: '697415ebf6954b9a9998f57b4ea59bb3',
                          host: 'plesy.vstupenky.online',
                        ),
                        _analyticsReport(
                          label: 'vstupenky.online',
                          siteTags: '4b64cee2415d4110b11abc4d56013278',
                          host: 'vstupenky.online',
                        ),
                        _analyticsReport(
                          label: 'Festapp + Absolventský Velehrad',
                          siteTags: '3335204bc4014e9c9e8d7568920650f8,cddce39c98cd4949b882c865471ab50d',
                        ),
                      ],
                      if (orgId == 3 || orgId == 25)
                        _analyticsReport(
                          label: 'tickets.festapp.net',
                          siteTags: '3335204bc4014e9c9e8d7568920650f8',
                          host: 'tickets.festapp.net',
                        ),
                      ListTile(
                        leading: const Icon(Icons.verified_outlined),
                        title: Text(VerificationStrings.text('queue')),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                VerificationQueue(organizationId: orgId),
                          ),
                        ),
                      ),
                      ListTile(
                        leading: const Icon(Icons.mail_outline),
                        title: Text(AdministrationStrings.buyerEmailTitle),
                        subtitle: Text(
                          switch (_organization?.buyerEmailActivated) {
                            true => AdministrationStrings.buyerEmailActive,
                            false => AdministrationStrings.buyerEmailInactive,
                            null => AdministrationStrings.buyerEmailUnknown,
                          },
                        ),
                      ),
                      PaymentPolicySettings(organizationId: orgId),
                      if (kIsWeb &&
                          AppConfig.webmailEnabled &&
                          orgId == AppConfig.organization)
                        OrganizationWebmailSettings(organizationId: orgId),
                      const SizedBox(height: 24),
                      OrganizationPasskeySettings(
                        key: ValueKey(orgId),
                        organizationId: orgId,
                        organizationTitle:
                            _organization?.title ?? orgId.toString(),
                      ),
                      const SizedBox(height: 24),
                      Text(
                        "Organization Settings",
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                      const SizedBox(height: 24),
                      _buildTextField(
                        _titleController,
                        "Title",
                        required: true,
                      ),
                      _buildTextField(
                        _appNameController,
                        "App Name (APP_NAME)",
                        helper: "Brand identifier",
                      ),
                      _buildTextField(
                        _defaultUrlController,
                        "Default URL (DEFAULT_URL)",
                      ),
                      _buildTextField(
                        _defaultLanguageController,
                        "Default Language (DEFAULT_LANGUAGE)",
                        helper: "e.g. cs, en",
                      ),
                      _buildPrefixesSelector(context),
                      const SizedBox(height: 16),
                      Text(
                        "IDs & References",
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: _buildTextField(
                              _defaultUnitController,
                              "Default Unit ID",
                              isNumber: true,
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: _buildTextField(
                              _representativeOccasionController,
                              "Rep. Occasion ID",
                              isNumber: true,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Text(
                        "OneSignal Configuration",
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      _buildTextField(
                        _oneSignalAppIdController,
                        "OneSignal App ID",
                      ),
                      Text(
                        AdministrationStrings.oneSignalSecretManagedServerSide,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        "Feature Flags",
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      SwitchListTile(
                        title: const Text("App Supported (IS_APP_SUPPORTED)"),
                        value: _isAppSupported,
                        onChanged: (val) =>
                            setState(() => _isAppSupported = val),
                      ),
                      SwitchListTile(
                        title: const Text(
                          "Registration Enabled (IS_REGISTRATION_ENABLED)",
                        ),
                        value: _isRegistrationEnabled,
                        onChanged: (val) =>
                            setState(() => _isRegistrationEnabled = val),
                      ),
                      SwitchListTile(
                        title: Text(AdministrationStrings.googleLoginEnabled),
                        subtitle: Text(
                          AdministrationStrings.googleLoginDescription,
                        ),
                        value: _isGoogleLoginEnabled,
                        onChanged: (val) =>
                            setState(() => _isGoogleLoginEnabled = val),
                      ),
                      ExpansionTile(
                        initiallyExpanded: false,
                        title: Text(FormStrings.measurementTitle),
                        children: [
                          SwitchListTile(
                            title: Text(
                              FormStrings.measurementOrganizationEnabled,
                            ),
                            subtitle: Text(
                              FormStrings.measurementOrganizationHelp,
                            ),
                            value: _formMeasurementEnabled,
                            onChanged: _isSaving
                                ? null
                                : (value) => setState(
                                    () => _formMeasurementEnabled = value,
                                  ),
                          ),
                        ],
                      ),
                      SwitchListTile(
                        title: const Text(
                          "Manual Unit Creation (IS_UNIT_CREATION_ENABLED)",
                        ),
                        value: _isUnitCreationEnabled,
                        onChanged: (val) =>
                            setState(() => _isUnitCreationEnabled = val),
                      ),
                      const SizedBox(height: 24),
                      Text(
                        "Platforms",
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      _buildPlatformsEditor(),
                      const SizedBox(height: 24),
                      OutlinedButton(
                        onPressed: _organization == null || _isSaving
                            ? null
                            : () => _mergeGmailAccounts(orgId),
                        child: Text(OrganizationGmailMergeDialog.title),
                      ),
                      const SizedBox(height: 32),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          ElevatedButton(
                            onPressed: _isSaving ? null : _save,
                            child: _isSaving
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Text("Save Changes"),
                          ),
                        ],
                      ),
                      const SizedBox(height: 40),
                    ],
                  ),
                ),
              ),
            ),
          );
  }

  Widget _buildTextField(
    TextEditingController controller,
    String label, {
    bool required = false,
    String? helper,
    bool isNumber = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16.0),
      child: TextFormField(
        controller: controller,
        keyboardType: isNumber ? TextInputType.number : TextInputType.text,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
          helperText: helper,
        ),
        validator: required
            ? (val) =>
                  (val == null || val.isEmpty) ? "$label is required" : null
            : null,
      ),
    );
  }

  Widget _buildPlatformsEditor() {
    return Column(
      children: [
        ..._platforms.asMap().entries.map((entry) {
          final index = entry.key;
          final platform = entry.value;
          return Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: Padding(
              padding: const EdgeInsets.all(8.0),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextFormField(
                          initialValue: platform.platform,
                          decoration: const InputDecoration(
                            labelText: "Platform (e.g. web, ios, droid)",
                          ),
                          onChanged: (val) => platform.platform = val,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete, color: Colors.red),
                        onPressed: () {
                          setState(() {
                            _platforms.removeAt(index);
                          });
                        },
                      ),
                    ],
                  ),
                  TextFormField(
                    initialValue: platform.link,
                    decoration: const InputDecoration(labelText: "Link"),
                    onChanged: (val) => platform.link = val,
                  ),
                  TextFormField(
                    initialValue: platform.prompt,
                    decoration: const InputDecoration(
                      labelText: "Prompt / Version",
                    ),
                    onChanged: (val) => platform.prompt = val,
                  ),
                ],
              ),
            ),
          );
        }),
        OutlinedButton.icon(
          onPressed: () {
            setState(() {
              _platforms.add(
                PlatformModel(platform: "web", link: "", prompt: ""),
              );
            });
          },
          icon: const Icon(Icons.add),
          label: const Text("Add Platform"),
        ),
      ],
    );
  }

  Widget _buildPrefixesSelector(BuildContext context) {
    // Current prefixes from controller to list
    List<String> currentPrefixes = _phonePrefixesController.text
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    return Padding(
      padding: const EdgeInsets.only(bottom: 16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "Phone Prefixes (PHONE_PREFIXES)",
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 8),
          InkWell(
            onTap: () {
              final selected = currentPrefixes.map((prefix) {
                final iso = PhoneCountryCodes.getIso(prefix);
                return iso == null ? prefix : '$iso $prefix';
              }).toSet();
              showDialog<void>(
                context: context,
                builder: (dialogContext) => StatefulBuilder(
                  builder: (context, updateDialog) =>
                      ResponsiveSearchDialog<String>(
                        items: PhoneCountryCodes.getAll(),
                        searchLabel: 'Search country or code',
                        filter: (country, query) =>
                            country.toLowerCase().contains(query.toLowerCase()),
                        itemBuilder: (country) => CheckboxListTile(
                          title: Text(country),
                          value: selected.contains(country),
                          onChanged: (checked) {
                            updateDialog(() {
                              if (checked == true) {
                                selected.add(country);
                              } else {
                                selected.remove(country);
                              }
                            });
                            setState(
                              () => _phonePrefixesController.text = selected
                                  .map((country) => country.split(' ').last)
                                  .join(', '),
                            );
                          },
                        ),
                      ),
                ),
              );
            },
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                border: Border.all(color: Colors.grey),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: currentPrefixes.isEmpty
                        ? const Text(
                            "Select prefixes...",
                            style: TextStyle(color: Colors.grey),
                          )
                        : Wrap(
                            spacing: 8.0,
                            runSpacing: 4.0,
                            children: currentPrefixes.map((p) {
                              final iso = PhoneCountryCodes.getIso(p);
                              return Chip(
                                label: Text(iso != null ? "$iso $p" : p),
                                onDeleted: () {
                                  setState(() {
                                    currentPrefixes.remove(p);
                                    _phonePrefixesController.text =
                                        currentPrefixes.join(', ');
                                  });
                                },
                              );
                            }).toList(),
                          ),
                  ),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            "Select supported phone prefixes for this organization.",
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }
}
