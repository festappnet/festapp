import 'package:collection/collection.dart';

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

/// Commands on the working graph. Callers hold stable IDs across async inputs.
class ActivityPlan {
  ActivityPlan(this._activities);

  final List<ActivityModel> _activities;

  ActivityModel? _activity(String id) =>
      _activities.firstWhereOrNull((activity) => activity.id == id);

  ActivityAssignmentModel? _assignment(String activityId, String id) =>
      _activity(activityId)?.assignments?.firstWhereOrNull((item) => item.id == id);

  int get length => _activities.length;

  bool add(ActivityModel activity) {
    _activities.add(activity);
    return true;
  }

  bool rename(String id, String title) {
    final activity = _activity(id);
    if (activity == null || activity.title == title || title.isEmpty) return false;
    activity.title = title;
    return true;
  }

  bool describe(String id, String html) {
    final activity = _activity(id);
    if (activity == null || activity.description == html) return false;
    activity.description = html;
    return true;
  }

  bool toggleVisibility(String id) {
    final activity = _activity(id);
    if (activity == null) return false;
    activity.isHidden = activity.isHidden != true;
    return true;
  }

  bool removeActivities(Set<String> ids) {
    final count = _activities.length;
    _activities.removeWhere((activity) => ids.contains(activity.id));
    if (_activities.length == count) return false;
    _numberActivities();
    return true;
  }

  void _numberActivities() {
    for (var index = 0; index < _activities.length; index++) {
      _activities[index].order = index;
    }
  }

  bool reorder(String id, String anchorId, {required bool after}) {
    if (id == anchorId) return false;
    final activity = _activity(id);
    final anchor = _activity(anchorId);
    if (activity == null || anchor == null) return false;
    _activities.remove(activity);
    _activities.insert(_activities.indexOf(anchor) + (after ? 1 : 0), activity);
    _numberActivities();
    return true;
  }

  bool assign(String activityId, ActivityUserInfoModel user,
      DateTime start, DateTime end) {
    final activity = _activity(activityId);
    if (activity == null || activity.isHidden == true || user.id == null) return false;
    (activity.assignments ??= []).add(ActivityAssignmentModel(
      activityId: activityId, userInfo: user.id, user: user,
      startTime: start, endTime: end,
    ));
    return true;
  }

  bool retime(String activityId, String id, DateTime start, DateTime end) {
    final item = _assignment(activityId, id);
    if (item == null || _activity(activityId)?.isHidden == true ||
        (item.startTime == start && item.endTime == end)) return false;
    item.startTime = start;
    item.endTime = end;
    return true;
  }

  bool copy(String activityId, String id, {
    ActivityUserInfoModel? user, DateTime? start, DateTime? end,
  }) {
    final item = _assignment(activityId, id);
    if (item == null || (user == null && _activity(activityId)?.isHidden == true)) return false;
    _activity(activityId)!.assignments!.add(ActivityAssignmentModel(
      activityId: activityId,
      userInfo: user?.id ?? item.userInfo,
      user: user ?? item.user,
      startTime: start ?? item.startTime,
      endTime: end ?? item.endTime,
      places: List.of(item.places),
      events: List.of(item.events),
    ));
    return true;
  }

  bool copyToUser(ActivityUserInfoModel user, Iterable<ActivityAssignmentModel> source) {
    var changed = false;
    for (final item in source) {
      if (item.activityId != null && copy(item.activityId!, item.id, user: user)) {
        changed = true;
      }
    }
    return changed;
  }

  bool removeAssignments(Iterable<ActivityAssignmentModel> items) {
    final ids = items.map((item) => item.id).toSet();
    var changed = false;
    for (final activity in _activities) {
      final assignments = activity.assignments;
      if (assignments == null) continue;
      final count = assignments.length;
      assignments.removeWhere((item) => ids.contains(item.id));
      if (assignments.length != count) changed = true;
    }
    return changed;
  }

  bool removeUser(String activityId, String? userId) {
    final assignments = _activity(activityId)?.assignments;
    if (assignments == null) return false;
    final count = assignments.length;
    assignments.removeWhere((item) => item.userInfo == userId);
    return assignments.length != count;
  }

  bool changeLink(String activityId, String id, Object target, {required bool add}) {
    final item = _assignment(activityId, id);
    if (item == null) return false;
    return switch (target) {
      ActivityPlaceModel(:final id) => _changeLink(item.places, target, (p) => p.id == id, add),
      ActivityEventModel(:final id) => _changeLink(item.events, target, (e) => e.id == id, add),
      _ => false,
    };
  }

  static bool _changeLink<T>(List<T> links, T target, bool Function(T) matches, bool add) {
    final index = links.indexWhere(matches);
    if (add && index < 0) {
      links.add(target);
      return true;
    }
    if (!add && index >= 0) {
      links.removeAt(index);
      return true;
    }
    return false;
  }
}
