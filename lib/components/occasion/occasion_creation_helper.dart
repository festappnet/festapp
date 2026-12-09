import 'package:fstapp/components/occasion/occasion_copy_dialog.dart';
import 'package:fstapp/components/occasion/occasion_creation_notice.dart';
import 'package:fstapp/components/unit/db_units.dart';
import 'package:fstapp/components/unit/unit_strings.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/occasion/setup/occasion_setup_strings.dart';
import 'package:fstapp/components/occasion/setup/occasion_setup_draft.dart';
import 'package:fstapp/components/occasion/setup/occasion_setup_page.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/admin_strings.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/components/unit/unit_model.dart';
import 'package:fstapp/components/occasion/db_occasions.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/forms/views/form_public_link.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/widgets/mouse_detector.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';

class OccasionCreationHelper {
  static Future<UnitModel?> createCopy(
      BuildContext context, OccasionModel source,
      {int? sourceUnitId}) async {
    final copyLocale = context.locale.languageCode;
    final destinations = await ExceptionHandler.guard(context,
        futureFunction: () => DbUnits.getOccasionCopyUnits(source.id!));
    if (!context.mounted || destinations == null || destinations.isEmpty)
      return null;
    final target = await showOccasionCopyTargetDialog(context, destinations,
        sourceUnitId: sourceUnitId ?? source.unit);
    if (target == null || !context.mounted) return null;
    ({int occasionId, bool mediaCopied})? result;
    final created = await DialogHelper.showProgressDialogAsync(
        context, UnitStrings.createCopy, 1,
        isBasic: true,
        futures: [
          () async {
            result = await DbOccasions.duplicateOccasion(source.id!,
                targetUnitId: target.id, locale: copyLocale);
            OccasionCreationNotice.record(target.id!, result!.occasionId);
          }
        ]);
    if (!context.mounted) return null;
    if (!created) {
      ToastHelper.Show(context, UnitStrings.createCopyFailed);
      return null;
    }
    ToastHelper.Show(
        context,
        result!.mediaCopied
            ? UnitStrings.createCopySuccess
            : UnitStrings.createCopyMediaFailed);
    return target;
  }

  static Future<OccasionModel?> createNewOccasion(BuildContext context,
      UnitModel unit, List<OccasionModel> existingOccasions,
      {OccasionModel? source,
      String? copyLocale,
      bool withoutWizard = false,
      bool showCompletion = true}) async {
    final intentLocale = copyLocale ?? context.locale.languageCode;
    if (source != null && AppConfig.occasionSetupEnabled) {
      return _openSetup(
          context,
          unit,
          {
            'sourceId': source.id,
            'sourceUnitId': source.unit,
            'sourceSelectionPending': true,
            'copy_locale': intentLocale,
            'copy_title_edited': false,
          },
          showCompletion: showCompletion);
    }
    if (AppConfig.occasionSetupEnabled && !withoutWizard) {
      return _openSetup(context, unit, const {},
          showCompletion: showCompletion);
    }
    final formKey = GlobalKey<FormState>();
    String? title = AdministrationStrings.myFestival;
    String? link = '';
    final seed = DateTime.now().add(const Duration(days: 30));
    DateTime? startDate = DateTime(seed.year, seed.month, seed.day, seed.hour)
        .add(Duration(
            minutes: ((seed.minute * 60 +
                            seed.second +
                            (seed.microsecond + seed.millisecond > 0 ? 1 : 0)) /
                        1800)
                    .ceil() *
                30));
    DateTime? endDate = startDate
        .add(Duration(days: 3))
        .copyWith(minute: 0, second: 0, millisecond: 0, microsecond: 0);
    String? linkError;
    String? rejectedLink;
    bool isFormValid = true;
    String? titleError;
    String? dateError;
    bool isSaving = false;
    String? saveError;

    final TextEditingController titleController =
        TextEditingController(text: title);
    final TextEditingController linkController =
        TextEditingController(text: link);

    ValueNotifier<String> linkNotifier = ValueNotifier<String>(link);

    void validateForm() {
      linkError = link == rejectedLink
          ? FormStrings.validationLinkInUse
          : _validateLink(link ?? "");
      titleError = (title ?? '').trim().isEmpty
          ? OccasionSetupStrings.ui('enter_an_event_name')
          : null;
      dateError = startDate == null || endDate == null
          ? OccasionSetupStrings.ui('the_event_start_and_end_are_invalid')
          : endDate!.isBefore(startDate!)
              ? OccasionSetupStrings.story('endBeforeStart')
              : null;
      isFormValid = titleError == null && linkError == null && dateError == null;
    }

    var useSetup = false;
    ModalRoute<dynamic>? dialogRoute;
    final occasion = await showDialog<OccasionModel?>(
      context: context,
      builder: (BuildContext context) {
        dialogRoute = ModalRoute.of(context);
        return MouseDetector(
          builder: (context, mouseIsConnected) {
            return StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
                void handleTitleChange(String value) {
                  setState(() {
                    title = value;
                    saveError = null;
                    validateForm();
                  });
                }

                void handleLinkChange(String value) {
                  setState(() {
                    link = value;
                    saveError = null;
                    validateForm();
                    linkNotifier.value = link ?? '';
                  });
                }

                return PopScope(
                  canPop: !isSaving,
                  child: AppAlertDialog(
                    dismissible: !isSaving,
                    title: Text(AdministrationStrings.addNewEventTitle),
                    content: Form(
                      key: formKey,
                      child: AbsorbPointer(
                        absorbing: isSaving,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (saveError != null)
                              Text(saveError!,
                                  style: TextStyle(
                                      color:
                                          Theme.of(context).colorScheme.error)),
                            // Title field with validation
                            TextFormField(
                              controller: titleController,
                              decoration: InputDecoration(
                                labelText: AdministrationStrings.titleLabel,
                                errorText: titleError,
                              ),
                              onChanged: handleTitleChange,
                            ),
                            // Event URLs only apply to tenants with the app.
                            if (AppConfig.isAppSupported)
                              TextFormField(
                                controller: linkController,
                                decoration: InputDecoration(
                                  labelText: AdministrationStrings.linkLabel,
                                  errorText: linkError,
                                ),
                                onChanged: handleLinkChange,
                              ),
                            const SizedBox(height: 16),
                            TimeDateRangePicker(
                              start: startDate,
                              end: endDate,
                              onStartChanged: (pickedStart) {
                                setState(() {
                                  startDate = pickedStart;
                                  saveError = null;
                                  if (pickedStart != null &&
                                      endDate != null &&
                                      pickedStart.isAfter(endDate!)) {
                                    endDate = DateTime(
                                      pickedStart.year,
                                      pickedStart.month,
                                      pickedStart.day,
                                      endDate!.hour,
                                      endDate!.minute,
                                    );
                                  }
                                  validateForm();
                                });
                              },
                              onEndChanged: (pickedEnd) {
                                setState(() {
                                  endDate = pickedEnd;
                                  saveError = null;
                                  if (pickedEnd != null &&
                                      startDate != null &&
                                      pickedEnd.isBefore(startDate!)) {
                                    startDate = DateTime(
                                      pickedEnd.year,
                                      pickedEnd.month,
                                      pickedEnd.day,
                                      startDate!.hour,
                                      startDate!.minute,
                                    );
                                  }
                                  validateForm();
                                });
                              },
                              minDate: DateTime(2000),
                              maxDate: DateTime(2101),
                            ),
                            if (dateError != null)
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Semantics(
                                    liveRegion: true,
                                    child: Text(
                                      dateError!,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .error,
                                          ),
                                    ),
                                  ),
                                ),
                              ),
                            const SizedBox(height: 16),
                            if (AppConfig.isAppSupported)
                              ValueListenableBuilder<String>(
                                valueListenable: linkNotifier,
                                builder: (context, draftLink, child) {
                                  return PublicLink(
                                      link: draftLink, isForm: false);
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                    actions: [
                      if (AppConfig.occasionSetupEnabled)
                        PopupMenuButton<String>(
                          tooltip: CommonStrings.moreOptions,
                          icon: const Icon(Icons.more_horiz),
                          enabled: !isSaving,
                          onSelected: (_) {
                            useSetup = true;
                            Navigator.of(context).pop();
                          },
                          itemBuilder: (_) => [
                            PopupMenuItem(
                              value: 'setup',
                              child:
                                  Text(OccasionSetupStrings.createStepByStep),
                            ),
                          ],
                        ),
                      TextButton(
                        onPressed: isSaving
                            ? null
                            : () {
                                Navigator.of(context).pop(null);
                              },
                        child: Text(AdministrationStrings.cancelButton),
                      ),
                      ElevatedButton(
                        onPressed: isFormValid && !isSaving
                            ? () async {
                                if (formKey.currentState!.validate()) {
                                  final startDateTime = startDate!;
                                  final endDateTime = endDate!;

                                  OccasionModel newOccasion = OccasionModel(
                                    title: title,
                                    startTime: startDateTime,
                                    endTime: endDateTime,
                                    link: link,
                                    isOpen: true,
                                    isHidden: false,
                                    isPromoted: false,
                                    unit: unit.id,
                                    organization: AppConfig.organization,
                                    data: {
                                      Tb.occasions.data_timezone: unit.data?[
                                              Tb.occasions.data_timezone] ??
                                          TimeHelper.getSystemTimezoneName()
                                    },
                                  );

                                  setState(() {
                                    isSaving = true;
                                    saveError = null;
                                  });
                                  try {
                                    await DbOccasions.createOccasion(
                                        newOccasion);
                                    if (context.mounted) {
                                      Navigator.of(context).pop(newOccasion);
                                    }
                                  } catch (error) {
                                    if (!context.mounted) return;
                                    setState(() {
                                      if (error is PostgrestException &&
                                          error.code == '23505' &&
                                          error.message ==
                                              'Public link is already in use') {
                                        rejectedLink = link;
                                        linkError =
                                            FormStrings.validationLinkInUse;
                                        isFormValid = false;
                                      } else {
                                        saveError =
                                            ExceptionHandler.toFriendlyMessage(
                                                error);
                                      }
                                    });
                                  } finally {
                                    if (context.mounted) {
                                      setState(() => isSaving = false);
                                    }
                                  }
                                }
                              }
                            : null,
                        child: Text(AdministrationStrings.createButton),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
    // The popped route still renders its exit transition. Release controllers
    // only after its widgets have left the tree.
    await dialogRoute?.completed;
    titleController.dispose();
    linkController.dispose();
    linkNotifier.dispose();
    if (useSetup && context.mounted) {
      return _openSetup(context, unit, {
        'title': title ?? '',
        'link': link ?? '',
        if (startDate != null)
          'start': startDate!.toUtcFromOccasionTime().toIso8601String(),
        if (endDate != null)
          'end': endDate!.toUtcFromOccasionTime().toIso8601String(),
      });
    }
    return occasion;
  }

  static Future<OccasionModel?> _openSetup(
      BuildContext context, UnitModel unit, Map<String, dynamic> initialData,
      {bool showCompletion = true}) async {
    final store = OccasionSetupDrafts(Supabase.instance.client);
    final draft =
        await ExceptionHandler.guard(context, futureFunction: () async {
      final created = await store.create(unit.id!, OccasionSetupDrafts.newId());
      return store.save(created, {...created.data, ...initialData}, 0);
    });
    if (draft != null && context.mounted) {
      final result = await OccasionSetupPage.open(context, draft,
          showCompletion: showCompletion);
      return result?.occasion;
    }
    return null;
  }

  static String? _validateLink(String link) {
    return isValidPublicSlug(link, allowEmpty: true)
        ? null
        : FormStrings.validationLinkInvalidChars;
  }
}
