import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_model.dart';
import 'activity_projection.dart';
import 'volunteer_signup.dart';

typedef VolunteerParticipantTime = ({DateTime start, DateTime end});
typedef PublishedActivityParticipant = ({
  String name,
  bool registered,
  List<VolunteerParticipantTime> registrationTimes,
});

class ActivityTable extends StatefulWidget {
  const ActivityTable({
    super.key,
    required this.activities,
    required this.places,
    required this.onEdit,
    this.query = '',
    this.participants = const {},
    this.publishedParticipants = const {},
    this.onCancel,
  });

  final List<ActivityModel> activities;
  final String query;
  final List<ActivityPlaceModel> places;
  final ValueChanged<ActivityModel>? onEdit;
  final Map<String, List<Map>> participants;
  final Map<String, Map<String, PublishedActivityParticipant>>
  publishedParticipants;
  final void Function(String shift, Map participant)? onCancel;

  @override
  State<ActivityTable> createState() => _ActivityTableState();
}

class _ActivityTableState extends State<ActivityTable> {
  String? type;
  String? day;
  bool noTerms = false;
  bool? hidden;

  @override
  Widget build(BuildContext context) {
    final names = {for (final place in widget.places) place.id: place.title};
    final date = DateFormat.MMMEd(context.locale.toString()).add_Hm();
    final time = DateFormat.Hm(context.locale.toString());
    final dayFormat = DateFormat.yMMMd(context.locale.toString());
    final rows = widget.activities.map((activity) {
      final signup = VolunteerSignup.fromActivity(activity);
      final terms = <VolunteerParticipantTime>{
        for (final shift in signup.shifts) (start: shift.start, end: shift.end),
      };
      final manualTimes = <String, Set<VolunteerParticipantTime>>{};
      for (final assignment
          in activity.assignments ?? const <ActivityAssignmentModel>[]) {
        final start = assignment.startTime;
        final end = assignment.endTime;
        if (start == null || end == null || !end.isAfter(start)) continue;
        final term = (start: start, end: end);
        terms.add(term);
        final id = assignment.userInfo ?? assignment.user?.id;
        if (id != null) (manualTimes[id] ??= {}).add(term);
      }
      final published = widget.publishedParticipants[activity.id];
      if (published != null) {
        terms.addAll(
          published.values.expand((person) => person.registrationTimes),
        );
      }
      return (
        activity: activity,
        signup: signup,
        terms: terms,
        manualTimes: manualTimes,
      );
    }).toList();
    final types = {
      for (final row in rows)
        if (row.activity.type case final value? when value.isNotEmpty) value,
    }.toList()..sort();
    final days = {
      for (final row in rows)
        for (final term in row.terms) dayFormat.format(term.start),
    }.toList();
    final activeType = types.contains(type) ? type : null;
    final activeDay = days.contains(day) ? day : null;
    final visible = filterActivityCatalog(
      rows.where(
        (row) =>
            (activeType == null || row.activity.type == activeType) &&
            (activeDay == null ||
                row.terms.any(
                  (term) => dayFormat.format(term.start) == activeDay,
                )) &&
            (!noTerms || row.terms.isEmpty) &&
            (hidden == null || hidden == (row.activity.isHidden == true)),
      ),
      widget.query,
      (row) => [
        row.activity.title,
        row.activity.type,
        names[row.signup.placeId],
        row.signup.description,
      ].nonNulls.join(' '),
    );

    Widget filter(
      String key,
      List<String> options,
      String? selected,
      ValueChanged<String?> onChanged,
    ) {
      return DropdownButton<String>(
        value: selected,
        hint: Text('VolunteerSignup.$key'.tr()),
        items: [
          DropdownMenuItem(child: Text('VolunteerSignup.all'.tr())),
          for (final option in options)
            DropdownMenuItem(value: option, child: Text(option)),
        ],
        onChanged: onChanged,
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(
            spacing: 16,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              filter(
                'day',
                days,
                activeDay,
                (value) => setState(() {
                  day = value;
                  if (day != null) noTerms = false;
                }),
              ),
              filter(
                'type',
                types,
                activeType,
                (value) => setState(() => type = value),
              ),
              DropdownButton<bool>(
                value: hidden,
                hint: Text('VolunteerSignup.status'.tr()),
                items: [
                  DropdownMenuItem(child: Text('VolunteerSignup.all'.tr())),
                  DropdownMenuItem(
                    value: false,
                    child: Text('VolunteerSignup.visible'.tr()),
                  ),
                  DropdownMenuItem(
                    value: true,
                    child: Text('VolunteerSignup.hidden'.tr()),
                  ),
                ],
                onChanged: (value) => setState(() => hidden = value),
              ),
              FilterChip(
                label: Text('VolunteerSignup.noShifts'.tr()),
                selected: noTerms,
                onSelected: (value) => setState(() {
                  noTerms = value;
                  if (value) day = null;
                }),
              ),
            ],
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? Center(child: Text('VolunteerSignup.noActivities'.tr()))
              : ListView.separated(
                  key: const ValueKey('volunteer-activity-table'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    final (:activity, :signup, :terms, :manualTimes) =
                        visible[index];
                    final title = activity.title ?? '';
                    final place = names[signup.placeId];
                    final published = widget.publishedParticipants[activity.id];
                    final assigned = <String, String>{
                      for (final assignment
                          in activity.assignments ??
                              const <ActivityAssignmentModel>[])
                        if ((assignment.userInfo ?? assignment.user?.id)
                            case final id?)
                          id:
                              published?[id]?.name ??
                              assignment.user?.toFullNameString() ??
                              '',
                    };
                    final registered = published != null
                        ? {
                            for (final entry in published.entries)
                              if (entry.value.registered)
                                entry.key: entry.value.name,
                          }
                        : {
                            for (final shift in signup.shifts)
                              for (final person
                                  in widget.participants[shift.id] ??
                                      const <Map>[])
                                person['user'] as String:
                                    person['name'] as String,
                          };
                    final people = {...assigned, ...registered}.entries.toList()
                      ..sort(
                        (first, second) => first.value.compareTo(second.value),
                      );
                    String formatTerm(DateTime start, DateTime end) =>
                        '${date.format(start)} – '
                        '${DateUtils.isSameDay(start, end) ? time.format(end) : date.format(end)}';
                    List<VolunteerParticipantTime> ordered(
                      Iterable<VolunteerParticipantTime> times,
                    ) => times.toList()
                      ..sort((first, second) {
                        final byStart = first.start.compareTo(second.start);
                        return byStart == 0
                            ? first.end.compareTo(second.end)
                            : byStart;
                      });
                    String timeKey(
                      List<VolunteerParticipantTime> times,
                    ) => times
                        .map(
                          (term) =>
                              '${term.start.microsecondsSinceEpoch}:${term.end.microsecondsSinceEpoch}',
                        )
                        .join(',');
                    String withTimes(
                      String source,
                      List<VolunteerParticipantTime> times,
                    ) => [
                      'VolunteerSignup.$source'.tr(),
                      for (final term in times)
                        formatTerm(term.start, term.end),
                    ].join(' · ');
                    final peopleBySchedule =
                        <String, ({List<String> names, String detail})>{};
                    for (final person in people) {
                      final manual = ordered(
                        manualTimes[person.key] ?? const {},
                      );
                      final bookings = ordered(
                        published?[person.key]?.registrationTimes ?? const [],
                      );
                      final isAssigned = assigned.containsKey(person.key);
                      final isRegistered = registered.containsKey(person.key);
                      final key =
                          '$isAssigned/${timeKey(manual)}/$isRegistered/${timeKey(bookings)}';
                      final group = peopleBySchedule[key] ??= (
                        names: [],
                        detail: [
                          if (isAssigned)
                            withTimes('assignedParticipant', manual),
                          if (isRegistered)
                            withTimes('registeredParticipant', bookings),
                        ].join('\n'),
                      );
                      group.names.add(
                        person.value.isEmpty
                            ? 'VolunteerSignup.unnamedParticipant'.tr()
                            : person.value,
                      );
                    }
                    final summary = [
                      if (activity.type case final type? when type.isNotEmpty)
                        type,
                      if (place != null) place,
                      if (terms.isEmpty)
                        'VolunteerSignup.noShifts'.tr()
                      else if (terms.length == 1)
                        formatTerm(terms.single.start, terms.single.end)
                      else
                        'VolunteerSignup.differentTimes'.tr(),
                      'VolunteerSignup.participantCount'.tr(
                        namedArgs: {'count': '${people.length}'},
                      ),
                      if (signup.shifts.isNotEmpty || registered.isNotEmpty)
                        'VolunteerSignup.registrationCount'.tr(
                          namedArgs: {'count': '${registered.length}'},
                        ),
                      'VolunteerSignup.${activity.isHidden == true ? 'hidden' : 'visible'}'
                          .tr(),
                    ].join(' · ');
                    return ExpansionTile(
                      key: ValueKey('activity-table-${activity.id}'),
                      title: Text(title),
                      subtitle: Text(summary),
                      leading: IconButton(
                        tooltip: 'VolunteerSignup.edit'.tr(),
                        onPressed: widget.onEdit == null
                            ? null
                            : () => widget.onEdit!(activity),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      children: [
                        for (final group in peopleBySchedule.values)
                          ListTile(
                            dense: true,
                            title: Text(group.names.join(', ')),
                            subtitle: Text(group.detail),
                          ),
                        if (signup.shifts.isEmpty && widget.onEdit != null)
                          TextButton.icon(
                            icon: const Icon(Icons.add),
                            label: Text('VolunteerSignup.addShift'.tr()),
                            onPressed: () => widget.onEdit!(activity),
                          ),
                        for (final shift in signup.shifts)
                          ExpansionTile(
                            title: Text(formatTerm(shift.start, shift.end)),
                            subtitle: Text(
                              '${shift.difficulty.label} · '
                              '${'VolunteerSignup.points'.tr(namedArgs: {'count': '${shift.difficulty.points}'})} · '
                              '${widget.participants[shift.id]?.length ?? 0}/${shift.capacity}',
                            ),
                            children: [
                              for (final person
                                  in widget.participants[shift.id] ??
                                      const <Map>[])
                                ListTile(
                                  title: Text(person['name'] as String),
                                  trailing: IconButton(
                                    tooltip: 'VolunteerSignup.cancel'.tr(),
                                    onPressed: widget.onCancel == null
                                        ? null
                                        : () => widget.onCancel!(
                                            shift.id,
                                            person,
                                          ),
                                    icon: const Icon(
                                      Icons.person_remove_outlined,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }
}
