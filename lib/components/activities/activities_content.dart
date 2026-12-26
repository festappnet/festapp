import 'package:fstapp/widgets/app_dialog.dart';
import 'dart:async';

import 'package:collection/collection.dart';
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

import 'activities_component_strings.dart';
import 'activity_editor_session.dart';
import 'activity_projection.dart';
import 'activity_timeline_controller.dart';
import 'constants.dart';
import 'events_panel.dart';
import 'places_panel.dart';
import 'time_clamping_service.dart';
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
  EditDataBundle? get _bundle => _session.bundle;
  List<ActivityModel>? _lastActivities;
  EditDataBundle? _lastBundle;
  DateTime? _timelineStart, _timelineEnd;
  bool get _isPublishing => _session.phase == ActivityEditorPhase.publishing;
  bool get _canEdit => _session.canEdit;
  double _scale = ActivityConstants.kInitialScale;
  double _panOffset = ActivityConstants.kInitialPanOffset;
  final ValueNotifier<double> _currentPanOffsetNotifier =
      ValueNotifier<double>(ActivityConstants.kInitialPanOffset);
  double _gesturePanOffsetStart = 0.0;
  double _gestureDragStartX = 0.0;
  double _scrollbarGestureDragStartX = 0.0;
  double _scrollbarGesturePanOffsetStartValue = 0.0;
  final double _basePps = ActivityConstants.kBasePixelsPerSecond;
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
  DateTimeRange? _dropPreview;
  ActivityAssignmentModel? _copyDragSource;
  ActivityAssignmentModel? _copyDragPreview;
  OverlayEntry? _detailOverlayEntry;
  ActivityAssignmentModel? _selectedAssignmentForDetail;
  String _globalTimelineFilter = '';
  final TextEditingController _globalFilterController = TextEditingController();
  ActivityProjection _projection = ActivityProjection(const [], '');
  List<ActivityModel> get _filteredActivities => _projection.visibleActivities;
  int _projectionRevision = -1;
  bool _isTimelineFullscreen = false;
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
      _currentPanOffsetNotifier.value = _animationX.value;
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
        );
    _session.addListener(_sessionChanged);
    final session = _session;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(session, _session)) unawaited(session.open());
    });
  }

  void _replaceSession() {
    _hideAssignmentDetailOverlay();
    _session.dispose();
    _htmlSave.dispose();
    _htmlSave = HtmlSaveCoordinator();
    _lastBundle = null;
    _lastActivities = null;
    _projectionRevision = -1;
    _copyDragSource = null;
    _copyDragPreview = null;
    _currentlyDraggedUser = null;
    _hoveredActivityForPreview = null;
    _dropPreview = null;
    _animationController.stop();
    _panOffset = ActivityConstants.kInitialPanOffset;
    _currentPanOffsetNotifier.value = _panOffset;
    _scale = ActivityConstants.kInitialScale;
    _startSession();
  }

  @override
  void didUpdateWidget(covariant ActivitiesContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.occasionId != oldWidget.occasionId) _replaceSession();
  }

  void _sessionChanged() {
    if (!mounted) return;
    final bundle = _bundle;
    if (bundle != null) {
      final firstRead = _lastBundle == null;
      if (!identical(_lastActivities, bundle.activities)) {
        _hideAssignmentDetailOverlay();
        _selectedActivities.clear();
        _copyDragSource = null;
        _copyDragPreview = null;
        _currentlyDraggedUser = null;
        _hoveredActivityForPreview = null;
        _dropPreview = null;
        _lastActivities = bundle.activities;
      }
      if (!identical(_lastBundle, bundle) || _timelineStart == null) {
        _lastBundle = bundle;
        _allUsers = bundle.users ?? [];
        _allPlaces = bundle.places ?? [];
        _allEvents = bundle.events ?? [];
        _computeTimelineBounds();
      }
      if (_projectionRevision != _session.revision) {
        _updateFilteredActivities();
      }
      if (firstRead) {
        final session = _session;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(session, _session)) _performInitialTimelineScroll();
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
    _currentPanOffsetNotifier.dispose();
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
          ActivityConflictReason.publishedChanged => ActivitiesComponentStrings.conflictMessageDefault,
        }),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ActivityConflictChoice.useDraft),
            child: Text(ActivitiesComponentStrings.buttonContinueWithDraft),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ActivityConflictChoice.usePublished),
            child: Text(ActivitiesComponentStrings.buttonLoadNewestVersion),
          ),
        ],
      ),
    );
  }

  void _performInitialTimelineScroll() {
    if (_currentViewportWidth <= 0 && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _performInitialTimelineScroll();
      });
      return;
    }
    DateTime? earliestTimeToShow;
    List<DateTime> allPossibleStartTimes = [];
    if (_bundle?.events?.isNotEmpty ?? false) {
      allPossibleStartTimes.addAll(_bundle!.events!.map((e) => e.startTime));
    }
    (_bundle?.activities ?? const <ActivityModel>[])
        .expand((activity) => activity.assignments ?? const <ActivityAssignmentModel>[]).forEach((assignment) {
      if (assignment.startTime != null &&
          assignment.data?['isDragPreview'] != true) {
        allPossibleStartTimes.add(assignment.startTime!);
      }
    });
    if (allPossibleStartTimes.isNotEmpty) {
      allPossibleStartTimes.sort((a, b) => a.compareTo(b));
      earliestTimeToShow = allPossibleStartTimes.first;
    }
    if (earliestTimeToShow != null &&
        _timelineStart != null &&
        _timelineEnd != null) {
      _shiftTimelineToDateTime(earliestTimeToShow);
    }
  }

  void _computeTimelineBounds() {
    final allStarts = <DateTime>[], allEnds = <DateTime>[];
    if (_bundle!.events != null) {
      for (var e in _bundle!.events!) {
        allStarts.add(e.startTime);
        allEnds.add(e.endTime);
      }
    }
    if (_bundle!.activities != null) {
      for (var activity in _bundle!.activities!) {
        for (var au in activity.assignments ?? []) {
          if (au.startTime != null && au.endTime != null) {
            allStarts.add(au.startTime!);
            allEnds.add(au.endTime!);
          }
        }
      }
    }
    if (allStarts.isNotEmpty && allEnds.isNotEmpty) {
      allStarts.sort();
      allEnds.sort();
      DateTime earliestActivityDate = allStarts.first;
      DateTime latestActivityDate = allEnds.last;
      _timelineStart = DateTime(earliestActivityDate.year,
              earliestActivityDate.month, earliestActivityDate.day)
          .toOccasionTime()
          .subtract(const Duration(days: kTimelinePaddingDaysBefore));
      _timelineEnd = DateTime(latestActivityDate.year, latestActivityDate.month,
              latestActivityDate.day, 23, 59, 59, 999)
          .toOccasionTime()
          .add(const Duration(days: kTimelinePaddingDaysAfter));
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
    final pps = _basePps * _scale;
    final timelineWidth =
        _timelineEnd!.difference(_timelineStart!).inSeconds.toDouble() * pps;
    final visibleTimelineAreaWidth =
        _currentViewportWidth - ActivityConstants.kTimelineLabelWidth;
    DateTime effectiveTargetTime = targetTime;
    if (effectiveTargetTime.isBefore(_timelineStart!)) {
      effectiveTargetTime = _timelineStart!;
    }
    final Duration durationFromStart =
        effectiveTargetTime.difference(_timelineStart!);
    final double pixelOffsetFromTimelineStart =
        durationFromStart.inSeconds * pps;
    double newPanOffset = -pixelOffsetFromTimelineStart;
    newPanOffset = newPanOffset.clamp(
        (visibleTimelineAreaWidth - timelineWidth)
            .clamp(double.negativeInfinity, 0.0),
        0.0);
    if ((_panOffset - newPanOffset).abs() > 0.01 ||
        (_currentPanOffsetNotifier.value - newPanOffset).abs() > 0.01) {
      setState(() {
        _panOffset = newPanOffset;
        _currentPanOffsetNotifier.value = _panOffset;
      });
    }
  }

  void _onAddNewActivity() {
    if (!_canEdit) return;
    _hideAssignmentDetailOverlay();
    final newOrder = _bundle?.activities?.length ?? 0;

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

  void _zoomIn(double vpWidth, double totalSec) {
    _hideAssignmentDetailOverlay();
    if (_timelineStart == null) return;
    final double oldScale = _scale;
    final double newScale = (_scale * ActivityConstants.kScaleFactor)
        .clamp(ActivityConstants.kMinScale, ActivityConstants.kMaxScale);

    if (newScale == oldScale) return;

    final double oldPps = _basePps * oldScale;
    final double newPps = _basePps * newScale;
    final double visibleTimelineAreaWidth =
        vpWidth - ActivityConstants.kTimelineLabelWidth;

    // Center the zoom on the middle of the viewport
    final double timelinePointAtViewportCenterPx =
        -_panOffset + (visibleTimelineAreaWidth / 2);
    final Duration durationOffsetFromStart =
        Duration(seconds: (timelinePointAtViewportCenterPx / oldPps).round());
    final double newTimelinePointAtViewportCenterPx =
        durationOffsetFromStart.inSeconds * newPps;

    double newPanOffset =
        (visibleTimelineAreaWidth / 2) - newTimelinePointAtViewportCenterPx;
    final double newTimelineWidth = totalSec * newPps;

    // Clamp the new pan offset to the valid range
    newPanOffset = newPanOffset.clamp(
        (vpWidth - (ActivityConstants.kTimelineLabelWidth + newTimelineWidth))
            .clamp(double.negativeInfinity, 0.0),
        0.0);

    setState(() {
      _scale = newScale;
      _panOffset = newPanOffset;
      _currentPanOffsetNotifier.value = _panOffset;
    });
  }

  void _zoomOut(double vpWidth, double totalSec) {
    _hideAssignmentDetailOverlay();
    if (_timelineStart == null) return;
    final double oldScale = _scale;
    final double newScale = (_scale / ActivityConstants.kScaleFactor)
        .clamp(ActivityConstants.kMinScale, ActivityConstants.kMaxScale);

    if (newScale == oldScale) return;

    final double oldPps = _basePps * oldScale;
    final double newPps = _basePps * newScale;
    final double visibleTimelineAreaWidth =
        vpWidth - ActivityConstants.kTimelineLabelWidth;

    // Center the zoom on the middle of the viewport
    final double timelinePointAtViewportCenterPx =
        -_panOffset + (visibleTimelineAreaWidth / 2);
    final Duration durationOffsetFromStart =
        Duration(seconds: (timelinePointAtViewportCenterPx / oldPps).round());
    final double newTimelinePointAtViewportCenterPx =
        durationOffsetFromStart.inSeconds * newPps;

    double newPanOffset =
        (visibleTimelineAreaWidth / 2) - newTimelinePointAtViewportCenterPx;
    final double newTimelineWidth = totalSec * newPps;

    // Clamp the new pan offset to the valid range
    newPanOffset = newPanOffset.clamp(
        (vpWidth - (ActivityConstants.kTimelineLabelWidth + newTimelineWidth))
            .clamp(double.negativeInfinity, 0.0),
        0.0);

    setState(() {
      _scale = newScale;
      _panOffset = newPanOffset;
      _currentPanOffsetNotifier.value = _panOffset;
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

  Future<void> _showRenameDialog(ActivityModel a) async {
    _hideAssignmentDetailOverlay();
    final session = _session;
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
    if (result != null) {
      session.edit((plan) => plan.rename(a.id, result.trim()));
    }
  }

  Duration _getSnappedDragDuration() {
    const double baseDurationHours = 4.0;
    const double minDurationHours = 0.25;
    final double constant = baseDurationHours * ActivityConstants.kInitialScale;
    double calculatedHours = constant / _scale;
    calculatedHours =
        calculatedHours.clamp(minDurationHours, baseDurationHours);
    Duration calculatedDuration =
        Duration(minutes: (calculatedHours * 60).round());
    final Duration snapInterval = ActivityConstants.snapStep(_scale);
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

  DateTime _calculateSnappedTimeFromOffset(
      Offset globalOffset, double timelineRenderWidth) {
    if (_timelineStart == null || _timelineEnd == null || !mounted) {
      return _timelineStart ?? TimeHelper.now();
    }
    final RenderBox? timelineAreaRenderBox =
        context.findRenderObject() as RenderBox?;
    if (timelineAreaRenderBox == null || !timelineAreaRenderBox.hasSize) {
      return _timelineStart!;
    }
    final Offset localOffset =
        timelineAreaRenderBox.globalToLocal(globalOffset);
    final double dxOnTimelineCanvas = (localOffset.dx -
            ActivityConstants.kTimelineLabelWidth -
            _currentPanOffsetNotifier.value)
        .clamp(0.0, timelineRenderWidth);
    final double pct = timelineRenderWidth > 0
        ? dxOnTimelineCanvas / timelineRenderWidth
        : 0.0;
    final int totalTimelineSeconds =
        _timelineEnd!.difference(_timelineStart!).inSeconds;
    DateTime calculatedTime = _timelineStart!
        .add(Duration(seconds: (totalTimelineSeconds * pct).round()));
    final Duration snapStep = ActivityConstants.snapStep(_scale);
    if (snapStep.inSeconds > 0) {
      final int numSnapSteps =
          (calculatedTime.difference(_timelineStart!).inSeconds /
                  snapStep.inSeconds)
              .round();
      calculatedTime = _timelineStart!
          .add(Duration(seconds: numSnapSteps * snapStep.inSeconds));
    }
    return calculatedTime;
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
                          DbActivities.getActivityHistoryVersion(
                              session.occasionId, item.id));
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
                SizedBox(
                  height: 24,
                  child: TextButton(
                    onPressed: () => _deleteAssignment(assignment),
                    style: TextButton.styleFrom(
                        foregroundColor: Colors.redAccent,
                        padding: EdgeInsets.zero,
                        minimumSize: Size(30, 20),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.delete_outline, size: 14),
                        SizedBox(width: 2),
                        Text(ActivitiesComponentStrings.menuDelete,
                            style: TextStyle(fontSize: 10)),
                      ],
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
    _projection = ActivityProjection(_bundle?.activities ?? const [], _globalTimelineFilter);
    _projectionRevision = _session.revision;
  }

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent) {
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
        if (_detailOverlayEntry != null) {
          _hideAssignmentDetailOverlay();
          return KeyEventResult.handled;
        } else if (_isTimelineFullscreen) {
          setState(() {
            _isTimelineFullscreen = false;
          });
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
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
    RichHtmlEditorDialog.show(context,
            initialHtml: activity.description,
            loadHtml: () async => activity.description,
            owner: HtmlMediaOwner.occasion(widget.occasionId),
            coordinator: _htmlSave)
        .then((value) {
      if (value != null) session.edit((plan) => plan.describe(activity.id, value));
    });
  }

  Widget _buildHtmlParent(BuildContext context) {
    if (_bundle == null || _timelineStart == null || _timelineEnd == null) {
      if (_session.needsRead) {
        return Center(
          child: TextButton(
            onPressed: _session.retry,
            child: Text(CommonStrings.retry),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    final isDarkTheme = ActivityConstants.isDarkMode(context);
    final session = _session;
    final activities = _bundle!.activities;
    bool samePlan() => session.canEdit && identical(activities, _bundle?.activities);
    final timelineController = ActivityTimelineController(
      allUsers: _allUsers,
      allPlaces: _allPlaces,
      allEvents: _allEvents,
      allActivities: _bundle?.activities ?? [],
      userAssignedHours: _projection.hours,
      assignmentsByUser: _projection.assignmentsByUser,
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
    if (_isTimelineFullscreen) {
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
      if (_currentViewportWidth != constraints.maxWidth &&
          constraints.maxWidth > 0) {
        Future.microtask(() {
          if (mounted) {
            final oldWidth = _currentViewportWidth;
            _currentViewportWidth = constraints.maxWidth;
            if (oldWidth == 0 &&
                _panOffset == ActivityConstants.kInitialPanOffset) {
              _performInitialTimelineScroll();
            }
          }
        });
      }
      final vpWidth = _currentViewportWidth;
      if (vpWidth <= 0) return const SizedBox.shrink();
      final totalSec = _timelineStart != null && _timelineEnd != null
          ? _timelineEnd!.difference(_timelineStart!).inSeconds.toDouble()
          : 0.0;
      final pps = _basePps * _scale;
      final timelineWidth = totalSec * pps;
      final bool isScrollable =
          timelineWidth > (vpWidth - ActivityConstants.kTimelineLabelWidth);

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

      return GestureDetector(
        onTap: _hideAssignmentDetailOverlay,
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (d) {
          _gestureDragStartX = d.globalPosition.dx;
          _gesturePanOffsetStart = _currentPanOffsetNotifier.value;
          _hideAssignmentDetailOverlay();
          _animationController.stop();
        },
        onHorizontalDragUpdate: (d) {
          final dx = d.globalPosition.dx - _gestureDragStartX;
          double newPanOffsetValue = (_gesturePanOffsetStart + dx).clamp(
              (vpWidth -
                      (ActivityConstants.kTimelineLabelWidth + timelineWidth))
                  .clamp(double.negativeInfinity, 0.0),
              0.0);
          _currentPanOffsetNotifier.value = newPanOffsetValue;
        },
        onHorizontalDragEnd: (d) {
          if (d.primaryVelocity != null && d.primaryVelocity!.abs() > 100) {
            final double start = _currentPanOffsetNotifier.value;
            final double end = (start + d.primaryVelocity! * 0.1).clamp(
                (vpWidth -
                        (ActivityConstants.kTimelineLabelWidth + timelineWidth))
                    .clamp(double.negativeInfinity, 0.0),
                0.0);
            _animationX = Tween<double>(begin: start, end: end).animate(
                CurvedAnimation(
                    parent: _animationController, curve: Curves.easeOutQuad));
            _animationController.reset();
            _animationController.forward();
          }
          _panOffset = _currentPanOffsetNotifier.value;
        },
        child: Listener(
          onPointerSignal: (pointerSignal) {
            if (pointerSignal is PointerScrollEvent) {
              final bool canZoom = HardwareKeyboard.instance.isControlPressed ||
                  HardwareKeyboard.instance.isMetaPressed;
              if (canZoom) {
                _hideAssignmentDetailOverlay();
                if (pointerSignal.scrollDelta.dy < 0) {
                  _zoomIn(vpWidth, totalSec);
                } else if (pointerSignal.scrollDelta.dy > 0) {
                  _zoomOut(vpWidth, totalSec);
                }
              } else {
                _animationController.stop();
                double newPanOffsetValue = (_currentPanOffsetNotifier.value -
                        pointerSignal.scrollDelta.dx)
                    .clamp(
                        (vpWidth -
                                (ActivityConstants.kTimelineLabelWidth +
                                    timelineWidth))
                            .clamp(double.negativeInfinity, 0.0),
                        0.0);
                _currentPanOffsetNotifier.value = newPanOffsetValue;
                _panOffset = newPanOffsetValue;
              }
            }
          },
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.only(
                  left: 16.0, right: 16.0, top: 8.0, bottom: 4.0),
              child: Row(
                children: [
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
                  if (!_isTimelineFullscreen) const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                        ActivitiesComponentStrings.titleActivitiesTimeline,
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w500,
                            color: isDark ? Colors.white : Colors.black87)),
                  ),
                  AnimatedOpacity(
                    opacity: _session.isSaved ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 500),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8.0),
                      child: Row(
                        children: [
                          Icon(Icons.check_circle_outline,
                              size: 12, color: Colors.green),
                          SizedBox(width: 6),
                          Text(ActivitiesComponentStrings.textAutosaved,
                              style: TextStyle(
                                  fontSize: 11,
                                  fontStyle: FontStyle.italic,
                                  color:
                                      isDark ? Colors.white54 : Colors.black54))
                        ],
                      ),
                    ),
                  ),
                  if (_session.hasPendingWrite || _session.needsRead || _session.draftSaveFailed)
                    TextButton(
                      onPressed: _session.phase == ActivityEditorPhase.editing
                          ? _session.retry
                          : null,
                      child: Text(_session.needsRead ? CommonStrings.refresh : CommonStrings.retry),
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
                                  html: _bundle!.activities!
                                      .map((activity) => activity.description ?? '')
                                      .join(),
                                ))
                            : null,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(children: [
                Expanded(
                  child: TextField(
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
                ),
                const SizedBox(width: 10),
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
                    onPressed: _canEdit && _session.history.canUndo ? _undo : null,
                    color: isDark ? Colors.white70 : Colors.black54),
                IconButton(
                    icon: const Icon(Icons.redo),
                    tooltip: ActivitiesComponentStrings.tooltipRedo,
                    splashRadius: 20,
                    iconSize: 20,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    onPressed: _canEdit && _session.history.canRedo ? _redo : null,
                    color: isDark ? Colors.white70 : Colors.black54),
                IconButton(
                    icon: const Icon(Icons.zoom_in),
                    tooltip: ActivitiesComponentStrings.tooltipZoomIn,
                    splashRadius: 20,
                    iconSize: 20,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    onPressed: () => _zoomIn(vpWidth, totalSec),
                    color: isDark ? Colors.white70 : Colors.black54),
                IconButton(
                    icon: const Icon(Icons.zoom_out),
                    tooltip: ActivitiesComponentStrings.tooltipZoomOut,
                    splashRadius: 20,
                    iconSize: 20,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    onPressed: () => _zoomOut(vpWidth, totalSec),
                    color: isDark ? Colors.white70 : Colors.black54),
              ]),
            ),
            ValueListenableBuilder<double>(
                valueListenable: _currentPanOffsetNotifier,
                builder: (context, currentPanOffsetValue, child) {
                  return SizedBox(
                    height: ActivityConstants.kTotalTimelineRulerHeightConstant,
                    child: Row(children: [
                      SizedBox(width: ActivityConstants.kTimelineLabelWidth),
                      Expanded(
                        child: ClipRect(
                          child: Transform.translate(
                            offset: Offset(currentPanOffsetValue, 0),
                            child: RepaintBoundary(
                              child: CustomPaint(
                                size: Size(
                                    timelineWidth,
                                    ActivityConstants
                                        .kTotalTimelineRulerHeightConstant),
                                painter: TimelinePainter(
                                  start: _timelineStart!,
                                  end: _timelineEnd!,
                                  pps: pps,
                                  isDarkMode: isDark,
                                  weekdays: ActivitiesComponentStrings
                                      .getWeekdayAbbreviations(
                                          context.locale.languageCode),
                                  monthAbbreviations: ActivitiesComponentStrings
                                      .getMonthAbbreviations(
                                          context.locale.languageCode),
                                  dateHeaderHeight: ActivityConstants
                                      .kDateHeaderHeightConstant,
                                  timeTickAreaHeight: ActivityConstants
                                      .kTimeTickAreaHeightConstant,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ]),
                  );
                }),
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
                    : (_bundle!.activities?.isEmpty ?? true)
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
                      valueListenable: _currentPanOffsetNotifier,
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
                          _scrollbarGestureDragStartX =
                              details.globalPosition.dx;
                          _scrollbarGesturePanOffsetStartValue =
                              _currentPanOffsetNotifier.value;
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
                          double newPanOffsetValue =
                              (_scrollbarGesturePanOffsetStartValue -
                                      contentPanDelta)
                                  .clamp(
                                      (vpWidth -
                                              (ActivityConstants
                                                      .kTimelineLabelWidth +
                                                  timelineWidth))
                                          .clamp(double.negativeInfinity, 0.0),
                                      0.0);
                          _currentPanOffsetNotifier.value = newPanOffsetValue;
                        },
                        onHorizontalDragEnd: (details) {
                          if (_panOffset != _currentPanOffsetNotifier.value) {
                            setState(() {
                              _panOffset = _currentPanOffsetNotifier.value;
                            });
                          }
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
          ]),
        ),
      );
    });
  }

  Widget _buildActivityWithAssignments(ActivityModel a, double timelineWidth,
      double viewportWidth, int itemIndexInFilteredList) {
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
            data: {'isDragPreview': true},
          )
        : null;
    final userRowsAndPreviews = <Widget>[];
    var renderedPreview = false;
    for (final row in rows) {
      final user = row.first.user!;
      if (preview != null && user.id == previewUser?.id) {
        final items = [...row, preview]
          ..sort((left, right) => left.startTime!.compareTo(right.startTime!));
        userRowsAndPreviews.add(_buildUserRow(a, user, items, timelineWidth));
        renderedPreview = true;
      } else {
        userRowsAndPreviews.add(_buildUserRow(a, user, row, timelineWidth));
      }
    }
    if (preview != null && !renderedPreview &&
        (_projection.matchesTitle(a) || _projection.matchesUser(previewUser!))) {
      userRowsAndPreviews.add(_buildUserRow(a, previewUser!, [preview], timelineWidth));
    }
    final displayIndex = itemIndexInFilteredList;
    return Padding(
      key: ValueKey(a.id),
      padding: const EdgeInsets.symmetric(vertical: 0),
      child: DragTarget<ActivityUserInfoModel>(
        onWillAcceptWithDetails: (details) {
          _hideAssignmentDetailOverlay();
          if (a.isHidden!) return false;
          if (_timelineStart != null && _timelineEnd != null) {
            bool needsStateUpdate = false;
            DateTime snappedStartTime =
                _calculateSnappedTimeFromOffset(details.offset, timelineWidth);
            final Duration dynamicDuration = _getSnappedDragDuration();
            final DateTimeRange clampedRange =
                TimeClampingService.clampDateTimeRange(
                    initialStartTime: snappedStartTime,
                    itemDuration: dynamicDuration,
                    timelineStart: _timelineStart!,
                    timelineEnd: _timelineEnd!,
                    minAllowedDuration: ActivityConstants.kMinTimeLength,
                    snapStep: ActivityConstants.snapStep(_scale));
            if (_hoveredActivityForPreview != a) {
              _hoveredActivityForPreview = a;
              needsStateUpdate = true;
            }
            if (_dropPreview != clampedRange) {
              _dropPreview = clampedRange;
              needsStateUpdate = true;
            }
            if (needsStateUpdate) setState(() {});
            return true;
          }
          if (_hoveredActivityForPreview == a) {
            setState(() {
              _hoveredActivityForPreview = null;
              _dropPreview = null;
            });
          }
          return false;
        },
        onMove: (details) {
          if (a.isHidden!) return;
          if (_hoveredActivityForPreview == a &&
              _timelineStart != null &&
              _timelineEnd != null) {
            DateTime snappedStartTime =
                _calculateSnappedTimeFromOffset(details.offset, timelineWidth);
            final Duration dynamicDuration = _getSnappedDragDuration();
            final DateTimeRange clampedRange =
                TimeClampingService.clampDateTimeRange(
                    initialStartTime: snappedStartTime,
                    itemDuration: dynamicDuration,
                    timelineStart: _timelineStart!,
                    timelineEnd: _timelineEnd!,
                    minAllowedDuration: ActivityConstants.kMinTimeLength,
                    snapStep: ActivityConstants.snapStep(_scale));
            if (_dropPreview != clampedRange) {
              setState(() => _dropPreview = clampedRange);
            }
          }
        },
        onLeave: (data) {
          if (_hoveredActivityForPreview == a) {
            setState(() {
              _hoveredActivityForPreview = null;
              _dropPreview = null;
            });
          }
        },
        onAcceptWithDetails: (details) {
          if (!_canEdit) return;
          if (_timelineStart == null || _timelineEnd == null || a.isHidden!) {
            return;
          }
          final draggedDataOnDrop = details.data;
          DateTime finalSnappedStartTime =
              _calculateSnappedTimeFromOffset(details.offset, timelineWidth);
          final Duration dynamicDuration = _getSnappedDragDuration();
          final DateTimeRange finalClampedRange =
              TimeClampingService.clampDateTimeRange(
                  initialStartTime: finalSnappedStartTime,
                  itemDuration: dynamicDuration,
                  timelineStart: _timelineStart!,
                  timelineEnd: _timelineEnd!,
                  minAllowedDuration: ActivityConstants.kMinTimeLength,
                  snapStep: ActivityConstants.snapStep(_scale));
          _hoveredActivityForPreview = null;
          _dropPreview = null;
          _session.edit((plan) => plan.assign(a.id, draggedDataOnDrop,
              finalClampedRange.start, finalClampedRange.end));
        },
        builder: (ctx, candidateData, rejectedData) {
          bool isHighlighted = candidateData.isNotEmpty &&
              _hoveredActivityForPreview == a &&
              !a.isHidden!;
          Color activityHeaderBgColor;
          Color activityHeaderTextColor;
          Color activityContentBgColor;
          if (isDark) {
            activityHeaderBgColor = a.isHidden!
                ? Colors.grey.shade700.withOpacity(0.7)
                : Colors.blueGrey.shade800.withOpacity(0.7);
            activityHeaderTextColor =
                a.isHidden! ? Colors.white60 : Colors.white;
            activityContentBgColor = isHighlighted
                ? Theme.of(context).primaryColor.withAlpha(30)
                : Colors.transparent;
          } else {
            activityHeaderBgColor = a.isHidden!
                ? Colors.grey.shade400.withOpacity(0.7)
                : Colors.blueGrey.shade50.withOpacity(0.7);
            activityHeaderTextColor =
                a.isHidden! ? Colors.white70 : Colors.black87;
            activityContentBgColor = isHighlighted
                ? Colors.lightBlue.shade50.withOpacity(0.6)
                : Colors.transparent;
          }
          List<Widget> activityContentChildren = [];
          if (!a.isHidden!) {
            if (userRowsAndPreviews.isNotEmpty) {
              activityContentChildren.addAll(userRowsAndPreviews);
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
            } else if (userRowsAndPreviews.isEmpty &&
                _globalTimelineFilter.isNotEmpty &&
                activityTitleMatchesFilter) {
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
                                  a.isHidden!
                                      ? Icons.visibility_off_outlined
                                      : Icons.visibility_outlined,
                                  size: 13,
                                  color:
                                      activityHeaderTextColor.withOpacity(0.8)),
                              padding: EdgeInsets.zero,
                              constraints:
                                  BoxConstraints(minWidth: 22, minHeight: 22),
                              splashRadius: 12,
                              tooltip: a.isHidden!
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
                                child: Padding(
                                    padding: const EdgeInsets.only(left: 1.0),
                                    child: Text(
                                        a.title ??
                                            ActivitiesComponentStrings
                                                .textUntitledActivity,
                                        style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.bold,
                                            color: activityHeaderTextColor),
                                        overflow: TextOverflow.ellipsis))),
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
                          valueListenable: _currentPanOffsetNotifier,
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
                                            start: _timelineStart!,
                                            end: _timelineEnd!,
                                            pps: _basePps * _scale,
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
      List<ActivityAssignmentModel> assignments, double timelineWidth) {
    if (assignments.isEmpty &&
        (_copyDragPreview == null ||
            _copyDragPreview?.userInfo != userInfo.id ||
            _copyDragSource?.activityId != activity.id)) {
      return const SizedBox.shrink();
    }
    final isDark = ActivityConstants.isDarkMode(context);
    final isHostingPreview =
        assignments.any((u) => u.data?['isDragPreview'] == true);
    final color = ActivityConstants.darkUserColors[
        userInfo.hashCode % ActivityConstants.darkUserColors.length];
    final avatarTextColor = Colors.white;
    final List<ActivityAssignmentModel> assignmentsToRender =
        assignments.toList();
    if (_copyDragPreview != null &&
        _copyDragPreview?.userInfo == userInfo.id &&
        _copyDragSource?.activityId == activity.id) {
      assignmentsToRender.add(_copyDragPreview!);
    }

    // --- OPTIMIZATION START ---
    // The expensive part of the row (the timeline with all assignment bars)
    // is built here once and passed as a 'child' to the ValueListenableBuilder.
    // This prevents it from being rebuilt on every pan update. It will only be
    // rebuilt when the underlying data changes (e.g., on zoom, data edit, etc.).
    final Widget timelineContent = SizedBox(
      width: timelineWidth,
      height: 26,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: VerticalGridLinesPainter(
              start: _timelineStart!,
              end: _timelineEnd!,
              pps: _basePps * _scale,
              viewHeight: 26,
              isDarkMode: isDark),
          child: Stack(
            children: assignmentsToRender.map((u) {
              final bool isPreview = u.data?['isDragPreview'] == true;
              Color itemBarColor = isPreview ? color.withOpacity(0.6) : color;
              if (activity.isHidden!) {
                itemBarColor =
                    (isDark ? Colors.grey.shade600 : Colors.grey.shade500)
                        .withOpacity(isPreview ? 0.5 : 0.7);
              }
              final bool isDraggable = !isPreview && !activity.isHidden!;
              Widget timelineRowWidget = TimelineRow(
                key: ValueKey(
                    "assign_${u.id}_${u.startTime?.millisecondsSinceEpoch}_${u.endTime?.millisecondsSinceEpoch}_${u.places.length}_${u.events.length}_${isPreview}_${activity.isHidden!}"),
                start: _timelineStart!,
                end: _timelineEnd!,
                itemStart: u.startTime!,
                itemEnd: u.endTime!,
                barColor: itemBarColor,
                onTapBar: isPreview || activity.isHidden!
                    ? null
                    : (details) =>
                        _showAssignmentDetailOverlay(u, details.globalPosition),
                onDragStart: _hideAssignmentDetailOverlay,
                onDragEnd: isPreview || activity.isHidden!
                    ? (ns, ne) {}
                    : (finalStart, finalEnd) {
                        if (!_canEdit) return;
                        _session.edit((plan) =>
                            plan.retime(activity.id, u.id, finalStart, finalEnd));
                      },
                draggable: isDraggable &&
                    !_isModifierKeyPressedForScroll &&
                    _copyDragSource == null,
                zoomScale: _scale,
                onPlaceOrEventDropped: isPreview || activity.isHidden!
                    ? null
                    : (droppedItemData) {
                        _changeAssignmentLink(u, droppedItemData, add: true);
                      },
                assignment: u,
                isDarkMode: isDark,
              );
              if (isDraggable) {
                return GestureDetector(
                  onHorizontalDragStart: (details) {
                    if (!_isModifierKeyPressedForScroll) {
                      return;
                    }
                    _hideAssignmentDetailOverlay();
                    _gestureDragStartX = details.globalPosition.dx;
                    setState(() {
                      _copyDragSource = u;
                      _copyDragPreview = ActivityAssignmentModel(
                        activityId: u.activityId,
                        userInfo: u.userInfo,
                        user: u.user,
                        startTime: u.startTime,
                        endTime: u.endTime,
                        places: List.from(u.places),
                        events: List.from(u.events),
                        data: {'isDragPreview': true},
                      );
                    });
                  },
                  onHorizontalDragUpdate: (details) {
                    if (_copyDragSource != u) return;
                    if (!_isModifierKeyPressedForScroll) {
                      setState(() {
                        _copyDragSource = null;
                        _copyDragPreview = null;
                      });
                      return;
                    }
                    final pps = _basePps * _scale;
                    if (pps == 0) return;
                    final double dragDeltaX =
                        details.globalPosition.dx - _gestureDragStartX;
                    final Duration timeDelta =
                        Duration(seconds: (dragDeltaX / pps).round());
                    final DateTime previewStartTime =
                        _copyDragSource!.startTime!.add(timeDelta);
                    final Duration originalDuration = _copyDragSource!.endTime!
                        .difference(_copyDragSource!.startTime!);
                    final Duration snapStep = ActivityConstants.snapStep(_scale);
                    DateTime snappedStartTime = previewStartTime;
                    if (snapStep.inSeconds > 0) {
                      final int numSnapSteps = (previewStartTime
                                  .difference(_timelineStart!)
                                  .inSeconds /
                              snapStep.inSeconds)
                          .round();
                      snappedStartTime = _timelineStart!.add(
                          Duration(seconds: numSnapSteps * snapStep.inSeconds));
                    }
                    final clampedRange = TimeClampingService.clampDateTimeRange(
                        initialStartTime: snappedStartTime,
                        itemDuration: originalDuration,
                        timelineStart: _timelineStart!,
                        timelineEnd: _timelineEnd!,
                        minAllowedDuration: ActivityConstants.kMinTimeLength,
                        snapStep: ActivityConstants.snapStep(_scale));
                    if (_copyDragPreview?.startTime != clampedRange.start ||
                        _copyDragPreview?.endTime != clampedRange.end) {
                      setState(() {
                        _copyDragPreview = ActivityAssignmentModel(
                            activityId: _copyDragPreview!.activityId,
                            userInfo: _copyDragPreview!.userInfo,
                            user: _copyDragPreview!.user,
                            startTime: clampedRange.start,
                            endTime: clampedRange.end,
                            places: _copyDragPreview!.places,
                            events: _copyDragPreview!.events,
                            data: _copyDragPreview!.data);
                      });
                    }
                  },
                  onHorizontalDragEnd: (details) {
                    if (!_canEdit) return;
                    if (_copyDragSource != u || _copyDragPreview == null) {
                      return;
                    }

                    final preview = _copyDragPreview!;
                    _copyDragSource = null;
                    _copyDragPreview = null;
                    _session.edit((plan) => plan.copy(activity.id, u.id,
                        start: preview.startTime, end: preview.endTime));
                  },
                  onHorizontalDragCancel: () {
                    if (_copyDragSource == u) {
                      setState(() {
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
    // --- OPTIMIZATION END ---

    return Container(
        height: 26,
        decoration: BoxDecoration(
            color: isHostingPreview && !activity.isHidden!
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
                    child: Center(
                        child: Text(userInfo.getInitials(),
                            style: TextStyle(
                                fontSize: 9,
                                color: avatarTextColor,
                                fontWeight: FontWeight.bold)))),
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
          ValueListenableBuilder<double>(
              valueListenable: _currentPanOffsetNotifier,
              // By passing the pre-built 'timelineContent' as the child,
              // the builder function only has to do a cheap transform,
              // not rebuild the entire timeline row on pan.
              child: timelineContent,
              builder: (context, currentPanOffsetValue, child) {
                return ClipRect(
                    child: Transform.translate(
                        offset: Offset(currentPanOffsetValue, 0),
                        child: child));
              }),
        ]));
  }
}
