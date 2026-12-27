import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_model.dart';
import 'activity_projection.dart';
import 'constants.dart';
import 'volunteer_signup.dart';

const _compactAction = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(28, 28)),
  padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

typedef EditVolunteerRosterTime = void Function(
  ActivityModel activity,
  List<ActivityAssignmentModel> assignments,
  VolunteerParticipantTime? time,
);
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
    this.onRemoveAssignments,
    this.onEditTime,
    this.onEditOffer,
    this.onAddOffer,
  });

  final List<ActivityModel> activities;
  final String query;
  final List<ActivityPlaceModel> places;
  final ValueChanged<ActivityModel>? onEdit;
  final Map<String, List<Map>> participants;
  final Map<String, Map<String, PublishedActivityParticipant>>
  publishedParticipants;
  final void Function(String shift, Map participant)? onCancel;
  final ValueChanged<List<ActivityAssignmentModel>>? onRemoveAssignments;
  final EditVolunteerRosterTime? onEditTime;
  final void Function(ActivityModel, String)? onEditOffer;
  final ValueChanged<ActivityModel>? onAddOffer;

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
        isDense: true,
        value: selected,
        hint: Text('VolunteerSignup.$key'.tr()),
        items: [
          DropdownMenuItem(child: Text('VolunteerSignup.$key'.tr())),
          for (final option in options)
            DropdownMenuItem(value: option, child: Text(option)),
        ],
        onChanged: onChanged,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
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
                isDense: true,
                value: hidden,
                hint: Text('VolunteerSignup.status'.tr()),
                items: [
                  DropdownMenuItem(child: Text('VolunteerSignup.status'.tr())),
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
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                    final assignmentsByPerson =
                        <String, List<ActivityAssignmentModel>>{};
                    for (final item
                        in activity.assignments ??
                            const <ActivityAssignmentModel>[]) {
                      final id = item.userInfo ?? item.user?.id;
                      if (id != null)
                        (assignmentsByPerson[id] ??= []).add(item);
                    }
                    final peopleBySchedule =
                        <
                          String,
                          ({
                            List<MapEntry<String, String>> people,
                            List<VolunteerParticipantTime> manual,
                            List<VolunteerParticipantTime> bookings,
                            bool assigned,
                            bool registered,
                          })
                        >{};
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
                        people: [],
                        manual: manual,
                        bookings: bookings,
                        assigned: isAssigned,
                        registered: isRegistered,
                      );
                      group.people.add(person);
                    }
                    final colors = Theme.of(context).colorScheme;
                    final timeStyle = Theme.of(context).textTheme.titleSmall;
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
                    final canAddOffer =
                        widget.onAddOffer != null &&
                        activity.isHidden != true &&
                        signup.shifts.length < 100;
                    final addLabel = 'VolunteerSignup.addOffer'.tr();
                    return ExpansionTile(
                      key: ValueKey('activity-table-${activity.id}'),
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      minTileHeight: 40,
                      title: Row(
                        children: [
                          Expanded(child: Text(title)),
                          if (canAddOffer)
                            if (MediaQuery.sizeOf(context).width >= 600)
                              TextButton.icon(
                                style: _compactAction,
                                onPressed: () => widget.onAddOffer!(activity),
                                icon: const Icon(Icons.add, size: 16),
                                label: Text(addLabel),
                              )
                            else
                              IconButton(
                                tooltip: addLabel,
                                style: _compactAction,
                                onPressed: () => widget.onAddOffer!(activity),
                                icon: const Icon(Icons.add, size: 16),
                              ),
                        ],
                      ),
                      subtitle: Text(summary),
                      leading: IconButton(
                        tooltip: 'VolunteerSignup.edit'.tr(),
                        style: _compactAction,
                        onPressed: widget.onEdit == null
                            ? null
                            : () => widget.onEdit!(activity),
                        icon: const Icon(Icons.edit_outlined, size: 18),
                      ),
                      children: [
                        for (final group in peopleBySchedule.values)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.fromLTRB(8, 2, 8, 4),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: colors.surfaceContainerLow,
                              border: Border.all(color: colors.outlineVariant),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (group.assigned)
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 2,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        'VolunteerSignup.assignedParticipant'
                                            .tr(),
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                      if (group.manual.isEmpty)
                                        Text(
                                          'VolunteerSignup.noShifts'.tr(),
                                          style: timeStyle,
                                        ),
                                      for (final term in group.manual)
                                        if (widget.onEditTime != null &&
                                            activity.isHidden != true)
                                          OutlinedButton.icon(
                                            style: _compactAction,
                                            icon: const Icon(
                                              Icons.schedule,
                                              size: 16,
                                            ),
                                            label: Text(
                                              formatTerm(term.start, term.end),
                                              style: timeStyle,
                                            ),
                                            onPressed: () => widget.onEditTime!(
                                              activity,
                                              [
                                                for (final person
                                                    in group.people)
                                                  for (final item
                                                      in assignmentsByPerson[person
                                                              .key] ??
                                                          const <
                                                            ActivityAssignmentModel
                                                          >[])
                                                    if (item.startTime ==
                                                            term.start &&
                                                        item.endTime ==
                                                            term.end)
                                                      item,
                                              ],
                                              term,
                                            ),
                                          )
                                        else
                                          Text(
                                            formatTerm(term.start, term.end),
                                            style: timeStyle,
                                          ),
                                    ],
                                  ),
                                if (group.registered)
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 2,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        'VolunteerSignup.registeredParticipant'
                                            .tr(),
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                      for (final term in group.bookings)
                                        Text(
                                          formatTerm(term.start, term.end),
                                          style: timeStyle,
                                        ),
                                    ],
                                  ),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 2,
                                  children: [
                                    for (final person in group.people)
                                      _RosterBadge(
                                        id: person.key,
                                        name: person.value,
                                        onPressed:
                                            group.manual.isNotEmpty &&
                                                widget.onEditTime != null &&
                                                activity.isHidden != true
                                            ? () => widget.onEditTime!(
                                                activity,
                                                assignmentsByPerson[person
                                                    .key]!,
                                                null,
                                              )
                                            : null,
                                        deleteTooltip: 'VolunteerSignup.removeManualParticipant'
                                            .tr(),
                                        onDelete:
                                            group.assigned &&
                                                widget.onRemoveAssignments !=
                                                    null
                                            ? () => widget.onRemoveAssignments!(
                                                assignmentsByPerson[person
                                                    .key]!,
                                              )
                                            : null,
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        for (final shift in signup.shifts)
                          ExpansionTile(
                            dense: true,
                            visualDensity: VisualDensity.compact,
                            minTileHeight: 40,
                            title: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child:
                                  widget.onEditOffer != null &&
                                      (widget.participants[shift.id]?.isEmpty ??
                                          true)
                                  ? TextButton.icon(
                                      style: _compactAction,
                                      icon: const Icon(
                                        Icons.schedule,
                                        size: 18,
                                      ),
                                      label: Text(
                                        formatTerm(shift.start, shift.end),
                                        style: timeStyle,
                                      ),
                                      onPressed: () => widget.onEditOffer!(
                                        activity,
                                        shift.id,
                                      ),
                                    )
                                  : Text(
                                      formatTerm(shift.start, shift.end),
                                      style: timeStyle,
                                    ),
                            ),
                            subtitle: Text(
                              '${shift.difficulty.label} · '
                              '${'VolunteerSignup.points'.tr(namedArgs: {'count': '${shift.difficulty.points}'})} · '
                              '${widget.participants[shift.id]?.length ?? 0}/${shift.capacity}',
                            ),
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  0,
                                  16,
                                  12,
                                ),
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 2,
                                  children: [
                                    for (final person
                                        in widget.participants[shift.id] ??
                                            const <Map>[])
                                      _RosterBadge(
                                        id: person['user'] as String,
                                        name: person['name'] as String,
                                        deleteTooltip: 'VolunteerSignup.cancel'
                                            .tr(),
                                        onDelete: widget.onCancel == null
                                            ? null
                                            : () => widget.onCancel!(
                                                shift.id,
                                                person,
                                              ),
                                      ),
                                  ],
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

class _RosterBadge extends StatelessWidget {
  const _RosterBadge({
    required this.id,
    required this.name,
    required this.deleteTooltip,
    this.onDelete,
    this.onPressed,
  });

  final String id;
  final String name;
  final String deleteTooltip;
  final VoidCallback? onDelete;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final displayName = name.isEmpty
        ? 'VolunteerSignup.unnamedParticipant'.tr()
        : name;
    final initials = ActivityUserInfoModel(id: id, name: name).getInitials();
    final colors = ActivityConstants.darkUserColors;
    return InputChip(
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      avatarBoxConstraints: const BoxConstraints.tightFor(
        width: 18,
        height: 18,
      ),
      deleteIconBoxConstraints: const BoxConstraints.tightFor(
        width: 18,
        height: 18,
      ),
      deleteIcon: const Icon(Icons.close, size: 14),
      labelStyle: Theme.of(context).textTheme.bodySmall,
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 200),
        child: Text(displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      tooltip: displayName,
      avatar: CircleAvatar(
        backgroundColor: colors[id.hashCode % colors.length],
        foregroundColor: Colors.white,
        child: initials.isEmpty
            ? const Icon(Icons.person, size: 12)
            : Text(
                initials,
                maxLines: 1,
                softWrap: false,
                style: const TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w700,
                ),
              ),
      ),
      onPressed: onPressed,
      onDeleted: onDelete,
      deleteButtonTooltipMessage: deleteTooltip,
    );
  }
}
