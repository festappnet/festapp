import 'package:fstapp/services/utilities_all.dart';

import 'activity_model.dart';

String _normalize(String? value) =>
    Utilities.removeDiacritics((value ?? '').toLowerCase());

List<T> filterActivityCatalog<T>(
  Iterable<T> entries,
  String query,
  String? Function(T) label,
) {
  final filter = _normalize(query.trim());
  if (filter.isEmpty) return entries.toList();
  return entries
      .where((item) => _normalize(label(item)).contains(filter))
      .toList();
}

class ActivityProjection {
  ActivityProjection(Iterable<ActivityModel> activities, String query)
    : _filter = _normalize(query) {
    for (final activity in activities) {
      activityById[activity.id] = activity;
      final allRows = <String, List<ActivityAssignmentModel>>{};
      final matchingRows = <String, List<ActivityAssignmentModel>>{};
      final titleMatches = matchesTitle(activity);
      for (final item
          in activity.assignments ?? const <ActivityAssignmentModel>[]) {
        final userId = item.userInfo;
        if (userId == null) continue;
        final start = item.startTime;
        final end = item.endTime;
        if (start != null && end != null) {
          final duration = end.difference(start);
          hours.update(
            userId,
            (total) => total + duration,
            ifAbsent: () => duration,
          );
          assignmentsByUser.putIfAbsent(userId, () => []).add(item);
        }
        if (item.user == null || start == null || end == null) continue;
        allRows.putIfAbsent(userId, () => []).add(item);
        if (titleMatches || _matchesAssignment(item)) {
          matchingRows.putIfAbsent(userId, () => []).add(item);
        }
      }
      if (!titleMatches && matchingRows.isEmpty) continue;
      visibleActivities.add(activity);
      final order =
          [
            for (final id in matchingRows.keys)
              (
                id: id,
                name: allRows[id]!.first.user!.toFullNameString().toLowerCase(),
                rank:
                    (allRows[id]!.any((item) => item.places.isNotEmpty)
                        ? 2
                        : 0) +
                    (allRows[id]!.any((item) => item.events.isNotEmpty)
                        ? 1
                        : 0),
              ),
          ]..sort((a, b) {
            final rank = b.rank.compareTo(a.rank);
            return rank == 0 ? a.name.compareTo(b.name) : rank;
          });
      rows[activity.id] = [for (final user in order) matchingRows[user.id]!];
    }
  }

  final String _filter;
  final visibleActivities = <ActivityModel>[];
  final activityById = <String, ActivityModel>{};
  final rows = <String, List<List<ActivityAssignmentModel>>>{};
  final hours = <String, Duration>{};
  final assignmentsByUser = <String, List<ActivityAssignmentModel>>{};

  bool matchesTitle(ActivityModel activity) =>
      _normalize(activity.title).contains(_filter);

  bool matchesUser(ActivityUserInfoModel user) =>
      _normalize(user.toFullNameString()).contains(_filter);

  bool _matchesAssignment(ActivityAssignmentModel item) =>
      matchesUser(item.user!) ||
      item.places.any((place) => _normalize(place.title).contains(_filter)) ||
      item.events.any((event) => _normalize(event.title).contains(_filter));
}
