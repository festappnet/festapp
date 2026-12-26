// activity_timeline_controller.dart
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'activity_projection.dart';

class ActivityTimelineController {
  final List<ActivityUserInfoModel> allUsers;
  final List<ActivityPlaceModel> allPlaces;
  final List<ActivityEventModel> allEvents;
  final Listenable planChanges;
  final ActivityProjection Function() readProjection;
  final String userFilter;
  final String placeFilter;
  final String eventFilter;
  final ValueChanged<String> onUserFilterChanged;
  final ValueChanged<String> onPlaceFilterChanged;
  final ValueChanged<String> onEventFilterChanged;
  final void Function(ActivityUserInfoModel) onUserDragStarted;
  final VoidCallback onUserDragEnd;
  final VoidCallback hideAssignmentDetailOverlay;
  final bool Function(ActivityUserInfoModel targetUser,
      List<ActivityAssignmentModel> assignmentsToCopy) onCopyAssignments;
  final bool Function(List<ActivityAssignmentModel>) onDeleteAssignments;
  final bool Function(ActivityAssignmentModel, Object)
      onRemoveLinkFromAssignment;

  final bool isDark;

  ActivityTimelineController({
    required this.allUsers,
    required this.allPlaces,
    required this.allEvents,
    required this.planChanges,
    required this.readProjection,
    required this.userFilter,
    required this.placeFilter,
    required this.eventFilter,
    required this.onUserFilterChanged,
    required this.onPlaceFilterChanged,
    required this.onEventFilterChanged,
    required this.onUserDragStarted,
    required this.onUserDragEnd,
    required this.onCopyAssignments,
    required this.onDeleteAssignments,
    required this.onRemoveLinkFromAssignment,
    required this.hideAssignmentDetailOverlay,
    required this.isDark,
  });

  Color get hintColor => isDark ? Colors.white54 : Colors.black54;
  Color get textColor => isDark ? Colors.white : Colors.black87;
}
