import 'activity_model.dart';

/// A content snapshot independent of the editor DTOs and server metadata.
class ActivityPlanSnapshot {
  ActivityPlanSnapshot(Iterable<ActivityModel> activities)
      : _activities = activities.map(_copyActivity).toList(growable: false);

  final List<ActivityModel> _activities;

  List<ActivityModel> materialize() => _activities.map(_copyActivity).toList();

  static ActivityModel _copyActivity(ActivityModel activity) => ActivityModel(
        id: activity.id,
        createdAt: activity.createdAt,
        updatedAt: activity.updatedAt,
        title: activity.title,
        description: activity.description,
        type: activity.type,
        occasion: activity.occasion,
        unit: activity.unit,
        isHidden: activity.isHidden,
        order: activity.order,
        data: _copyMap(activity.data),
        assignments: [
          for (final assignment in activity.assignments ?? <ActivityAssignmentModel>[])
            ActivityAssignmentModel(
              id: assignment.id,
              activityId: activity.id,
              userInfo: assignment.userInfo,
              user: assignment.user,
              startTime: assignment.startTime,
              endTime: assignment.endTime,
              title: assignment.title,
              description: assignment.description,
              data: _copyMap(assignment.data),
              places: List.of(assignment.places),
              events: List.of(assignment.events),
            ),
        ],
      );

  static Map<String, dynamic>? _copyMap(Map<String, dynamic>? data) =>
      data?.map((key, value) => MapEntry(key, _copyValue(value)));

  static Object? _copyValue(Object? value) => switch (value) {
        Map<String, dynamic> map => _copyMap(map),
        List list => list.map(_copyValue).toList(),
        _ => value,
      };
}
