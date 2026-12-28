import 'package:easy_localization/easy_localization.dart';

import 'package:fstapp/services/time_helper.dart';

import 'activity_model.dart';

typedef VolunteerParticipantTime = ({DateTime start, DateTime end});

enum VolunteerDifficulty {
  light(1),
  hard(2);

  const VolunteerDifficulty(this.points);
  final int points;

  String get label => 'VolunteerSignup.$name'.tr();
}

class VolunteerShift {
  const VolunteerShift({
    required this.id,
    required this.start,
    required this.end,
    required this.capacity,
    required this.difficulty,
  });

  final String id;
  final DateTime start;
  final DateTime end;
  final int capacity;
  final VolunteerDifficulty difficulty;

  static VolunteerShift? tryFromJson(Object? raw) {
    if (raw
        case {
          'id': final String id,
          'startUtc': final String startText,
          'endUtc': final String endText,
          'capacity': final int capacity,
          'difficulty': final String difficulty,
        }
        when difficulty == 'light' || difficulty == 'hard') {
      final start = DateTime.tryParse(startText);
      final end = DateTime.tryParse(endText);
      if (start != null && end != null && end.isAfter(start) && capacity > 0) {
        return VolunteerShift(
          id: id,
          start: start.toOccasionTime(),
          end: end.toOccasionTime(),
          capacity: capacity,
          difficulty: difficulty == 'hard'
              ? VolunteerDifficulty.hard
              : VolunteerDifficulty.light,
        );
      }
    }
    return null;
  }

  Map<String, Object> toJson() => {
    'id': id,
    'startUtc': start.toUtcFromOccasionTime().toIso8601String(),
    'endUtc': end.toUtcFromOccasionTime().toIso8601String(),
    'capacity': capacity,
    'difficulty': difficulty.name,
  };
}

class VolunteerSignup {
  const VolunteerSignup({
    this.placeId,
    this.description = '',
    this.difficulty = VolunteerDifficulty.light,
    this.shifts = const [],
  });

  static const key = 'volunteerSignup';

  final int? placeId;
  final String description;
  final VolunteerDifficulty difficulty;
  final List<VolunteerShift> shifts;

  factory VolunteerSignup.fromActivity(ActivityModel activity) {
    final data = activity.data?[key];
    if (data is! Map || data['version'] != 1) return const VolunteerSignup();
    final shifts = data['shifts'];
    return VolunteerSignup(
      placeId: data['placeId'] is int ? data['placeId'] as int : null,
      description: data['description'] is String
          ? data['description'] as String
          : '',
      difficulty: data['difficulty'] == 'hard'
          ? VolunteerDifficulty.hard
          : VolunteerDifficulty.light,
      shifts: [
        if (shifts is List)
          for (final shift in shifts)
            if (VolunteerShift.tryFromJson(shift) case final valid?) valid,
      ],
    );
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'placeId': placeId,
    'description': description,
    'difficulty': difficulty.name,
    'shifts': shifts.map((shift) => shift.toJson()).toList(),
  };
}
