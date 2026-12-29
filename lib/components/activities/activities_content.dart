import 'package:fstapp/widgets/app_dialog.dart';
import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'package:fstapp/components/activities/db_activities.dart';
import 'package:fstapp/widgets/detail_dialog.dart';
import 'package:fstapp/components/html/rich_html_editor_dialog.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:multi_split_view/multi_split_view.dart';
import 'package:timezone/timezone.dart' as tz;

import 'activities_component_strings.dart';
import 'activity_editor_session.dart';
import 'activity_projection.dart';
import 'activity_table.dart';
import 'volunteer_signup.dart';
import 'volunteer_signup_editor.dart';
import 'volunteer_signup_admin.dart';
import 'activity_visible_rows.dart';
import 'activity_timeline_controller.dart';
import 'constants.dart';
import 'events_panel.dart';
import 'places_panel.dart';
import 'activity_timeline_geometry.dart';
import 'timeline_painter.dart';
import 'timeline_row.dart';
import 'users_panel.dart';
import 'vertical_grid_lines_painter.dart';

typedef VolunteerSessionFactory = VolunteerEditorSession Function(
  int occasionId,
  ActivityConflictPrompt chooseConflict,
  VoidCallback onPublished,
  VoidCallback onWriteFailed,
);

class ActivitiesContent extends StatefulWidget {
  final int occasionId;

  final VolunteerSessionFactory? createSession;

  const ActivitiesContent({super.key, required this.occasionId, this.createSession});

  @override
  _ActivitiesContentState createState() => _ActivitiesContentState();
}

class _ActivitiesContentState extends State<ActivitiesContent>
    with SingleTickerProviderStateMixin {
  var _htmlSave = HtmlSaveCoordinator();
  @override
  Widget build(BuildContext context) => HtmlEditingScope(
      coordinator: _htmlSave,
      child: AbsorbPointer(
          absorbing: _isPublishing, child: _buildHtmlParent(context)));

  late VolunteerEditorSession _session;
  StreamSubscription<AuthState>? _authSubscription;
  int? _visiblePlanGeneration;
  DateTime? _timelineStart, _timelineEnd, _initialTimelineFocus;
  bool get _isPublishing => _session.phase == ActivityEditorPhase.publishing;
  bool get _canEdit => _session.canEdit;
  final _viewport = ActivityTimelineViewport();
  ActivityTimelineGeometry? _cachedGeometry;
  ActivityTimelineGeometry get _geometry {
    final current = _cachedGeometry;
    if (current != null && current.start == _timelineStart &&
        current.end == _timelineEnd && current.scale == _viewport.scale) {
      return current;
    }
    return _cachedGeometry =
        ActivityTimelineGeometry(_timelineStart!, _timelineEnd!, _viewport.scale);
  }
  double _gesturePanOffsetStart = 0.0;
  double _gestureDragStartX = 0.0;
  double _copyStartX = 0;
  int _gestureEpoch = 0;
  final _activeGestureRow = ValueNotifier<ActivityGestureRow?>(null);
  final _activityScroll = ScrollController();
  final _timelineFocus = FocusNode();
  double _scrollbarGestureDragStartX = 0.0;
  double _scrollbarGesturePanOffsetStartValue = 0.0;
  late List<ActivityUserInfoModel> _allUsers;
  late List<ActivityPlaceModel> _allPlaces;
  late List<ActivityEventModel> _allEvents;
  String _userFilter = '';
  String _placeFilter = '';
  String _eventFilter = '';
  final Set<String> _selectedActivities = {};
  late MultiSplitViewController _mainController;
  late MultiSplitViewController _topController;
  ActivityUserInfoModel? _currentlyDraggedUser;
  ActivityModel? _hoveredActivityForPreview;
  ActivityInterval? _dropPreview;
  ActivityAssignmentModel? _copyDragSource;
  ActivityInterval? _copyDragPreview;
  OverlayEntry? _detailOverlayEntry;
  ActivityAssignmentModel? _selectedAssignmentForDetail;
  String _globalTimelineFilter = '';
  final TextEditingController _globalFilterController = TextEditingController();
  ActivityProjection _projection = ActivityProjection(const [], '');
  List<ActivityModel> get _filteredActivities => _projection.visibleActivities;
  int _projectionRevision = -1;
  bool _isTimelineFullscreen = false;
  bool _showActivityTable = false;
  String? _blockedShiftId;
  double _currentViewportWidth = 0;
  static const int kTimelinePaddingDaysBefore = 1;
  static const int kTimelinePaddingDaysAfter = 1;
  bool _isModifierKeyPressedForScroll = false;
  late AnimationController _animationController;
  late Animation<double> _animationX;

  @override
  void initState() {
    super.initState();
    _mainController = MultiSplitViewController(areas: [
      Area(data: 'top', size: 160, min: 100),
      Area(data: 'bottom', flex: 1)
    ]);
    _topController = MultiSplitViewController(areas: [
      Area(data: 'users', flex: 1),
      Area(data: 'places', flex: 1),
      Area(data: 'events', flex: 1)
    ]);
    _allUsers = [];
    _allPlaces = [];
    _allEvents = [];
    _globalFilterController.addListener(() {
      if (_globalFilterController.text != _globalTimelineFilter) {
        setState(() {
          _globalTimelineFilter = _globalFilterController.text;
          _updateFilteredActivities();
        });
      }
    });
    _isModifierKeyPressedForScroll =
        HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed;
    HardwareKeyboard.instance.addHandler(_handleGlobalModifierKey);
    _animationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    );
    _animationController.addListener(() {
      _viewport.offset.value = _animationX.value;
    });
    _startSession();
    if (widget.createSession == null) {
      _authSubscription = Supabase.instance.client.auth.onAuthStateChange.listen((_) {
        if (mounted && !_session.isCurrent) setState(_replaceSession);
      });
    }
  }

  void _startSession() {
    final occasion = widget.occasionId;
    final htmlSave = _htmlSave;
    void published() {
      if (!mounted) return;
      if (_blockedShiftId != null) setState(() => _blockedShiftId = null);
      htmlSave.markSaved();
      ToastHelper.Show(context, ActivitiesComponentStrings.publishedSuccessfully);
    }
    void writeFailed() {
      if (mounted) {
        ToastHelper.Show(context, ActivitiesComponentStrings.toastWriteFailed,
            severity: ToastSeverity.NotOk);
      }
    }
    _session = widget.createSession?.call(
          occasion, _showConflictDialog, published, writeFailed,
        ) ?? VolunteerEditorSession(
          occasionId: occasion,
          currentActor: () => Supabase.instance.client.auth.currentUser?.id,
          read: DbActivities.getEditorSession,
          commands: DbActivities.commands,
          pending: DbActivities.commands.pending,
          resume: DbActivities.commands.resume,
          prepareHtml: (html) =>
              htmlSave.prepare(html, HtmlMediaOwner.occasion(occasion)),
          chooseConflict: _showConflictDialog,
          readyToAutosave: () => !htmlSave.media.hasUnknownUploads,
          onPublished: published,
          onWriteFailed: writeFailed,
          onPublishRejected: (reason, shiftId) {
            if (!mounted) return;
            if (shiftId != null) {
              setState(() {
                _blockedShiftId = shiftId;
                _showActivityTable = true;
              });
            }
            final message = switch (reason) {
              'occupied_volunteer_offer' => 'VolunteerSignup.occupiedEdit'.tr(),
              'volunteer_shift_overlap' => 'VolunteerSignup.overlap'.tr(),
              'invalid_volunteer_offer' => 'VolunteerSignup.invalidOffer'.tr(),
              _ => ActivitiesComponentStrings.toastWriteFailed,
            };
            ToastHelper.Show(context, message, severity: ToastSeverity.NotOk);
          },
        );
    _session.addListener(_sessionChanged);
    final session = _session;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(session, _session)) unawaited(session.open());
    });
  }

  void _replaceSession() {
    _blockedShiftId = null;
    _hideAssignmentDetailOverlay();
    _session.dispose();
    _htmlSave.dispose();
    _htmlSave = HtmlSaveCoordinator();
    _visiblePlanGeneration = null;
    _projectionRevision = -1;
    _clearTimelineGesture();
    _animationController.stop();
    _viewport.offset.value = ActivityConstants.kInitialPanOffset;
    _viewport.scale = ActivityConstants.kInitialScale;
    _startSession();
  }

  @override
  void didUpdateWidget(covariant ActivitiesContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.occasionId != oldWidget.occasionId) _replaceSession();
  }

  void _sessionChanged() {
    if (!mounted) return;
    if (_session.hasPlan) {
      final firstRead = _visiblePlanGeneration == null;
      final planGeneration = _session.planGeneration;
      final replacedPlan = _visiblePlanGeneration != planGeneration;
      if (replacedPlan || !_canEdit) {
        _hideAssignmentDetailOverlay();
        _clearTimelineGesture();
      }
      if (replacedPlan) {
        _selectedActivities.clear();
        _visiblePlanGeneration = planGeneration;
      }
      if (replacedPlan || _timelineStart == null) {
        _allUsers = _session.users;
        _allPlaces = _session.places;
        _allEvents = _session.events;
        _computeTimelineBounds();
      }
      if (_projectionRevision != _session.revision) {
        _updateFilteredActivities();
      }
      if (firstRead || replacedPlan) {
        final session = _session;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !identical(session, _session) ||
              session.planGeneration != planGeneration) return;
          if (firstRead) {
            _performInitialTimelineScroll();
          } else {
            _viewport.offset.value = ActivityTimelineViewport.clampOffset(
                _viewport.offset.value, _currentViewportWidth, _geometry.width);
          }
        });
      }
    }
    setState(() {});
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    _session.dispose();
    _htmlSave.dispose();
    _hideAssignmentDetailOverlay();
    _mainController.dispose();
    _topController.dispose();
    _globalFilterController.dispose();
    _timelineFocus.dispose();
    _activityScroll.dispose();
    _activeGestureRow.dispose();
    _viewport.dispose();
    _animationController.dispose();
    HardwareKeyboard.instance.removeHandler(_handleGlobalModifierKey);
    super.dispose();
  }

  bool _handleGlobalModifierKey(KeyEvent event) {
    final bool newModifierState = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (_isModifierKeyPressedForScroll != newModifierState) {
      if (mounted) {
        setState(() {
          if (_activeGestureRow.value != null) _clearTimelineGesture();
          _isModifierKeyPressedForScroll = newModifierState;
        });
      }
    }
    return false;
  }

  void _undo() => _session.undo();

  void _redo() => _session.redo();

  bool _copyAssignmentsToNewUser(ActivityUserInfoModel targetUser,
      List<ActivityAssignmentModel> assignmentsToCopy) =>
      _session.edit((plan) => plan.copyToUser(targetUser, assignmentsToCopy));

  bool _deleteAssignments(List<ActivityAssignmentModel> items) =>
      _session.edit((plan) => plan.removeAssignments(items));

  bool _changeAssignmentLink(
      ActivityAssignmentModel item, Object target, {required bool add}) {
    final activityId = item.activityId;
    if (activityId == null) return false;
    final changed = _session.edit((plan) =>
        plan.changeLink(activityId, item.id, target, add: add));
    if (changed && _selectedAssignmentForDetail?.id == item.id) {
      _detailOverlayEntry?.markNeedsBuild();
    }
    return changed;
  }

  Future<ActivityConflictChoice?> _showConflictDialog(ActivityConflictReason reason) {
    return showDialog<ActivityConflictChoice>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        title: Text(ActivitiesComponentStrings.dialogTitleUpdateConflict),
        content: Text(switch (reason) {
          ActivityConflictReason.staleDraft => ActivitiesComponentStrings.staleAutosaveConflictMessage,
          ActivityConflictReason.remainingDraft => ActivitiesComponentStrings.remainingDraftMessage,
          ActivityConflictReason.expiredWrite => ActivitiesComponentStrings.expiredWriteMessage,
          ActivityConflictReason.publishedChanged => ActivitiesComponentStrings.conflictMessageDefault,
        }),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ActivityConflictChoice.useDraft),
            child: Text(ActivitiesComponentStrings.buttonContinueWithDraft),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ActivityConflictChoice.usePublished),
            child: Text(
              reason == ActivityConflictReason.staleDraft ||
                      reason == ActivityConflictReason.remainingDraft
                  ? ActivitiesComponentStrings.buttonDiscardDraft
                  : ActivitiesComponentStrings.buttonLoadNewestVersion,
            ),
          ),
        ],
      ),
    );
  }

  void _performInitialTimelineScroll() {
    final focus = _initialTimelineFocus;
    if (focus != null) _shiftTimelineToDateTime(focus);
  }

  void _computeTimelineBounds() {
    DateTime? earliest, latest;
    _initialTimelineFocus = null;

    void include(DateTime? start, DateTime? end) {
      if (start == null) return;
      final focus = _initialTimelineFocus;
      if (focus == null || start.isBefore(focus)) {
        _initialTimelineFocus = start;
      }
      if (end == null) return;
      final lower = earliest;
      if (lower == null || start.isBefore(lower)) earliest = start;
      final upper = latest;
      if (upper == null || end.isAfter(upper)) latest = end;
    }

    for (final event in _allEvents) {
      include(event.startTime, event.endTime);
    }
    for (final activity in _session.activities) {
      for (final shift in activity.assignments ?? const <ActivityAssignmentModel>[]) {
        include(shift.startTime, shift.endTime);
      }
    }

    final start = earliest;
    final end = latest;
    if (start != null && end != null) {
      final zone = TimeHelper.eventTime.location;
      _timelineStart = tz.TZDateTime(
          zone, start.year, start.month, start.day - kTimelinePaddingDaysBefore);
      _timelineEnd = tz.TZDateTime(
          zone, end.year, end.month, end.day + kTimelinePaddingDaysAfter + 1)
          .subtract(const Duration(microseconds: 1));
    } else {
      final now = TimeHelper.now();
      _timelineStart = now.subtract(const Duration(hours: 1));
      _timelineEnd = now.add(const Duration(hours: 1));
    }
  }

  void _shiftTimelineToDateTime(DateTime targetTime) {
    if (_timelineStart == null ||
        _timelineEnd == null ||
        _currentViewportWidth <= 0 ||
        !mounted) {
      return;
    }
    _viewport.offset.value = ActivityTimelineViewport.clampOffset(
        -_geometry.xAt(targetTime), _currentViewportWidth, _geometry.width);
  }

  void _onAddNewActivity() {
    if (!_canEdit) return;
    _hideAssignmentDetailOverlay();
    final newOrder = _session.activities.length;

    // The ActivityModel constructor now automatically generates a client-side UUID.
    final newAct = ActivityModel(
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      title:
          '${ActivitiesComponentStrings.textUntitledActivity} ${newOrder + 1}',
      description: '',
      type: null,
      occasion: widget.occasionId,
      unit: null,
      isHidden: false,
      order: newOrder,
      data: {},
      assignments: [],
    );

    _session.edit((plan) => plan.add(newAct));
  }

  void _zoom(double factor, double viewportWidth) {
    _hideAssignmentDetailOverlay();
    _animationController.stop();
    setState(() {
      if (_activeGestureRow.value != null) _clearTimelineGesture();
      _viewport.zoom(factor, viewportWidth, _geometry);
    });
  }

  void _deleteSelectedActivities() {
    if (!_canEdit) return;
    _hideAssignmentDetailOverlay();
    if (_selectedActivities.isEmpty) return;

    if (_session.edit((plan) => plan.removeActivities(_selectedActivities))) {
      _selectedActivities.clear();
    }
  }

  void _removeRosterAssignments(List<ActivityAssignmentModel> assignments) {
    if (_deleteAssignments(assignments)) _timelineFocus.requestFocus();
  }

  Future<void> _addVolunteerToTerm(
    ActivityModel activity,
    VolunteerParticipantTime time,
  ) async {
    if (!_canEdit || activity.isHidden == true) return;
    final session = _session;
    final revision = session.revision;
    final generation = session.planGeneration;
    final assigned = {
      for (final item
          in activity.assignments ?? const <ActivityAssignmentModel>[])
        if (item.startTime?.isAtSameMomentAs(time.start) == true &&
            item.endTime?.isAtSameMomentAs(time.end) == true)
          item.userInfo ?? item.user?.id,
    };
    final user = await showActivityUserPicker(
      context,
      [
        for (final user in _allUsers)
          if (user.id != null && !assigned.contains(user.id)) user,
      ],
      title: 'VolunteerSignup.addParticipant'.tr(),
      emptyMessage: 'VolunteerSignup.noMatchingParticipants'.tr(),
      searchDelay: const Duration(milliseconds: 180),
    );
    if (!mounted ||
        user == null ||
        !identical(session, _session) ||
        !_canEdit ||
        session.revision != revision ||
        session.planGeneration != generation)
      return;
    if (session.edit(
      (plan) => plan.assign(activity.id, user, time.start, time.end),
    )) {
      _timelineFocus.requestFocus();
    }
  }

  Future<void> _editRosterTime(
    ActivityModel activity,
    List<ActivityAssignmentModel> assignments,
    VolunteerParticipantTime time,
  ) async {
    if (!_canEdit || activity.isHidden == true || assignments.isEmpty) return;
    final session = _session;
    final revision = session.revision;
    final generation = session.planGeneration;
    bool isCurrent() => mounted && identical(session, _session) &&
        session.canEdit && session.revision == revision &&
        session.planGeneration == generation;

    final updated = await showVolunteerAssignmentTime(context, time);
    if (!isCurrent() || updated == null) return;
    if (session.edit((plan) {
      var changed = false;
      for (final assignment in assignments) {
        if (plan.retime(activity.id, assignment.id, updated.start, updated.end)) {
          changed = true;
        }
      }
      return changed;
    })) {
      _timelineFocus.requestFocus();
    }
  }

  Future<void> _addSignupOffer(ActivityModel activity) async {
    if (!_canEdit || activity.isHidden == true) return;
    final session = _session;
    final revision = session.revision;
    final generation = session.planGeneration;
    final signup = await showAddVolunteerOffer(context, activity, _allPlaces);
    if (!mounted || signup == null || !identical(session, _session) ||
        session.revision != revision || session.planGeneration != generation) return;
    if (session.edit((plan) => plan.configureSignup(
        activity.id, activity.title ?? '', activity.type ?? '', signup))) {
      _timelineFocus.requestFocus();
    }
  }

  Future<void> _showSignupEditor(ActivityModel activity, {String? shiftId}) async {
    final session = _session;
    final generation = session.planGeneration;
    final revision = session.revision;
    final result = await showDialog<ActivitySignupEdit>(
      context: context,
      builder: (_) => VolunteerSignupEditor(
        activity: activity, places: _allPlaces, initialShiftId: shiftId,
      ),
    );
    if (!mounted || result == null || !identical(session, _session) ||
        session.planGeneration != generation || session.revision != revision) return;
    if (session.edit((plan) => plan.configureSignup(
        activity.id, result.title, result.type, result.signup))) {
      _timelineFocus.requestFocus();
    }
  }

  Future<void> _showRenameDialog(ActivityModel a) async {
    _hideAssignmentDetailOverlay();
    final session = _session;
    final planGeneration = session.planGeneration;
    final controller = TextEditingController(text: a.title);
    final isDark = ActivityConstants.isDarkMode(context);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        backgroundColor: isDark ? Colors.grey[800] : Colors.white,
        titleTextStyle: TextStyle(color: isDark ? Colors.white : Colors.black),
        contentTextStyle:
            TextStyle(color: isDark ? Colors.white70 : Colors.black87),
        title: Text(ActivitiesComponentStrings.dialogRenameActivity),
        content: TextField(
            controller: controller,
            autofocus: true,
            style: TextStyle(color: isDark ? Colors.white : Colors.black),
            decoration: InputDecoration(
                labelText: ActivitiesComponentStrings.labelTitle,
                labelStyle: TextStyle(
                    color: isDark ? Colors.white70 : Colors.black54))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ActivitiesComponentStrings.buttonCancel,
                  style:
                      TextStyle(color: Theme.of(ctx).colorScheme.secondary))),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: Text(ActivitiesComponentStrings.buttonOK)),
        ],
      ),
    );
    if (result != null && session.planGeneration == planGeneration) {
      session.edit((plan) => plan.rename(a.id, result.trim()));
    }
  }

  Duration _getSnappedDragDuration() {
    const double baseDurationHours = 4.0;
    const double minDurationHours = 0.25;
    final double constant = baseDurationHours * ActivityConstants.kInitialScale;
    double calculatedHours = constant / _viewport.scale;
    calculatedHours =
        calculatedHours.clamp(minDurationHours, baseDurationHours);
    Duration calculatedDuration =
        Duration(minutes: (calculatedHours * 60).round());
    final Duration snapInterval = _geometry.snapStep;
    if (snapInterval.inSeconds > 0) {
      final int numSnapIntervals =
          (calculatedDuration.inSeconds / snapInterval.inSeconds).round();
      calculatedDuration =
          Duration(seconds: numSnapIntervals * snapInterval.inSeconds);
    }
    if (calculatedDuration < ActivityConstants.kMinTimeLength) {
      return ActivityConstants.kMinTimeLength;
    }
    return calculatedDuration;
  }

  ActivityInterval _projectDrop(Offset globalOffset) {
    final renderBox = context.findRenderObject()! as RenderBox;
    final local = renderBox.globalToLocal(globalOffset);
    final x = local.dx - ActivityConstants.kTimelineLabelWidth - _viewport.offset.value;
    return _geometry.place(_geometry.timeAt(x), _getSnappedDragDuration());
  }

  void _hideAssignmentDetailOverlay() {
    if (_detailOverlayEntry != null) {
      _detailOverlayEntry!.remove();
      _detailOverlayEntry = null;
      _selectedAssignmentForDetail = null;
    }
  }

  void _deleteAssignment(ActivityAssignmentModel assignmentToDelete) {
    if (!_canEdit) return;
    _deleteAssignments([assignmentToDelete]);
    _hideAssignmentDetailOverlay();
  }

  Future<void> _showHistoryDialog() async {
    final session = _session;
    final historyItems = await DbActivities.listActivityHistory(session.occasionId);
    if (!mounted || !session.isCurrent) return;

    showDialog(
      context: context,
      builder: (ctx) {
        final isDark = ActivityConstants.isDarkMode(ctx);
        return AppAlertDialog(
          title: Text(ActivitiesComponentStrings.dialogTitleVersionHistory),
          backgroundColor: isDark ? Colors.grey[800] : Colors.white,
          titleTextStyle:
              TextStyle(color: isDark ? Colors.white : Colors.black),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView.builder(
              itemCount: historyItems.length,
              itemBuilder: (context, index) {
                final item = historyItems[index];
                final isAutosave = item.historyType == 'AUTOSAVE';
                final formattedDate =
                    DateFormat.yMMMd(context.locale.toString())
                        .add_jms()
                        .format(item.createdAt.toLocal());

                final typeString = isAutosave
                    ? ActivitiesComponentStrings.textAutosavedDraft
                    : ActivitiesComponentStrings.textPublishedVersion;

                // Define a unique icon and color based on the history type for clear visual differentiation.
                final IconData versionIcon;
                final Color versionColor;
                if (isAutosave) {
                  versionIcon =
                      Icons.history_toggle_off; // Icon for an in-progress draft
                  versionColor =
                      isDark ? Colors.orange.shade300 : Colors.orange.shade700;
                } else {
                  // Published
                  versionIcon = Icons
                      .publish_outlined; // Icon for a finalized, published version
                  versionColor =
                      isDark ? Colors.green.shade300 : Colors.green.shade600;
                }

                return ListTile(
                  // Add the leading icon to the list tile.
                  leading: Icon(versionIcon, color: versionColor),
                  title: Text(
                    ActivitiesComponentStrings.historyLabel(
                        typeString, item.userFullName),
                    style: TextStyle(
                        fontSize: 14,
                        color: isDark ? Colors.white : Colors.black),
                  ),
                  subtitle: Text(
                    formattedDate,
                    style: TextStyle(
                        fontSize: 12,
                        color: isDark ? Colors.white70 : Colors.black54),
                  ),
                  trailing: TextButton(
                    child: Text(ActivitiesComponentStrings.buttonRestore),
                    onPressed: () async {
                      if (!session.canEdit) return;
                      Navigator.of(ctx).pop();
                      await session.restoreHistory(() =>
                          DbActivities.getActivityHistoryVersion(item.id));
                    },
                  ),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(ActivitiesComponentStrings.buttonClose),
            ),
          ],
        );
      },
    );
  }

  Widget _buildAssignmentDetailContent() {
    if (_selectedAssignmentForDetail == null) return const SizedBox.shrink();
    final assignment = _selectedAssignmentForDetail!;
    final isDark = ActivityConstants.isDarkMode(context);
    String formatTime(DateTime time) {
      return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    }

    final textColor = isDark ? Colors.white : Colors.black87;
    final chipTextColor = isDark ? Colors.white : Colors.black87;
    final chipBackgroundColor =
        isDark ? Colors.grey[700] : Colors.blueGrey[200];
    final chipDeleteIconColor = isDark ? Colors.white70 : Colors.black54;
    return StatefulBuilder(
      builder: (BuildContext context, StateSetter setStateInPopup) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 4.0, right: 8.0),
                    child: Text(
                      assignment.user!.toFullNameString(),
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: textColor),
                    ),
                  ),
                ),
                Tooltip(
                  message: ActivitiesComponentStrings.tooltipDeleteAssignment,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 120),
                    child: SizedBox(
                      height: 24,
                      child: TextButton(
                        onPressed: () => _deleteAssignment(assignment),
                        style: TextButton.styleFrom(
                            foregroundColor: Colors.redAccent,
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(30, 20),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.delete_outline, size: 14),
                            const SizedBox(width: 2),
                            Flexible(
                              child: Text(ActivitiesComponentStrings.menuDelete,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 10)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (assignment.startTime != null && assignment.endTime != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8.0),
                child: Text(
                  '${formatTime(assignment.startTime!)} – ${formatTime(assignment.endTime!)}',
                  style: TextStyle(
                      fontSize: 12, color: textColor.withOpacity(0.8)),
                ),
              ),
            if (assignment.places.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.symmetric(vertical: 4.0),
                child: Text(ActivitiesComponentStrings.labelPlaces,
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                        color: textColor)),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: assignment.places
                    .map((place) => Chip(
                          avatar: Icon(Icons.location_pin,
                              size: 14, color: chipTextColor),
                          label: Text(
                              place.title ??
                                  ActivitiesComponentStrings.textUnnamedPlace,
                              style: TextStyle(
                                  color: chipTextColor, fontSize: 11)),
                          padding:
                              EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          backgroundColor: chipBackgroundColor,
                          onDeleted: () {
                            _changeAssignmentLink(assignment, place, add: false);
                            setStateInPopup(() {});
                          },
                          deleteIconColor: chipDeleteIconColor,
                          deleteButtonTooltipMessage:
                              ActivitiesComponentStrings.tooltipRemovePlace,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ))
                    .toList(),
              ),
            ],
            if (assignment.places.isNotEmpty && assignment.events.isNotEmpty)
              const SizedBox(height: 8),
            if (assignment.events.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.symmetric(vertical: 4.0),
                child: Text(ActivitiesComponentStrings.labelEvents,
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                        color: textColor)),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: assignment.events
                    .map((event) => Chip(
                          avatar:
                              Icon(Icons.event, size: 14, color: chipTextColor),
                          label: Text(
                              event.title ??
                                  ActivitiesComponentStrings.textUnnamedEvent,
                              style: TextStyle(
                                  color: chipTextColor, fontSize: 11)),
                          padding:
                              EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          backgroundColor:
                              isDark ? Colors.grey[600] : Colors.orange[200],
                          onDeleted: () {
                            _changeAssignmentLink(assignment, event, add: false);
                            setStateInPopup(() {});
                          },
                          deleteIconColor: chipDeleteIconColor,
                          deleteButtonTooltipMessage:
                              ActivitiesComponentStrings.tooltipRemoveEvent,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ))
                    .toList(),
              ),
            ],
            if ((assignment.places.isEmpty) && (assignment.events.isEmpty))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8.0),
                child: Text(ActivitiesComponentStrings.textNoItemsAssigned,
                    style: TextStyle(
                        fontStyle: FontStyle.italic,
                        color: textColor.withOpacity(0.6),
                        fontSize: 11)),
              ),
          ],
        );
      },
    );
  }

// In _ActivitiesContentState class

  void _showAssignmentDetailOverlay(
      ActivityAssignmentModel assignment, Offset globalTapPosition) {
    _hideAssignmentDetailOverlay();
    _selectedAssignmentForDetail = assignment;
    final isDark = ActivityConstants.isDarkMode(context);

    // Use the root overlay
    final overlay = Overlay.of(context);
    final screenSize = MediaQuery.of(context).size;

    // Correct coordinate mapping for nested scrollviews or tabviews
    final RenderBox overlayRenderBox =
        overlay.context.findRenderObject() as RenderBox;
    final Offset localTapPosition =
        overlayRenderBox.globalToLocal(globalTapPosition);
    var realHeightAddition = ActivityConstants.realHeightAddition;

    _detailOverlayEntry = OverlayEntry(
      builder: (context) {
        double left = localTapPosition.dx + 15;
        double top = localTapPosition.dy + 15;
        const double popupWidth = 280.0;
        const double popupMaxHeight = 350.0;

        // Prevent the popup from rendering off the right side of the screen
        if (left + popupWidth > screenSize.width) {
          left = screenSize.width - popupWidth - 10;
        }

        // Prevent the popup from rendering off the bottom of the screen
        if (top + popupMaxHeight > screenSize.height + realHeightAddition) {
          top = (screenSize.height + realHeightAddition) - popupMaxHeight - 10;
        }

        // Prevent rendering off the left or top edges
        if (left < 10) left = 10;
        if (top < 10) top = 10;

        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                onTap: _hideAssignmentDetailOverlay,
                behavior: HitTestBehavior.opaque,
                child: Container(color: Colors.transparent),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              child: Container(
                width: popupWidth,
                constraints: const BoxConstraints(maxHeight: popupMaxHeight),
                child: Material(
                  elevation: 4.0,
                  color: isDark ? Colors.grey[850] : Colors.white,
                  borderRadius: BorderRadius.circular(10),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(12.0),
                    child: _buildAssignmentDetailContent(),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );

    overlay.insert(_detailOverlayEntry!);
  }

  void _updateFilteredActivities() {
    _projection = ActivityProjection(_session.activities, _globalTimelineFilter);
    _projectionRevision = _session.revision;
    _selectedActivities.retainAll(_filteredActivities.map((a) => a.id));
    final detail = _selectedAssignmentForDetail;
    if (detail != null &&
        !(_projection.rows[detail.activityId]?.any(
              (row) => row.any((item) => item.id == detail.id)) ?? false)) {
      _hideAssignmentDetailOverlay();
    }

  }

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent) {
      if (FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<EditableText>() != null &&
          event.logicalKey != LogicalKeyboardKey.escape) {
        return KeyEventResult.ignored;
      }
      final isControl = HardwareKeyboard.instance.isControlPressed;
      final isMeta = HardwareKeyboard.instance.isMetaPressed;
      final isShift = HardwareKeyboard.instance.isShiftPressed;
      if ((isControl || isMeta) &&
          event.logicalKey == LogicalKeyboardKey.keyZ) {
        if (isShift) {
          _redo();
        } else {
          _undo();
        }
        return KeyEventResult.handled;
      }
      if ((isControl && event.logicalKey == LogicalKeyboardKey.keyY) ||
          (isMeta && isShift && event.logicalKey == LogicalKeyboardKey.keyZ)) {
        _redo();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.delete &&
          _selectedActivities.isNotEmpty) {
        _deleteSelectedActivities();
        return KeyEventResult.handled;
      } else if (event.logicalKey == LogicalKeyboardKey.escape) {
        if (_activeGestureRow.value != null || _copyDragSource != null ||
            _currentlyDraggedUser != null) {
          setState(_clearTimelineGesture);
          return KeyEventResult.handled;
        }
        if (_detailOverlayEntry != null) {
          _hideAssignmentDetailOverlay();
          return KeyEventResult.handled;
        } else if (_isTimelineFullscreen) {
          setState(() => _isTimelineFullscreen = false);
          return KeyEventResult.handled;
        } else if (_selectedActivities.isNotEmpty) {
          setState(_selectedActivities.clear);
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
  }

  void _clearTimelineGesture() {
    _gestureEpoch++;
    _activeGestureRow.value = null;
    _copyDragSource = null;
    _copyDragPreview = null;
    _currentlyDraggedUser = null;
    _hoveredActivityForPreview = null;
    _dropPreview = null;
  }

  void _handleUserDragStarted(ActivityUserInfoModel user) {
    _hideAssignmentDetailOverlay();
    setState(() => _currentlyDraggedUser = user);
  }

  void _handleUserDragEnd() {
    setState(() {
      _currentlyDraggedUser = null;
      _hoveredActivityForPreview = null;
      _dropPreview = null;
    });
  }

  void _showActivityDescriptionEditor(ActivityModel activity) {
    final session = _session;
    final planGeneration = session.planGeneration;
    RichHtmlEditorDialog.show(context,
            initialHtml: activity.description,
            loadHtml: () async => activity.description,
            owner: HtmlMediaOwner.occasion(widget.occasionId),
            coordinator: _htmlSave)
        .then((value) {
      if (value != null && session.planGeneration == planGeneration) {
        session.edit((plan) => plan.describe(activity.id, value));
      }
    });
  }

  Widget _buildHtmlParent(BuildContext context) {
    if (!_session.hasPlan || _timelineStart == null || _timelineEnd == null) {
      if (_session.needsRead) {
        return Center(
          child: TextButton(
            onPressed: _session.phase == ActivityEditorPhase.editing
                ? _session.retryRead
                : null,
            child: Text(CommonStrings.refresh),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    final isDarkTheme = ActivityConstants.isDarkMode(context);
    final session = _session;
    final planGeneration = session.planGeneration;
    final projection = _projection;
    bool samePlan() => session.canEdit && session.planGeneration == planGeneration;
    final timelineController = ActivityTimelineController(
      allUsers: _allUsers,
      allPlaces: _allPlaces,
      allEvents: _allEvents,
      planChanges: session,
      readProjection: () => identical(session, _session) ? _projection : projection,
      userFilter: _userFilter,
      placeFilter: _placeFilter,
      eventFilter: _eventFilter,
      onUserFilterChanged: (v) => setState(() => _userFilter = v),
      onPlaceFilterChanged: (v) => setState(() => _placeFilter = v),
      onEventFilterChanged: (v) => setState(() => _eventFilter = v),
      onUserDragStarted: _handleUserDragStarted,
      onUserDragEnd: _handleUserDragEnd,
      onCopyAssignments: (user, items) => samePlan() && _copyAssignmentsToNewUser(user, items),
      onDeleteAssignments: (items) => samePlan() && _deleteAssignments(items),
      onRemoveLinkFromAssignment: (item, target) =>
          samePlan() && _changeAssignmentLink(item, target, add: false),
      hideAssignmentDetailOverlay: _hideAssignmentDetailOverlay,
      isDark: isDarkTheme,
    );
    Widget mainContent;
    if (_isTimelineFullscreen || _showActivityTable) {
      mainContent = Column(
        children: [
          Expanded(child: _buildTimelineArea()),
        ],
      );
    } else {
      mainContent = MultiSplitView(
        controller: _mainController,
        axis: Axis.vertical,
        pushDividers: true,
        builder: (context, area) {
          if (area.data == 'top') {
            return MultiSplitView(
                controller: _topController,
                axis: Axis.horizontal,
                pushDividers: true,
                builder: (context, subArea) {
                  switch (subArea.data) {
                    case 'users':
                      return UsersPanel(controller: timelineController);
                    case 'places':
                      return PlacesPanel(controller: timelineController);
                    case 'events':
                      return EventsPanel(controller: timelineController);
                    default:
                      return const SizedBox();
                  }
                });
          } else {
            return _buildTimelineArea();
          }
        },
      );
    }
    return SafeArea(
      child: Focus(
        focusNode: _timelineFocus,
        autofocus: true,
        onKeyEvent: (_, KeyEvent event) => _handleKeyEvent(event),
        child: MultiSplitViewTheme(
          data: MultiSplitViewThemeData(
              dividerThickness: _isTimelineFullscreen ? 0 : 8,
              dividerPainter: _isTimelineFullscreen
                  ? null
                  : DividerPainters.background(
                      color: isDarkTheme ? Colors.black54 : Colors.black12,
                      highlightedColor:
                          isDarkTheme ? Colors.black87 : Colors.black38)),
          child: mainContent,
        ),
      ),
    );
  }

  Widget _buildTimelineArea() {
    final isDark = ActivityConstants.isDarkMode(context);
    return LayoutBuilder(builder: (ctx, constraints) {
      final vpWidth = constraints.maxWidth;
      if (vpWidth <= 0) return const SizedBox.shrink();
      if (_currentViewportWidth != vpWidth) {
        _currentViewportWidth = vpWidth;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _timelineStart == null) return;
          _animationController.stop();
          _viewport.offset.value = ActivityTimelineViewport.clampOffset(
              _viewport.offset.value, _currentViewportWidth, _geometry.width);
        });
      }
      final geometry = _geometry;
      final timelineWidth = geometry.width;
      final visibleWidth = ActivityTimelineViewport.contentWidth(vpWidth);
      final isScrollable = timelineWidth > visibleWidth;

      // Logic to determine button state and tooltip message
      final canPublish = _session.canPublish;
      String publishTooltip;
      if (_isPublishing) {
        publishTooltip = ActivitiesComponentStrings.textPublishing;
      } else if (canPublish) {
        publishTooltip = ActivitiesComponentStrings.tooltipClickToPublish;
      } else {
        publishTooltip = ActivitiesComponentStrings.textEverythingIsPublished;
      }

      final textScale = MediaQuery.textScalerOf(context);
      final compactTable =
          _showActivityTable && vpWidth < textScale.scale(540);
      Widget tableWidth(Widget child) =>
          _showActivityTable ? VolunteerTableContent(child: child) : child;
      Widget header(List<Widget> children) => compactTable
          ? Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              runSpacing: 4,
              children: children,
            )
          : Row(children: children);
      Widget searchBar(Widget search, List<Widget> actions) {
        final controls = Wrap(children: actions);
        return compactTable
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  search,
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: controls,
                  ),
                ],
              )
            : Row(
                children: [
                  Expanded(child: search),
                  const SizedBox(width: 10),
                  controls,
                ],
              );
      }

      return GestureDetector(
        onTap: _hideAssignmentDetailOverlay,
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (d) {
          _gestureDragStartX = d.globalPosition.dx;
          _gesturePanOffsetStart = _viewport.offset.value;
          _hideAssignmentDetailOverlay();
          _animationController.stop();
        },
        onHorizontalDragUpdate: (d) {
          final dx = d.globalPosition.dx - _gestureDragStartX;
          _viewport.offset.value = ActivityTimelineViewport.clampOffset(
              _gesturePanOffsetStart + dx, vpWidth, timelineWidth);
        },
        onHorizontalDragEnd: (d) {
          if (d.primaryVelocity != null && d.primaryVelocity!.abs() > 100) {
            final double start = _viewport.offset.value;
            final end = ActivityTimelineViewport.clampOffset(
                start + d.primaryVelocity! * 0.1, vpWidth, timelineWidth);
            _animationX = Tween<double>(begin: start, end: end).animate(
                CurvedAnimation(
                    parent: _animationController, curve: Curves.easeOutQuad));
            _animationController.reset();
            _animationController.forward();
          }
        },
        child: Listener(
          onPointerSignal: (pointerSignal) {
            if (pointerSignal is PointerScrollEvent) {
              final bool canZoom = HardwareKeyboard.instance.isControlPressed ||
                  HardwareKeyboard.instance.isMetaPressed;
              if (canZoom) {
                _hideAssignmentDetailOverlay();
                if (pointerSignal.scrollDelta.dy < 0) {
                  _zoom(ActivityConstants.kScaleFactor, vpWidth);
                } else if (pointerSignal.scrollDelta.dy > 0) {
                  _zoom(1 / ActivityConstants.kScaleFactor, vpWidth);
                }
              } else {
                _animationController.stop();
                _viewport.offset.value = ActivityTimelineViewport.clampOffset(
                    _viewport.offset.value - pointerSignal.scrollDelta.dx, vpWidth, timelineWidth);
              }
            }
          },
          child: Column(children: [
            tableWidth(Padding(
              padding: const EdgeInsets.only(
                  left: 16.0, right: 16.0, top: 8.0, bottom: 4.0),
              child: header([
                if (!_isTimelineFullscreen)
                  IconButton(
                    icon: const Icon(Icons.add_circle_outline),
                    color: isDark ? Colors.white70 : Colors.black54,
                    iconSize: 20,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    tooltip: ActivitiesComponentStrings.tooltipAddNewActivity,
                    onPressed: _onAddNewActivity,
                  ),
                if (!_isTimelineFullscreen) ...[
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.textScalerOf(context).scale(205),
                    ),
                    child: SegmentedButton<bool>(
                      style: const ButtonStyle(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity(horizontal: -2, vertical: -3),
                        padding: WidgetStatePropertyAll(
                          EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        ),
                        textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
                      ),
                      showSelectedIcon: false,
                      segments: [
                        for (final (isTable, icon, key) in const [
                          (false, Icons.timeline, 'VolunteerSignup.timeline'),
                          (true, Icons.table_rows_outlined, 'VolunteerSignup.table'),
                        ])
                          ButtonSegment(
                            value: isTable,
                            tooltip: key.tr(),
                            label: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(icon, size: 14),
                                if (vpWidth >= 540 && !compactTable) ...[
                                  const SizedBox(width: 5),
                                  Flexible(
                                    child: Text(
                                      key.tr(),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                      ],
                      selected: {_showActivityTable},
                      onSelectionChanged: (value) {
                        _hideAssignmentDetailOverlay();
                        _animationController.stop();
                        setState(() {
                          _clearTimelineGesture();
                          _showActivityTable = value.single;
                        });
                      },
                    ),
                  ),
                  if (!compactTable) const Spacer(),
                ] else if (compactTable)
                  Text('VolunteerSignup.table'.tr())
                else
                  Expanded(
                    child: Text(
                      _showActivityTable
                          ? 'VolunteerSignup.table'.tr()
                          : ActivitiesComponentStrings.titleActivitiesTimeline,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w500,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                  ),
                AnimatedOpacity(
                  opacity: _session.isSaved ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 500),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8.0),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Tooltip(
                          message: _session.isSaved && vpWidth < 540
                              ? ActivitiesComponentStrings.textAutosaved
                              : '',
                          child: const Icon(Icons.check_circle_outline,
                              size: 12, color: Colors.green),
                        ),
                        if (vpWidth >= 540 && !compactTable) ...[
                          const SizedBox(width: 6),
                          Text(
                            ActivitiesComponentStrings.textAutosaved,
                            style: TextStyle(
                              fontSize: 11,
                              fontStyle: FontStyle.italic,
                              color: isDark ? Colors.white54 : Colors.black54,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (_session.needsRead)
                  TextButton(
                    onPressed: _session.phase == ActivityEditorPhase.editing
                        ? _session.retryRead
                        : null,
                    child: Text(CommonStrings.refresh),
                  ),
                if (_session.hasPendingWrite ||
                    (_session.draftSaveFailed && !_session.needsRead))
                  TextButton(
                    onPressed: _session.phase == ActivityEditorPhase.editing
                        ? _session.retry
                        : null,
                    child: Text(_session.hasPendingPublish
                        ? ActivitiesComponentStrings.buttonRetryPublish
                        : CommonStrings.retry),
                  ),
                if (!_isTimelineFullscreen)
                  Tooltip(
                    message: publishTooltip,
                    child: ElevatedButton.icon(
                      icon: _isPublishing
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color:
                                      isDark ? Colors.black : Colors.white))
                          : Icon(Icons.publish_outlined, size: 14),
                      label: Text(ActivitiesComponentStrings.buttonPublish,
                          style: TextStyle(fontSize: 11)),
                      style: ElevatedButton.styleFrom(
                          backgroundColor: Theme.of(context).primaryColor,
                          foregroundColor:
                              ActivityConstants.isDarkMode(context)
                                  ? Colors.black
                                  : Colors.white,
                          padding: EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          minimumSize: Size(60, 30)),
                      onPressed: canPublish
                          ? () => _session.publish(() => confirmHtmlUploadRetry(
                                context,
                                _htmlSave.media,
                              ))
                          : null,
                    ),
                  ),
              ]),
            )),
            tableWidth(Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: searchBar(
                TextField(
                  controller: _globalFilterController,
                  style: TextStyle(
                      fontSize: 12,
                      color: isDark ? Colors.white : Colors.black),
                  decoration: InputDecoration(
                    hintText: ActivitiesComponentStrings.hintGlobalFilter,
                    hintStyle: TextStyle(
                        fontSize: 12,
                        color: isDark ? Colors.white54 : Colors.black54),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        vertical: 6.0, horizontal: 8.0),
                    prefixIcon: Icon(Icons.search,
                        size: 14,
                        color: isDark ? Colors.white54 : Colors.black54),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                          color: isDark
                              ? Colors.grey.shade700
                              : Colors.grey.shade400,
                          width: 0.5),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                          color: isDark
                              ? Colors.grey.shade700
                              : Colors.grey.shade400,
                          width: 0.5),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                          color: Theme.of(context).primaryColor, width: 1),
                    ),
                    suffixIcon: _globalTimelineFilter.isNotEmpty
                        ? IconButton(
                            icon: Icon(Icons.clear,
                                size: 14,
                                color:
                                    isDark ? Colors.white54 : Colors.black54),
                            padding: EdgeInsets.zero,
                            constraints: BoxConstraints(),
                            onPressed: () {
                              _globalFilterController.clear();
                            },
                          )
                        : null,
                  ),
                ),
                [
                  IconButton(
                    icon: Icon(_isTimelineFullscreen
                        ? Icons.fullscreen_exit
                        : Icons.fullscreen),
                    iconSize: 20,
                    splashRadius: 20,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    tooltip: _isTimelineFullscreen
                        ? ActivitiesComponentStrings.tooltipExitFullscreen
                        : ActivitiesComponentStrings.tooltipEnterFullscreen,
                    color: isDark ? Colors.white70 : Colors.black54,
                    onPressed: () {
                      setState(() {
                        _isTimelineFullscreen = !_isTimelineFullscreen;
                        if (!_isTimelineFullscreen &&
                            _mainController.areas.first.size != 160) {
                          _mainController.areas.first.size = 160;
                        }
                      });
                    },
                  ),
                  IconButton(
                      icon: const Icon(Icons.history),
                      tooltip: ActivitiesComponentStrings.tooltipVersionHistory,
                      splashRadius: 20,
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: _showHistoryDialog,
                      color: isDark ? Colors.white70 : Colors.black54),
                  IconButton(
                      icon: const Icon(Icons.undo),
                      tooltip: ActivitiesComponentStrings.tooltipUndo,
                      splashRadius: 20,
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: _session.canUndo ? _undo : null,
                      color: isDark ? Colors.white70 : Colors.black54),
                  IconButton(
                      icon: const Icon(Icons.redo),
                      tooltip: ActivitiesComponentStrings.tooltipRedo,
                      splashRadius: 20,
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: _session.canRedo ? _redo : null,
                      color: isDark ? Colors.white70 : Colors.black54),
                  if (!_showActivityTable)
                    IconButton(
                      icon: const Icon(Icons.zoom_in),
                      tooltip: ActivitiesComponentStrings.tooltipZoomIn,
                      splashRadius: 20,
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: () => _zoom(ActivityConstants.kScaleFactor, vpWidth),
                      color: isDark ? Colors.white70 : Colors.black54),
                  if (!_showActivityTable)
                    IconButton(
                      icon: const Icon(Icons.zoom_out),
                      tooltip: ActivitiesComponentStrings.tooltipZoomOut,
                      splashRadius: 20,
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      onPressed: () => _zoom(1 / ActivityConstants.kScaleFactor, vpWidth),
                      color: isDark ? Colors.white70 : Colors.black54),
                ],
              ),
            )),
            if (_showActivityTable)
              Expanded(
                child: widget.createSession != null
                    ? ActivityTable(
                        activities: _session.activities, places: _allPlaces,
                        query: _globalTimelineFilter,
                        onEdit: _canEdit ? _showSignupEditor : null,
                        onAddOffer: _canEdit ? _addSignupOffer : null,
                        onAddParticipant: _canEdit ? _addVolunteerToTerm : null,
                        onRemoveAssignments: _canEdit ? _removeRosterAssignments : null,
                        onEditTime: _canEdit ? _editRosterTime : null,
                        onEditOffer: _canEdit
                            ? (activity, shiftId) => _showSignupEditor(activity, shiftId: shiftId)
                            : null,
                      )
                    : VolunteerSignupAdmin(
                        key: ValueKey(widget.occasionId),
                        occasionId: widget.occasionId,
                        publicationId: _session.latestPublishId,
                        blockedShiftId: _blockedShiftId,
                        dismissBlockedShift: () => setState(() => _blockedShiftId = null),
                        activities: _session.activities,
                        query: _globalTimelineFilter,
                        places: _allPlaces,
                        onEdit: _canEdit ? _showSignupEditor : null,
                        onAddOffer: _canEdit ? _addSignupOffer : null,
                        onAddParticipant: _canEdit ? _addVolunteerToTerm : null,
                        onRemoveAssignments: _canEdit ? _removeRosterAssignments : null,
                        onEditTime: _canEdit ? _editRosterTime : null,
                        onEditOffer: _canEdit
                            ? (activity, shiftId) => _showSignupEditor(activity, shiftId: shiftId)
                            : null,
                      ),
              )
            else ...[
            SizedBox(
              height: ActivityConstants.kTotalTimelineRulerHeightConstant,
              child: Row(children: [
                const SizedBox(width: ActivityConstants.kTimelineLabelWidth),
                Expanded(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: TimelinePainter(
                        geometry: geometry,
                        time: TimeHelper.eventTime,
                        pan: _viewport.offset,
                        isDarkMode: isDark,
                        weekdays: ActivitiesComponentStrings.getWeekdayAbbreviations(
                            context.locale.languageCode),
                        dateHeaderHeight: ActivityConstants.kDateHeaderHeightConstant,
                        timeTickAreaHeight: ActivityConstants.kTimeTickAreaHeightConstant,
                      ),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              ]),
            ),
            Expanded(
              child: Container(
                color: isDark ? Colors.grey[900] : Colors.white,
                child: _filteredActivities.isEmpty &&
                        _globalTimelineFilter.isNotEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16.0),
                          child: Text(
                            ActivitiesComponentStrings.textNoFilterMatch,
                            style: TextStyle(
                                color: isDark
                                    ? Colors.grey[400]
                                    : Colors.grey[600],
                                fontSize: 14),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : _session.activities.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(16.0),
                              child: Text(
                                ActivitiesComponentStrings
                                        .textNoActivitiesAvailable +
                                    (!_isTimelineFullscreen
                                        ? " ${ActivitiesComponentStrings.textClickPlusToAddOne}"
                                        : ""),
                                style: TextStyle(
                                    color: isDark
                                        ? Colors.grey[400]
                                        : Colors.grey[600],
                                    fontSize: 14),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          )
                        : ReorderableListView.builder(
                            scrollController: _activityScroll,
                            proxyDecorator: _decorateReorderProxy,
                            physics: _isModifierKeyPressedForScroll
                                ? NeverScrollableScrollPhysics()
                                : null,
                            buildDefaultDragHandles: false,
                            itemCount: _filteredActivities.length,
                            onReorderStart: (_) =>
                                _hideAssignmentDetailOverlay(),
                            onReorder: (oldI, newI) {
                              if (!_canEdit) return;
                              _hideAssignmentDetailOverlay();
                              final target = newI > oldI ? newI - 1 : newI;
                              if (oldI >= _filteredActivities.length ||
                                  target < 0 || target >= _filteredActivities.length) return;
                              final item = _filteredActivities[oldI];
                              final anchor = _filteredActivities[target];
                              _session.edit((plan) =>
                                  plan.reorder(item.id, anchor.id, after: target > oldI));
                            },
                            itemBuilder: (context, index) =>
                                _buildActivityWithAssignments(
                                    _filteredActivities[index],
                                    timelineWidth,
                                    vpWidth,
                                    index),
                          ),
              ),
            ),
            if (isScrollable)
              Container(
                height: 10,
                margin: EdgeInsets.only(
                    left: ActivityConstants.kTimelineLabelWidth + 2,
                    right: 2,
                    top: 4,
                    bottom: 2),
                child: LayoutBuilder(
                  builder: (context, scrollbarConstraints) {
                    final double trackWidth = scrollbarConstraints.maxWidth;
                    final double visibleContentWidth =
                        vpWidth - ActivityConstants.kTimelineLabelWidth;
                    final double contentRatio = timelineWidth > 0
                        ? visibleContentWidth / timelineWidth
                        : 1.0;
                    final double thumbWidth =
                        (trackWidth * contentRatio).clamp(20.0, trackWidth);
                    final double maxScrollableTrackWidth =
                        trackWidth - thumbWidth;
                    final double maxTimelineScrollOffset =
                        timelineWidth - visibleContentWidth;
                    return ValueListenableBuilder<double>(
                      valueListenable: _viewport.offset,
                      builder: (context, currentPanOffsetValue,
                          gestureDetectorChild) {
                        final double currentTimelineScrollOffset =
                            -currentPanOffsetValue;
                        final double thumbPosition =
                            maxScrollableTrackWidth > 0 &&
                                    maxTimelineScrollOffset > 0
                                ? (currentTimelineScrollOffset /
                                        maxTimelineScrollOffset) *
                                    maxScrollableTrackWidth
                                : 0.0;
                        return Container(
                          width: trackWidth,
                          decoration: BoxDecoration(
                            color: isDark
                                ? Colors.grey.shade700.withOpacity(0.7)
                                : Colors.grey.shade300.withOpacity(0.7),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Stack(
                            children: [
                              Positioned(
                                left: (thumbPosition.isNaN ||
                                            thumbPosition.isInfinite
                                        ? 0
                                        : thumbPosition)
                                    .clamp(0.0, maxScrollableTrackWidth)
                                    .toDouble(),
                                top: 0,
                                bottom: 0,
                                width:
                                    (thumbWidth.isNaN || thumbWidth.isInfinite
                                            ? trackWidth
                                            : thumbWidth)
                                        .clamp(0.0, trackWidth),
                                child: gestureDetectorChild!,
                              ),
                            ],
                          ),
                        );
                      },
                      child: GestureDetector(
                        onHorizontalDragStart: (details) {
                          _animationController.stop();
                          _scrollbarGestureDragStartX =
                              details.globalPosition.dx;
                          _scrollbarGesturePanOffsetStartValue =
                              _viewport.offset.value;
                        },
                        onHorizontalDragUpdate: (details) {
                          if (maxScrollableTrackWidth <= 0 ||
                              maxTimelineScrollOffset <= 0) {
                            return;
                          }
                          double dragDeltaX = details.globalPosition.dx -
                              _scrollbarGestureDragStartX;
                          double contentPanDelta =
                              (dragDeltaX / maxScrollableTrackWidth) *
                                  maxTimelineScrollOffset;
                          _viewport.offset.value = ActivityTimelineViewport.clampOffset(
                              _scrollbarGesturePanOffsetStartValue - contentPanDelta,
                              vpWidth, timelineWidth);
                        },
                        child: Container(
                          decoration: BoxDecoration(
                            color: isDark
                                ? Colors.grey.shade500
                                : Colors.grey.shade500,
                            borderRadius: BorderRadius.circular(5),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ]),
        ),
      );
    });
  }

  Widget _decorateReorderProxy(Widget child, int index, Animation<double> animation) {
    if (index >= _filteredActivities.length) return child;
    final activity = _filteredActivities[index];
    final rowCount = _projection.rows[activity.id]?.length ?? 0;
    final largeGroup = activity.isHidden != true && rowCount > 32;
    final proxy = largeGroup
        ? Align(
            alignment: Alignment.topLeft,
            child: Material(
              elevation: 4,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Text(activity.title ?? ActivitiesComponentStrings.textUntitledActivity),
              ),
            ),
          )
        : child;
    return AnimatedBuilder(
      animation: animation,
      child: proxy,
      builder: (context, child) => largeGroup
          ? child!
          : Material(elevation: 6 * Curves.easeInOut.transform(animation.value), child: child),
    );
  }

  Widget _buildActivityWithAssignments(ActivityModel a, double timelineWidth,
      double viewportWidth, int itemIndexInFilteredList) {
    final isHidden = a.isHidden == true;
    final isDark = ActivityConstants.isDarkMode(context);
    final rows = _projection.rows[a.id] ?? const [];
    final previewUser = _hoveredActivityForPreview == a ? _currentlyDraggedUser : null;
    final previewRange = _hoveredActivityForPreview == a ? _dropPreview : null;
    final preview = previewUser != null && previewRange != null
        ? ActivityAssignmentModel(
            id: 'preview-${a.id}-${previewUser.id}',
            activityId: a.id,
            user: previewUser,
            userInfo: previewUser.id,
            startTime: previewRange.start,
            endTime: previewRange.end,
          )
        : null;
    var renderedRows = rows;
    if (preview != null && previewUser != null) {
      renderedRows = [...rows];
      final index = rows.indexWhere((row) => row.first.userInfo == previewUser.id);
      if (index >= 0) {
        renderedRows[index] = [...rows[index], preview]
          ..sort((left, right) => left.startTime!.compareTo(right.startTime!));
      } else if (_projection.matchesTitle(a) ||
          _projection.matchesUser(previewUser)) {
        renderedRows.add([preview]);
      }
    }

    Widget buildRow(BuildContext context, int index) {
      final row = renderedRows[index];
      return _buildUserRow(a, row.first.user!, row, timelineWidth,
          dropPreview: row.first.userInfo == previewUser?.id ? preview : null);
    }

    final usesVirtualRows = !isHidden && renderedRows.length > 32;
    final smallGroupRows = isHidden || usesVirtualRows
        ? const <Widget>[]
        : [
            for (var index = 0; index < renderedRows.length; index++)
              buildRow(context, index),
          ];
    final displayIndex = itemIndexInFilteredList;
    return Padding(
      key: ValueKey(a.id),
      padding: const EdgeInsets.symmetric(vertical: 0),
      child: DragTarget<ActivityUserInfoModel>(
        onWillAcceptWithDetails: (details) {
          if (!_canEdit || isHidden || _currentlyDraggedUser == null) return false;
          _animationController.stop();
          _hideAssignmentDetailOverlay();
          setState(() {
            _hoveredActivityForPreview = a;
            _dropPreview = _projectDrop(details.offset);
          });
          return true;
        },
        onMove: (details) {
          if (!_canEdit || isHidden || _hoveredActivityForPreview != a) return;
          final interval = _projectDrop(details.offset);
          if (_dropPreview != interval) setState(() => _dropPreview = interval);
        },
        onLeave: (_) {
          if (_hoveredActivityForPreview != a) return;
          setState(() {
            _hoveredActivityForPreview = null;
            _dropPreview = null;
          });
        },
        onAcceptWithDetails: (details) {
          if (!_canEdit || isHidden || _hoveredActivityForPreview != a) return;
          final interval = _dropPreview;
          _hoveredActivityForPreview = null;
          _dropPreview = null;
          if (interval != null) {
            _session.edit((plan) => plan.assign(a.id, details.data,
                interval.start, interval.end));
          }
        },
        builder: (ctx, candidateData, rejectedData) {
          bool isHighlighted = candidateData.isNotEmpty &&
              _hoveredActivityForPreview == a &&
              !isHidden;
          Color activityHeaderBgColor;
          Color activityHeaderTextColor;
          Color activityContentBgColor;
          if (isDark) {
            activityHeaderBgColor = isHidden
                ? Colors.grey.shade700.withOpacity(0.7)
                : Colors.blueGrey.shade800.withOpacity(0.7);
            activityHeaderTextColor =
                isHidden ? Colors.white60 : Colors.white;
            activityContentBgColor = isHighlighted
                ? Theme.of(context).primaryColor.withAlpha(30)
                : Colors.transparent;
          } else {
            activityHeaderBgColor = isHidden
                ? Colors.grey.shade400.withOpacity(0.7)
                : Colors.blueGrey.shade50.withOpacity(0.7);
            activityHeaderTextColor =
                isHidden ? Colors.white70 : Colors.black87;
            activityContentBgColor = isHighlighted
                ? Colors.lightBlue.shade50.withOpacity(0.6)
                : Colors.transparent;
          }
          List<Widget> activityContentChildren = [];
          if (!isHidden) {
            if (usesVirtualRows) {
              activityContentChildren.add(ActivityVisibleRows(
                activityId: a.id,
                scroll: _activityScroll,
                rowKeys: [for (final row in renderedRows) row.first.userInfo!],
                buildRow: buildRow,
                activeRow: _activeGestureRow,
              ));
            } else if (smallGroupRows.isNotEmpty) {
              activityContentChildren.addAll(smallGroupRows);
            } else if ((a.assignments?.isEmpty ?? true) &&
                _globalTimelineFilter.isEmpty) {
              activityContentChildren.add(Padding(
                padding: EdgeInsets.only(
                    left: ActivityConstants.kTimelineLabelWidth + 8.0,
                    top: 8.0,
                    bottom: 8.0,
                    right: 8.0),
                child: Text(
                  ActivitiesComponentStrings.textDragUsersFromTopDropHere,
                  style: TextStyle(
                      fontSize: 11,
                      color: isDark ? Colors.grey[400] : Colors.grey[600],
                      fontStyle: FontStyle.italic),
                ),
              ));
            } else if (_globalTimelineFilter.isNotEmpty &&
                _projection.matchesTitle(a)) {
              activityContentChildren.add(Padding(
                padding: const EdgeInsets.only(
                    left: ActivityConstants.kTimelineLabelWidth + 8.0,
                    top: 4,
                    bottom: 4),
                child: Text(ActivitiesComponentStrings.textNoUsersAssignedYet,
                    style: TextStyle(
                        fontSize: 10,
                        color: (isDark ? Colors.grey[500] : Colors.grey[600]),
                        fontStyle: FontStyle.italic)),
              ));
            }
          } else {
            activityContentChildren.add(Padding(
              padding: const EdgeInsets.only(
                  left: ActivityConstants.kTimelineLabelWidth + 8.0,
                  top: 6,
                  bottom: 6),
              child: Text(ActivitiesComponentStrings.textActivityHidden,
                  style: TextStyle(
                      fontSize: 10,
                      color: (isDark ? Colors.grey[400] : Colors.grey[700]),
                      fontStyle: FontStyle.italic)),
            ));
          }
          return Container(
            decoration: BoxDecoration(
              color: activityContentBgColor,
              border: Border(
                  bottom: BorderSide(
                      color:
                          isDark ? Colors.grey.shade700 : Colors.grey.shade300,
                      width: 0.8)),
            ),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                color: activityHeaderBgColor,
                child: Row(children: [
                  ReorderableDragStartListener(
                      index: displayIndex,
                      child: SizedBox(
                          width: ActivityConstants.kTimelineLabelWidth,
                          height: 24,
                          child: Row(children: [
                            IconButton(
                              icon: Icon(
                                  isHidden
                                      ? Icons.visibility_off_outlined
                                      : Icons.visibility_outlined,
                                  size: 13,
                                  color:
                                      activityHeaderTextColor.withOpacity(0.8)),
                              padding: EdgeInsets.zero,
                              constraints:
                                  BoxConstraints(minWidth: 22, minHeight: 22),
                              splashRadius: 12,
                              tooltip: isHidden
                                  ? ActivitiesComponentStrings
                                      .tooltipMarkVisible
                                  : ActivitiesComponentStrings
                                      .tooltipMarkHidden,
                              onPressed: () {
                                if (!_canEdit) return;
                                _session.edit((plan) => plan.toggleVisibility(a.id));
                              },
                            ),
                            Expanded(
                                child: InkWell(
                                  onTap: _canEdit ? () {
                                    _timelineFocus.requestFocus();
                                    setState(() {
                                      if (!_selectedActivities.add(a.id)) _selectedActivities.remove(a.id);
                                    });
                                  } : null,
                                  child: Padding(
                                    padding: const EdgeInsets.only(left: 1.0),
                                    child: Text(
                                        a.title ??
                                            ActivitiesComponentStrings
                                                .textUntitledActivity,
                                        style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.bold,
                                            decoration: _selectedActivities.contains(a.id) ? TextDecoration.underline : null,
                                            color: activityHeaderTextColor),
                                        overflow: TextOverflow.ellipsis)))),
                            PopupMenuButton<String>(
                              icon: Icon(Icons.more_vert,
                                  size: 15,
                                  color:
                                      activityHeaderTextColor.withOpacity(0.8)),
                              tooltip: ActivitiesComponentStrings
                                  .tooltipActivityOptions,
                              color: isDark ? Colors.grey[800] : Colors.white,
                              splashRadius: 10,
                              padding: EdgeInsets.zero,
                              itemBuilder: (_) => [
                                PopupMenuItem(
                                    value: 'rename',
                                    height: 30,
                                    child: Text(
                                        ActivitiesComponentStrings.menuRename,
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: isDark
                                                ? Colors.white
                                                : Colors.black))),
                                PopupMenuItem(
                                    value: 'signupSettings',
                                    height: 30,
                                    child: Text(
                                        'VolunteerSignup.edit'.tr(),
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: isDark
                                                ? Colors.white
                                                : Colors.black))),
                                PopupMenuItem(
                                    value: 'details',
                                    height: 30,
                                    child: Text(
                                        ActivitiesComponentStrings.menuDetails,
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: isDark
                                                ? Colors.white
                                                : Colors.black))),
                                PopupMenuItem(
                                    value: 'delete',
                                    height: 30,
                                    child: Text(
                                        ActivitiesComponentStrings.menuDelete,
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: isDark
                                                ? Colors.white
                                                : Colors.black))),
                              ],
                              onSelected: (v) {
                                if (!_canEdit) return;
                                _hideAssignmentDetailOverlay();
                                if (v == 'delete') {
                                  _selectedActivities.remove(a.id);
                                  _session.edit((plan) => plan.removeActivities({a.id}));
                                } else if (v == 'rename') {
                                  _showRenameDialog(a);
                                } else if (v == 'signupSettings') {
                                  _showSignupEditor(a);
                                } else if (v == 'details') {
                                  showDialog(
                                    context: context,
                                    builder: (ctx) => DetailDialog(
                                      title: a.title ??
                                          ActivitiesComponentStrings
                                              .textUntitledActivity,
                                      htmlDescription: a.description,
                                      canEdit: true,
                                      onEditPressed: () =>
                                          _showActivityDescriptionEditor(a),
                                    ),
                                  );
                                }
                              },
                            ),
                          ]))),
                  Expanded(
                      child: ValueListenableBuilder<double>(
                          valueListenable: _viewport.offset,
                          builder: (context, currentPanOffsetValue, child) {
                            return ClipRect(
                                child: Transform.translate(
                                    offset: Offset(currentPanOffsetValue, 0),
                                    child: SizedBox(
                                      height: 24,
                                      child: RepaintBoundary(
                                        child: CustomPaint(
                                          foregroundPainter:
                                              VerticalGridLinesPainter(
                                            geometry: _geometry,
                                            viewHeight: 24,
                                            isDarkMode: isDark,
                                          ),
                                          child: const SizedBox
                                              .shrink(), // MODIFICATION: Removed the child container that had its own color. This area is now transparent, allowing the parent's color to show through.
                                        ),
                                      ),
                                    )));
                          })),
                ]),
              ),
              ...activityContentChildren,
            ]),
          );
        },
      ),
    );
  }

  Widget _buildUserRow(ActivityModel activity, ActivityUserInfoModel userInfo,
      List<ActivityAssignmentModel> assignments, double timelineWidth,
      {ActivityAssignmentModel? dropPreview}) {
    final copySource = _copyDragSource;
    final copyPreview =
        copySource?.activityId == activity.id && copySource?.userInfo == userInfo.id
            ? _copyDragPreview
            : null;
    final isHidden = activity.isHidden == true;
    final isDark = ActivityConstants.isDarkMode(context);
    final color = ActivityConstants.darkUserColors[
        userInfo.hashCode % ActivityConstants.darkUserColors.length];
    final avatarTextColor = Colors.white;
    final shifts = copyPreview == null ? assignments : [...assignments, copySource!];

    // Keep block layout independent of horizontal pan updates.
    final Widget timelineContent = SizedBox(
      width: timelineWidth,
      height: ActivityConstants.kTimelineRowHeight,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: VerticalGridLinesPainter(
            geometry: _geometry,
            viewHeight: ActivityConstants.kTimelineRowHeight,
            isDarkMode: isDark,
          ),
          child: Stack(
            children: shifts.indexed.map((entry) {
              final (index, u) = entry;
              final isCopyPreview = index == assignments.length;
              final isPreview = isCopyPreview || identical(u, dropPreview);
              final preview = isCopyPreview ? copyPreview : null;
              Color itemBarColor = isPreview ? color.withOpacity(0.6) : color;
              if (isHidden) {
                itemBarColor =
                    (isDark ? Colors.grey.shade600 : Colors.grey.shade500)
                        .withOpacity(isPreview ? 0.5 : 0.7);
              }
              final isDraggable = _canEdit && !isPreview && !isHidden;
              final gestureEpoch = _gestureEpoch;
              Widget timelineRowWidget = TimelineRow(
                key: ValueKey(isCopyPreview ? 'preview-copy-${u.id}' : u.id),
                geometry: _geometry,
                pan: _viewport.offset,
                gestureEpoch: gestureEpoch,
                itemStart: preview?.start ?? u.startTime!,
                itemEnd: preview?.end ?? u.endTime!,
                isPreview: isPreview,
                barColor: itemBarColor,
                onTapBar: isPreview || isHidden
                    ? null
                    : (details) =>
                        _showAssignmentDetailOverlay(u, details.globalPosition),
                onDragStart: () {
                  _activeGestureRow.value = (activityId: activity.id, userId: userInfo.id!);
                  _timelineFocus.requestFocus();
                  _animationController.stop();
                  _hideAssignmentDetailOverlay();
                },
                onDragCancel: () => _activeGestureRow.value = null,
                onDragEnd: isPreview || isHidden
                    ? (ns, ne) {}
                    : (finalStart, finalEnd) {
                        _activeGestureRow.value = null;
                        if (!_canEdit || gestureEpoch != _gestureEpoch) return;
                        _session.edit((plan) =>
                            plan.retime(activity.id, u.id, finalStart, finalEnd));
                      },
                draggable: isDraggable &&
                    !_isModifierKeyPressedForScroll &&
                    _copyDragSource == null,
                onPlaceOrEventDropped: isPreview || isHidden
                    ? null
                    : (droppedItemData) {
                        _changeAssignmentLink(u, droppedItemData, add: true);
                      },
                assignment: u,
                isDarkMode: isDark,
              );
              if (!isPreview && !isHidden) {
                return GestureDetector(
                  key: ValueKey('copy-${u.id}'),
                  onHorizontalDragStart: (details) {
                    if (!_canEdit || !_isModifierKeyPressedForScroll) return;
                    _timelineFocus.requestFocus();
                    _hideAssignmentDetailOverlay();
                    _animationController.stop();
                    _copyStartX = details.globalPosition.dx - _viewport.offset.value;
                    _activeGestureRow.value = (activityId: activity.id, userId: userInfo.id!);
                    setState(() {
                      _copyDragSource = u;
                      _copyDragPreview = (start: u.startTime!, end: u.endTime!);
                    });
                  },
                  onHorizontalDragUpdate: (details) {
                    if (_copyDragSource != u) return;
                    if (!_isModifierKeyPressedForScroll) {
                      setState(() {
                        _activeGestureRow.value = null;
                        _copyDragSource = null;
                        _copyDragPreview = null;
                      });
                      return;
                    }
                    final delta = _geometry.deltaForPixels(
                        details.globalPosition.dx - _viewport.offset.value - _copyStartX);
                    final clampedRange = _geometry.project(ActivityGesture.move,
                        (start: u.startTime!, end: u.endTime!), delta);
                    if (_copyDragPreview != clampedRange) {
                      setState(() => _copyDragPreview = clampedRange);
                    }
                  },
                  onHorizontalDragEnd: (details) {
                    if (!_canEdit) return;
                    if (_copyDragSource != u || _copyDragPreview == null) {
                      return;
                    }

                    final preview = _copyDragPreview!;
                    _activeGestureRow.value = null;
                    _copyDragSource = null;
                    _copyDragPreview = null;
                    _session.edit((plan) => plan.copy(activity.id, u.id,
                        start: preview.start, end: preview.end));
                  },
                  onHorizontalDragCancel: () {
                    if (_copyDragSource == u) {
                      setState(() {
                        _activeGestureRow.value = null;
                        _copyDragSource = null;
                        _copyDragPreview = null;
                      });
                    }
                  },
                  child: timelineRowWidget,
                );
              }
              return timelineRowWidget;
            }).toList(),
          ),
        ),
      ),
    );

    return Container(
        key: ValueKey('activity-${activity.id}-user-${userInfo.id}'),
        height: ActivityConstants.kTimelineRowHeight,
        decoration: BoxDecoration(
            color: dropPreview != null && !isHidden
                ? color.withOpacity(0.1)
                : Colors.transparent,
            border: Border(
                bottom: BorderSide(
                    color: isDark ? Colors.grey.shade800 : Colors.grey.shade200,
                    width: 0.5))),
        child: Row(children: [
          SizedBox(
              width: ActivityConstants.kTimelineLabelWidth,
              child: Row(children: [
                const SizedBox(width: 4),
                Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color,
                        border: Border.all(
                            color: color.withOpacity(0.7), width: 1.0)),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        userInfo.getInitials(),
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 8,
                          color: avatarTextColor,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    )),
                const SizedBox(width: 3),
                Expanded(
                    child: Text(userInfo.toFullNameString(),
                        style: TextStyle(
                            fontSize: 11,
                            color: isDark ? Colors.white70 : Colors.black87),
                        overflow: TextOverflow.ellipsis)),
                PopupMenuButton<String>(
                  icon: Icon(Icons.more_vert,
                      size: 11,
                      color: isDark ? Colors.white54 : Colors.black45),
                  tooltip:
                      ActivitiesComponentStrings.tooltipUserAssignmentOptions,
                  color: isDark ? Colors.grey[800] : Colors.white,
                  splashRadius: 9,
                  padding: EdgeInsets.zero,
                  itemBuilder: (_) => [
                    PopupMenuItem(
                        value: 'delete_user_from_activity',
                        height: 28,
                        child: Text(
                            ActivitiesComponentStrings
                                .menuRemoveUserFromActivity,
                            style: TextStyle(
                                fontSize: 11,
                                color: isDark ? Colors.white : Colors.black))),
                  ],
                  onSelected: (v) {
                    if (!_canEdit) return;
                    _hideAssignmentDetailOverlay();
                    if (v == 'delete_user_from_activity') {
                      _session.edit((plan) => plan.removeUser(activity.id, userInfo.id));
                    }
                  },
                ),
              ])),
          Expanded(
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.centerLeft,
                minWidth: timelineWidth,
                maxWidth: timelineWidth,
                child: ValueListenableBuilder<double>(
                  valueListenable: _viewport.offset,
                  child: timelineContent,
                  builder: (context, offset, child) =>
                      Transform.translate(offset: Offset(offset, 0), child: child),
                ),
              ),
            ),
          ),
        ]));
  }
}
