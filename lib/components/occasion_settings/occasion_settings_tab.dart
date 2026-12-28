import '../webhooks/webhook_section.dart';
import '../ticket_layout/ticket_layout_service.dart';
import 'occasion_features_controller.dart';
import 'occasion_feature_draft.dart';
import 'occasion_settings_layout.dart';
import 'occasion_settings_io.dart';
import 'occasion_timezone_field.dart';
import '../blueprint/seating_strings.dart';
import '../inventory/views/inventory_strings.dart';

import 'package:fstapp/components/images/image_upload_input.dart';
import 'package:fstapp/components/forms/waitlist_strings.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/widgets/app_dialog.dart';

import '../ticket_layout/ticket_layout_saver.dart';

import 'dart:async';
import 'dart:convert';

import 'package:fstapp/components/_shared/editor_draft_scope.dart';
import 'package:fstapp/components/_shared/editor_action_bar.dart';
import 'package:fstapp/components/features/ticket_feature.dart';
import 'package:fstapp/components/ticket_layout/ticket_layout_strings.dart';
import 'package:fstapp/services/exception_handler.dart';

import 'dart:typed_data';

import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:form_builder_validators/form_builder_validators.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/components/occasion/db_occasions.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/components/features/feature_metadata.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/features/form_feature.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:fstapp/components/html/editable_html_field.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/help_widget.dart';
import 'package:fstapp/components/images/image_area.dart';
import 'package:fstapp/components/unit/views/occasion_card.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:timezone/timezone.dart' as tz;

import '../_shared/common_strings.dart';
import 'occasion_advanced_settings.dart';
import '../eshop/cancellation/cancellation_policy_settings.dart';
import 'occasion_features_section.dart';
import 'occasion_save_state.dart';
import 'occasion_settings_strings.dart';
import 'occasion_catalog_preview.dart';

class OccasionSettingsTab extends StatefulWidget {
  final Future<OccasionModel> Function(String) loadOccasion;
  final OccasionSettingsIo io;
  final HtmlSaveCoordinator? htmlSave;
  final TicketLayoutService? ticketLayoutService;
  final Future<void> Function(OccasionModel, TicketFeature)? saveTicketLayout;
  final OccasionSettingsChapter initialChapter;
  const OccasionSettingsTab({
    super.key,
    this.loadOccasion = DbOccasions.getOccasionByLink,
    this.io = const OccasionSettingsIo(),
    this.htmlSave,
    this.ticketLayoutService,
    this.saveTicketLayout,
    this.initialChapter = OccasionSettingsChapter.details,
  });

  @override
  State<OccasionSettingsTab> createState() => _OccasionSettingsTabState();
}

class _OccasionSettingsTabState extends State<OccasionSettingsTab> {
  late final HtmlSaveCoordinator _htmlSave;
  OccasionFeaturesController _featuresController = OccasionFeaturesController();
  late OccasionSettingsLayoutController _layoutController;
  int _generation = 0;
  int _settingsSaveRevision = 0;
  bool _hasValidationErrors = false;
  final _timezoneExpansion = ExpansibleController();
  final _snapshot = EditorSnapshot();
  final _featureDraft = OccasionFeatureDraft();
  final _draftRevision = ValueNotifier<int>(0);
  Object get _draft => [
    _title,
    _placeName,
    _linkController.text,
    _replyToEmailController.text,
    _from?.toIso8601String(),
    _to?.toIso8601String(),
    _description,
    _isOpen,
    _isHidden,
    _isPromoted,
    occasion?.data?[Tb.occasions.data_image],
    _selectedTimezone,
    if (occasion case final current?) ...[
      _featureDraft.changes(current.features),
      for (final ticket in current.features.whereType<TicketFeature>())
        ticket.layoutChange,
    ],
  ];
  void _draftChanged() {
    final generation = _generation;
    scheduleMicrotask(() {
      if (!mounted || _isLoading || generation != _generation) return;
      _formKey.currentState?.save();
      _featuresController.save();
      _draftRevision.value++;
    });
  }

  @override
  Widget build(BuildContext context) => HtmlEditingScope(
    coordinator: _htmlSave,
    child: EditorDraftScope(
      onChanged: _draftChanged,
      child: _buildHtmlParent(context),
    ),
  );

  final _formKey = GlobalKey<FormState>();

  // Data
  OccasionModel? occasion;
  String? occasionLink;
  bool _isLoading = true;
  bool _isSaving = false;

  // Form fields state
  late String? _title;
  String? _placeName;
  late String? _linkValue;
  String? _savedLink;
  DateTime? _from;
  DateTime? _to;
  late TextEditingController _linkController;
  late TextEditingController _replyToEmailController;
  String? _description;
  bool _isOpen = true;
  bool _isHidden = false;
  bool _isPromoted = false;
  String? _selectedTimezone;
  List<String> _allTimezones = [];

  @override
  void initState() {
    super.initState();
    _htmlSave = widget.htmlSave ?? HtmlSaveCoordinator();
    _layoutController = OccasionSettingsLayoutController(
      initialChapter: widget.initialChapter,
    );
    _linkController = TextEditingController();
    _replyToEmailController = TextEditingController();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final link = context.routeData.inheritedPathParams.optString(
      AppRouter.linkFormatted,
    );
    if (link != null && link != occasionLink) {
      occasionLink = link;
      _loadData();
    }
  }

  @override
  void dispose() {
    _draftRevision.dispose();
    _timezoneExpansion.dispose();
    if (widget.htmlSave == null) _htmlSave.dispose();
    _layoutController.dispose();
    _linkController.dispose();
    _replyToEmailController.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    if (occasionLink == null) return;
    setState(() {
      _isLoading = occasion == null;
    });

    final identity = occasionLink!;
    final fetchedOccasion = await widget.loadOccasion(identity);

    if (mounted && occasionLink == identity) {
      setState(() {
        _generation++;
        _featuresController = OccasionFeaturesController(
          onHydrated: _featureDraft.hydrate,
        );
        final previousLayout = _layoutController;
        _layoutController = OccasionSettingsLayoutController(
          initialChapter: widget.initialChapter,
        );
        // The old scroll position detaches when this frame replaces the document.
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => previousLayout.dispose(),
        );
        _hasValidationErrors = false;
        occasion = fetchedOccasion;
        _featureDraft.load(fetchedOccasion.features);
        _initializeFormState();
        _featureDraft.accept(fetchedOccasion.features);
        _snapshot.accept(_draft);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !identical(occasion, fetchedOccasion)) return;
          _formKey.currentState?.save();
          _featuresController.save();
          _featureDraft.accept(fetchedOccasion.features);
          _snapshot.accept(_draft);
          if (widget.initialChapter != OccasionSettingsChapter.details) {
            _layoutController.reveal(widget.initialChapter);
          }
          _draftRevision.value++;
        });
        _isLoading = false;
      });
    }
  }

  void _initializeFormState() {
    if (occasion == null) return;

    _title = occasion!.title;
    _placeName = occasion!.data?[Tb.occasions.data_place_name] as String?;
    _linkValue = occasion!.link;
    _savedLink = occasion!.link;
    _linkController.text = _linkValue ?? "";
    _from = occasion!.startTime;
    _to = occasion!.endTime;
    _description = occasion!.description ?? "";
    _isOpen = occasion!.isOpen;
    _isHidden = occasion!.isHidden;
    _isPromoted = occasion!.isPromoted;

    // Initialize reply-to email
    _replyToEmailController.text =
        occasion!.data?[Tb.occasions.data_reply_to] as String? ?? '';

    // Initialize timezone
    _allTimezones = TimeHelper.getAvailableTimezoneNames();
    _selectedTimezone =
        occasion!.data?[Tb.occasions.data_timezone] as String? ?? tz.local.name;

    if (!_allTimezones.contains(_selectedTimezone) &&
        _allTimezones.isNotEmpty) {
      _selectedTimezone = _allTimezones.contains("Europe/Prague")
          ? "Europe/Prague"
          : _allTimezones.first;
    }

    final defaultFeatures = FeatureService.getDefaultFeatures();
    for (final defaultFeature in defaultFeatures) {
      final exists = occasion!.features.any(
        (f) => f.code == defaultFeature.code,
      );
      if (!exists) {
        // A missing optional feature is off for this existing occasion.
        // Show its settings without opting the occasion into it on save.
        if (defaultFeature.canBeDisabled) defaultFeature.isEnabled = false;
        occasion!.features.add(defaultFeature);
      }
    }

    occasion!.features.sort((a, b) {
      final aIndex = defaultFeatures.indexWhere(
        (defaultFeature) => defaultFeature.code == a.code,
      );
      final bIndex = defaultFeatures.indexWhere(
        (defaultFeature) => defaultFeature.code == b.code,
      );
      return aIndex.compareTo(bIndex);
    });
  }

  void _setSaving(bool saving) {
    if (mounted) setState(() => _isSaving = saving);
  }

  Future<bool> _saveFeatureToggle(Feature feature, bool enabled) =>
      _saveFeature(
        feature,
        enabled,
        _featureDraft.togglePatch(feature.code, enabled),
      );

  Future<bool> _saveFeatureSettings(Feature feature, bool enabled) async {
    if (_isSaving || !RightsService.canEditOccasion()) return false;
    if (!_featuresController.prepareSave(feature.code, enabled: enabled)) {
      return false;
    }
    final patch = _featureDraft.change(feature, enabled: enabled);
    return patch == null || await _saveFeature(feature, enabled, patch);
  }

  Future<bool> _saveFeature(
    Feature feature,
    bool enabled,
    Map<String, dynamic> patch,
  ) async {
    final current = occasion;
    if (_isSaving ||
        current == null ||
        current.id == null ||
        current.link != occasionLink ||
        !current.features.contains(feature) ||
        !RightsService.canEditOccasion()) {
      return false;
    }

    _setSaving(true);
    try {
      final version = await widget.io.saveFeature(
        current.id!,
        current.aggregateVersion,
        patch,
      );
      if (!mounted || !identical(current, occasion)) return false;
      setState(() {
        current.aggregateVersion = version;
        feature.isEnabled = enabled;
        _featureDraft.acceptPatch(feature.code, patch);
        _settingsSaveRevision++;
      });
      ToastHelper.Show(
        context,
        "${CommonStrings.saved}: ${FeatureMetadata.getTitle(feature.code)}",
      );
      final link = current.link!;
      if (link == occasionLink) {
        await ExceptionHandler.guardVoid(
          context,
          futureFunction: () => widget.io.refreshSaved(context, link, link),
        );
      }
      return true;
    } catch (error) {
      if (mounted && identical(current, occasion)) _showSaveError(error);
      return false;
    } finally {
      _setSaving(false);
    }
  }

  Future<void> _saveSettings() async {
    await ExceptionHandler.guardVoid(
      context,
      futureFunction: () =>
          _htmlSave.save(() => _performHtmlSave(), context: context),
    );
  }

  Future<void> _performHtmlSave() async {
    if (_isSaving) return;
    // 1. Validate the form. If it's not valid, do nothing.
    final baseErrors = _formKey.currentState?.validateGranularly();
    final featureErrors = _featuresController.validateGranularly();
    if (baseErrors == null) return;
    final invalid = baseErrors.isNotEmpty || featureErrors.isNotEmpty;
    setState(() => _hasValidationErrors = invalid);
    if (invalid) {
      if (baseErrors.isNotEmpty) {
        final target = baseErrors.first.context;
        if (target.findAncestorWidgetOfExactType<OccasionTimezoneField>() !=
            null) {
          _timezoneExpansion.expand();
        }
        _layoutController.reveal(
          OccasionSettingsChapterScope.of(target) ??
              OccasionSettingsChapter.details,
          target: target,
        );
      } else {
        final error = featureErrors.first;
        _featuresController.reveal(
          error.code,
          target: error.fields.first.context,
        );
      }
      return;
    }

    try {
      await runOccasionSaveAction(
        setSaving: _setSaving,
        action: () async {
          // 3. Save the form fields to update the local state variables.
          _formKey.currentState!.save();
          _featuresController.save();

          // 4. Update the occasion model with the new values from the form.
          occasion!.title = _title;
          occasion!.link = _linkValue;
          occasion!.startTime = _from;
          occasion!.endTime = _to;
          _description = await _htmlSave.prepare(
            _description ?? '',
            HtmlMediaOwner.occasion(occasion!.id),
          );
          occasion!.description = _description;
          occasion!.isOpen = _isOpen;
          occasion!.isHidden = _isHidden;
          occasion!.isPromoted = _isPromoted;

          final imageUrl = occasion!.data?[Tb.occasions.data_image];
          final bool hasImage = (imageUrl as String?)?.isNotEmpty ?? false;
          if (_isPromoted && !hasImage) {
            occasion!.isPromoted = false;
          }

          occasion!.data ??= {};

          final placeName = _placeName?.trim() ?? '';
          if (placeName.isEmpty) {
            occasion!.data!.remove(Tb.occasions.data_place_name);
          } else {
            occasion!.data![Tb.occasions.data_place_name] = placeName;
          }

          // Save Reply-To Email
          final trimmedEmail = _replyToEmailController.text.trim();
          if (trimmedEmail.isEmpty) {
            occasion!.data!.remove(Tb.occasions.data_reply_to);
          } else {
            occasion!.data![Tb.occasions.data_reply_to] = trimmedEmail;
          }

          // Save Timezone
          occasion!.data![Tb.occasions.data_timezone] = _selectedTimezone;

          // 5. Persist the changes to the database.
          final featureChanges = _featureDraft.changes(occasion!.features);
          await widget.io.saveSettings(occasion!, featureChanges);
          _featureDraft.accept(
            occasion!.features,
            persistedChanges: featureChanges,
          );
          if (mounted) {
            setState(() {
              _savedLink = occasion!.link;
              _linkValue = occasion!.link;
              _linkController.text = occasion!.link ?? "";
              _settingsSaveRevision++;
            });
          }
          _htmlSave.markSaved();
          _snapshot.accept(_draft);

          // 6. Check if the component is still mounted and the new link is valid.
          if (mounted && occasion!.link != null) {
            // Show a success message.
            ToastHelper.Show(
              context,
              "${CommonStrings.saved}: ${occasion!.title!}",
            );

            await widget.io.refreshSaved(
              context,
              occasionLink!,
              occasion!.link!,
            );
          }
        },
      );
    } catch (error) {
      occasion?.link = _savedLink;
      final tickets = occasion!.features.whereType<TicketFeature>().toList();
      final layoutConflict =
          error.toString().contains('ticket_layout_conflict') ||
          (error.toString().contains('changed by another editor') &&
              tickets.any((t) => t.layoutChange != null));
      if (mounted && layoutConflict) {
        final reload = await showDialog<bool>(
          context: context,
          builder: (c) => AppAlertDialog(
            onClose: () => Navigator.pop(c, false),
            content: Text(TicketLayoutStrings.conflict),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: Text(TicketLayoutStrings.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: Text(TicketLayoutStrings.reloadSaved),
              ),
            ],
          ),
        );
        if (reload == true && mounted) {
          await ExceptionHandler.guard(
            context,
            futureFunction: () async {
              final fresh = await widget.io.reloadOccasion(occasion!.id!);
              if (!mounted) return;
              final current = fresh.features
                  .whereType<TicketFeature>()
                  .firstOrNull;
              setState(() {
                for (final ticket in tickets) {
                  ticket.loadSavedLayout(current?.layout);
                }
                occasion!.aggregateVersion = fresh.aggregateVersion;
              });
            },
          );
        }
        return;
      }
      if (mounted) _showSaveError(error);
    }
  }

  void _showSaveError(Object error) {
    var message = error.toString();
    for (final code in [
      'CAPACITY_BELOW_COMMITTED',
      'WAITLIST_HAS_ACTIVE_ENTRIES',
      'BLUEPRINT_CONFLICT',
    ]) {
      if (message.contains(code)) {
        message = WaitlistStrings.text(code);
        break;
      }
    }
    for (final code in ['ASSIGNMENTS_EXIST', 'MODE_CHANGED']) {
      if (message.contains(code)) {
        message = SeatingStrings.reason(code);
        break;
      }
    }
    if (message.contains('ROOM_FORM_SEX_FIELD_REQUIRED')) {
      message = InventoryStrings.roomSetupFormFieldRequired;
    }
    ToastHelper.Show(context, message, severity: ToastSeverity.NotOk);
  }

  Future<void> _deleteOccasion() async {
    final deletedOccasion = occasion!;
    final unitId = deletedOccasion.unit;
    if (unitId == null) {
      ToastHelper.Show(context, CommonStrings.unexpectedError);
      return;
    }
    try {
      await DbOccasions.deleteOccasion(deletedOccasion.id!);
    } catch (e) {
      if (mounted) ToastHelper.Show(context, e.toString());
      return;
    }
    if (!mounted) return;
    ToastHelper.Show(
      context,
      "${CommonStrings.deleted}: ${deletedOccasion.title!}",
    );
    try {
      await RouterService.replaceWithUnitAdmin(context, unitId);
    } catch (e) {
      if (mounted) ToastHelper.Show(context, e.toString());
    }
  }

  Future<void> _confirmDelete() async {
    bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AppAlertDialog(
        onClose: () => Navigator.of(context).pop(false),
        insetPadding: const EdgeInsets.all(16.0),
        title: Text(OccasionSettingsStrings.deleteEvent),
        content: Text(OccasionSettingsStrings.deleteEventConfirmation),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(CommonStrings.storno),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(CommonStrings.delete),
          ),
        ],
      ),
    );
    if (confirm == true) {
      await _deleteOccasion();
    }
  }

  Future<void> _removeImage() async {
    if (!RightsService.canEditOccasion()) return;
    final imageUrl = occasion!.data?[Tb.occasions.data_image];
    if (imageUrl == null) return;
    final confirmation = await DialogHelper.showConfirmationDialog(
      context,
      OccasionSettingsStrings.confirmRemoval,
      OccasionSettingsStrings.deleteImageConfirmation,
    );
    if (!mounted || !confirmation || !RightsService.canEditOccasion()) return;
    // Detach only in the draft. Deleting the object here breaks the saved
    // cover when the user discards changes or leaves this occasion.
    setState(() {
      occasion!.data ??= {};
      occasion!.data![Tb.occasions.data_image] = null;
      _isPromoted = false;
    });
    _draftChanged();
  }

  Widget _buildHtmlParent(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    final bool isEditingEnabled = RightsService.canEditOccasion();
    final imageUrl = occasion!.data?[Tb.occasions.data_image];

    // <-- MODIFIED (Added) -->
    // Check if a valid image URL exists.
    final bool hasImage = (imageUrl as String?)?.isNotEmpty ?? false;
    // Determine if the promotion switch can be changed.
    // It can be changed if:
    // 1. It's already promoted (to allow turning it OFF).
    // 2. It's not promoted, but it HAS an image (to allow turning it ON).
    final bool canChangePromotion = _isPromoted || hasImage;
    // <-- END MODIFICATION -->

    final bool hasOrders = occasion?.hasOrders ?? false;
    final bool canDelete = !hasOrders;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Form(
        key: _formKey,
        onChanged: _draftChanged,
        child: Column(
          children: [
            if (_hasValidationErrors)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    OccasionSettingsStrings.validationSummary,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ),
            Expanded(
              child: OccasionSettingsLayout(
                key: ValueKey(_generation),
                controller: _layoutController,
                details: OccasionDetailsLayout(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextFormField(
                        initialValue: _title,
                        enabled: isEditingEnabled,
                        decoration: InputDecoration(
                          labelText: OccasionSettingsStrings.title,
                        ),
                        validator: FormBuilderValidators.compose([
                          FormBuilderValidators.required(
                            errorText: OccasionSettingsStrings.titleIsRequired,
                          ),
                        ]),
                        onSaved: (val) {
                          _title = val;
                        },
                      ),
                      const SizedBox(height: 16),
                      OccasionTermLayout(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TimeDateRangePicker(
                              start: _from,
                              end: _to,
                              enabled: isEditingEnabled,
                              onStartChanged: (dateTime) {
                                setState(() {
                                  _from = dateTime;
                                  _draftChanged();
                                });
                              },
                              onEndChanged: (dateTime) {
                                setState(() {
                                  _to = dateTime;
                                  _draftChanged();
                                });
                              },
                            ),
                            const SizedBox(height: 16),
                            ExpansionTile(
                              controller: _timezoneExpansion,
                              tilePadding: EdgeInsets.zero,
                              shape: const Border(),
                              collapsedShape: const Border(),
                              childrenPadding: const EdgeInsets.only(
                                top: 8,
                                bottom: 8,
                              ),
                              title: Text(
                                OccasionSettingsStrings.timezone,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                              maintainState: true,
                              children: [
                                OccasionTimezoneField(
                                  selectedTimezone: _selectedTimezone,
                                  allTimezones: _allTimezones,
                                  isEditingEnabled: isEditingEnabled,
                                  onTimezoneSelected: (selection) {
                                    setState(
                                      () => _selectedTimezone =
                                          selection.isEmpty ? null : selection,
                                    );
                                    _draftChanged();
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 24),
                      TextFormField(
                        initialValue: _placeName,
                        enabled: isEditingEnabled,
                        decoration: InputDecoration(
                          labelText: OccasionSettingsStrings.placeName,
                          helperText: OccasionSettingsStrings.placeNameHelp,
                          helperMaxLines: 3,
                        ),
                        onSaved: (value) => _placeName = value,
                      ),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
                appearance: OccasionAppearanceLayout(
                  editor: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(OccasionSettingsStrings.introImage),
                      const SizedBox(height: 8),
                      ImageArea(
                        enabled: isEditingEnabled,
                        hint:
                            "(${OccasionSettingsStrings.imageRatioHint(OccasionCard.kCardWidth.toString(), OccasionCard.kCardHeight.toString())})",
                        imageUrl: imageUrl,
                        onFileSelected: (file) async {
                          Uint8List imageData = await ImageUploadInput.readFile(file);
                          try {
                            final publicUrl = await widget.io.uploadImage(
                              imageData,
                              occasion!.id,
                            );
                            if (!mounted || !context.mounted) return null;
                            setState(() {
                              occasion!.data ??= {};
                              occasion!.data![Tb.occasions.data_image] =
                                  publicUrl;
                            });
                            _draftChanged();
                            ToastHelper.Show(
                              context,
                              OccasionSettingsStrings.fileUploadedSuccess,
                            );
                          } catch (e) {
                            if (!mounted || !context.mounted) return null;
                            ToastHelper.Show(
                              context,
                              OccasionSettingsStrings.failedToUploadImage,
                            );
                          }
                          return null;
                        },
                        onRemove: _removeImage,
                      ),
                      const SizedBox(height: 16),
                      Text(OccasionSettingsStrings.description),
                      const SizedBox(height: 8),
                      EditableHtmlField(
                        html: _description,
                        enabled: isEditingEnabled,
                        coordinator: _htmlSave,
                        owner: HtmlMediaOwner.occasion(occasion!.id),
                        onChanged: (html) {
                          setState(() => _description = html);
                          _draftChanged();
                        },
                      ),
                    ],
                  ),
                  preview: AnimatedBuilder(
                    animation: _draftRevision,
                    builder: (context, _) {
                      final preview =
                          OccasionModel.fromJson(
                              jsonDecode(jsonEncode(occasion!.toJson()))
                                  as Map<String, dynamic>,
                            )
                            ..title = _title
                            ..description = _description
                            ..startTime = _from
                            ..endTime = _to;
                      preview.data ??= {};
                      preview.data![Tb.occasions.data_place_name] = _placeName;
                      return OccasionCatalogPreview(occasion: preview);
                    },
                  ),
                  previewSettings: AnimatedBuilder(
                    animation: _draftRevision,
                    builder: (context, _) {
                      final form = FeatureService.getFeatureDetails(
                        FeatureConstants.form,
                        features: occasion!.features,
                      );
                      if (form is! FormFeature || !form.isEnabled) {
                        return const SizedBox.shrink();
                      }
                      return Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: TextFormField(
                          key: ValueKey(('occasion-card-price', _generation)),
                          initialValue: form.formExternalPrice,
                          enabled: isEditingEnabled,
                          decoration: InputDecoration(
                            labelText: OccasionSettingsStrings.cardPriceLabel,
                            helperText:
                                OccasionSettingsStrings.cardPriceLabelHelp,
                            helperMaxLines: 3,
                          ),
                          onChanged: (value) {
                            final label = value.trim();
                            form.formExternalPrice =
                                label.isEmpty ? null : label;
                          },
                        ),
                      );
                    },
                  ),
                  visibility: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (AppConfig.isAppSupported)
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(OccasionSettingsStrings.public),
                              ),
                              HelpWidget(
                                title: OccasionSettingsStrings.public,
                                content: OccasionSettingsStrings.publicHelp,
                              ),
                            ],
                          ),
                          value: _isOpen,
                          onChanged: isEditingEnabled
                              ? (value) {
                                  setState(() {
                                    _isOpen = value;
                                    _draftChanged();
                                  });
                                }
                              : null,
                        ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Row(
                          children: [
                            Expanded(child: Text(OccasionSettingsStrings.hide)),
                            HelpWidget(
                              title: OccasionSettingsStrings.hide,
                              content: OccasionSettingsStrings.hideHelp,
                            ),
                          ],
                        ),
                        value: _isHidden,
                        onChanged: isEditingEnabled
                            ? (value) {
                                setState(() {
                                  _isHidden = value;
                                  _draftChanged();
                                });
                              }
                            : null,
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(OccasionSettingsStrings.promoted),
                            ),
                            HelpWidget(
                              title: OccasionSettingsStrings.promoted,
                              content: OccasionSettingsStrings.promotedHelp,
                            ),
                          ],
                        ),
                        value: _isPromoted,
                        // <-- MODIFIED (Updated onChanged logic) -->
                        // Only allow changing the switch if:
                        // 1. Editing is enabled AND
                        // 2. canChangePromotion is true (meaning it's already ON, or it's OFF but has an image)
                        onChanged: isEditingEnabled && canChangePromotion
                            ? (value) {
                                setState(() {
                                  _isPromoted = value;
                                  _draftChanged();
                                });
                              }
                            : null,
                      ),
                    ],
                  ),
                ),
                advanced: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    CancellationPolicySettings(
                      unit: occasion!.unit,
                      occasion: occasion!.id!,
                      title: occasion!.title,
                    ),
                    OccasionAdvancedSettings(
                      linkController: _linkController,
                      savedLink: _savedLink,
                      replyToEmailController: _replyToEmailController,
                      isEditingEnabled: isEditingEnabled,
                      onLinkChanged: (fixed) {
                        setState(() {
                          _linkValue = fixed;
                        });
                      },
                      onLinkSaved: (val) {
                        _linkValue = val;
                      },
                    ),
                    WebhookSection(occasionId: occasion!.id!),
                  ],
                ),
                features: OccasionFeaturesSection(
                  controller: _featuresController,
                  onReveal: () => _layoutController.reveal(
                    OccasionSettingsChapter.features,
                  ),
                  ticketLayoutService: widget.ticketLayoutService,
                  features: occasion!.features,
                  isEditingEnabled: isEditingEnabled,
                  occasionId: occasion!.id!,
                  settingsSaveRevision: _settingsSaveRevision,
                  isSaving: _isSaving,
                  onSaveToggle: _saveFeatureToggle,
                  onSaveFeature: _saveFeatureSettings,
                  onSaveTicket: (draft) async {
                    if (_isSaving)
                      throw StateError(CommonStrings.unexpectedError);
                    final current = occasion!;
                    await runOccasionSaveAction(
                      setSaving: _setSaving,
                      action: () => widget.saveTicketLayout != null
                          ? widget.saveTicketLayout!(current, draft)
                          : TicketLayoutSaver().save(current, draft),
                    );
                  },
                ),
                deletion:
                    RightsService.hasCapability(
                      AuthorizationCapabilities.occasionsDelete,
                    )
                    ? Center(
                        child: Tooltip(
                          message: hasOrders
                              ? OccasionSettingsStrings.cannotDeleteWithOrders
                              : "",
                          child: TextButton(
                            onPressed:
                                RightsService.hasCapability(
                                  AuthorizationCapabilities.occasionsDelete,
                                )
                                ? () {
                                    if (hasOrders) {
                                      ToastHelper.Show(
                                        context,
                                        OccasionSettingsStrings
                                            .cannotDeleteWithOrders,
                                        severity: ToastSeverity.NotOk,
                                      );
                                      return;
                                    }
                                    _confirmDelete();
                                  }
                                : null,
                            child: Text(
                              OccasionSettingsStrings.deleteEvent,
                              style: TextStyle(
                                color: isEditingEnabled
                                    ? (canDelete
                                          ? ThemeConfig.redColor(context)
                                          : Colors.grey)
                                    : Colors.grey,
                              ),
                            ),
                          ),
                        ),
                      )
                    : null,
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: AnimatedBuilder(
        animation: Listenable.merge([_htmlSave, _draftRevision]),
        builder: (context, _) => EditorActionBar(
          hasChanges:
              !_isLoading &&
              occasion != null &&
              (_snapshot.differs(_draft) || _htmlSave.hasActiveDraft),
          enabled: !_isSaving && isEditingEnabled,
          onSave: _saveSettings,
          onDiscard: () async {
            if (_isSaving) return;
            await runOccasionSaveAction(
              setSaving: _setSaving,
              action: () async {
                await _loadData();
                if (mounted) _htmlSave.markSaved();
              },
            );
          },
        ),
      ),
    );
  }
}
