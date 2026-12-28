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
  VolunteerParticipantTime time,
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
      for (final assignment
          in activity.assignments ?? const <ActivityAssignmentModel>[]) {
        if (_assignmentTime(assignment) case final term?) terms.add(term);
      }
      final published = widget.publishedParticipants[activity.id];
      if (published != null) {
        terms.addAll(
          published.values.expand((person) => person.registrationTimes),
        );
      }
      return (activity: activity, signup: signup, terms: terms);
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
                    final (:activity, :signup, :terms) = visible[index];
                    final title = activity.title ?? '';
                    final place = names[signup.placeId];
                    final published = widget.publishedParticipants[activity.id];
                    final people = <String>{};
                    final registered = <String>{};
                    final manual =
                        <
                          VolunteerParticipantTime?,
                          Map<String, List<ActivityAssignmentModel>>
                        >{};
                    for (final assignment
                        in activity.assignments ??
                            const <ActivityAssignmentModel>[]) {
                      final id = assignment.userInfo ?? assignment.user?.id;
                      if (id == null) continue;
                      people.add(id);
                      final roster = manual[_assignmentTime(assignment)] ??= {};
                      (roster[id] ??= []).add(assignment);
                    }

                    String formatTerm(VolunteerParticipantTime? term) {
                      if (term == null) return 'VolunteerSignup.noShifts'.tr();
                      final (:start, :end) = term;
                      return '${date.format(start)} – '
                          '${DateUtils.isSameDay(start, end) ? time.format(end) : date.format(end)}';
                    }

                    final termRows = <(VolunteerParticipantTime?, Widget)>[];
                    for (final MapEntry(key: term, value: roster)
                        in manual.entries) {
                      final onEditTime = widget.onEditTime;
                      final editTime =
                          term == null ||
                              onEditTime == null ||
                              activity.isHidden == true
                          ? null
                          : (List<ActivityAssignmentModel> assignments) =>
                                onEditTime(activity, assignments, term);
                      final names = {
                        for (final entry in roster.entries)
                          entry.key:
                              published?[entry.key]?.name ??
                              entry.value.first.user?.toFullNameString() ??
                              '',
                      };
                      termRows.add((
                        term,
                        _TermRoster(
                          key: PageStorageKey((activity.id, 'manual', term)),
                          title: formatTerm(term),
                          subtitle: 'VolunteerSignup.assignedParticipant'.tr(),
                          count: 'VolunteerSignup.participantCount'.tr(
                            namedArgs: {'count': '${roster.length}'},
                          ),
                          editTooltip: 'VolunteerSignup.editAssignmentTime'
                              .tr(),
                          onEdit: editTime == null
                              ? null
                              : () => editTime(
                                  roster.values
                                      .expand((items) => items)
                                      .toList(),
                                ),
                          badges: () => [
                            for (final person in _sortPeople(names))
                              _RosterBadge(
                                id: person.key,
                                name: person.value,
                                onPressed: editTime == null
                                    ? null
                                    : () => editTime(roster[person.key]!),
                                deleteTooltip:
                                    'VolunteerSignup.removeManualParticipant'
                                        .tr(),
                                onDelete: widget.onRemoveAssignments == null
                                    ? null
                                    : () => widget.onRemoveAssignments!(
                                        roster[person.key]!,
                                      ),
                              ),
                          ],
                        ),
                      ));
                    }

                    final offeredRegistrations =
                        <(String, VolunteerParticipantTime)>{};
                    for (final shift in signup.shifts) {
                      final term = (start: shift.start, end: shift.end);
                      final roster = <String, Map>{
                        for (final person
                            in widget.participants[shift.id] ?? const <Map>[])
                          person['user'] as String: person,
                      };
                      registered.addAll(roster.keys);
                      offeredRegistrations.addAll(
                        roster.keys.map((id) => (id, term)),
                      );
                      final count = '${roster.length}/${shift.capacity}';
                      termRows.add((
                        term,
                        _TermRoster(
                          key: PageStorageKey((activity.id, 'offer', shift.id)),
                          title: formatTerm(term),
                          subtitle:
                              '${'VolunteerSignup.registeredParticipant'.tr()} · '
                              '${shift.difficulty.label} · '
                              '${'VolunteerSignup.points'.tr(namedArgs: {'count': '${shift.difficulty.points}'})}',
                          count: 'VolunteerSignup.registrationCount'.tr(
                            namedArgs: {'count': count},
                          ),
                          editTooltip: 'VolunteerSignup.edit'.tr(),
                          onEdit: widget.onEditOffer != null && roster.isEmpty
                              ? () => widget.onEditOffer!(activity, shift.id)
                              : null,
                          badges: () => [
                            for (final person in _sortPeople(
                              roster.map(
                                (id, data) =>
                                    MapEntry(id, data['name'] as String),
                              ),
                            ))
                              _RosterBadge(
                                id: person.key,
                                name: person.value,
                                deleteTooltip: 'VolunteerSignup.cancel'.tr(),
                                onDelete: widget.onCancel == null
                                    ? null
                                    : () => widget.onCancel!(
                                        shift.id,
                                        roster[person.key]!,
                                      ),
                              ),
                          ],
                        ),
                      ));
                    }

                    final otherRegistrations =
                        <VolunteerParticipantTime?, Map<String, String>>{};
                    for (final entry
                        in published?.entries ??
                            const <
                              MapEntry<String, PublishedActivityParticipant>
                            >[]) {
                      if (!entry.value.registered) continue;
                      final hasOffer = registered.contains(entry.key);
                      registered.add(entry.key);
                      final times = entry.value.registrationTimes;
                      if (times.isEmpty && hasOffer) continue;
                      for (final term in times.isEmpty ? [null] : times) {
                        if (term != null &&
                            offeredRegistrations.contains((entry.key, term)))
                          continue;
                        (otherRegistrations[term] ??= {})[entry.key] =
                            entry.value.name;
                      }
                    }
                    for (final MapEntry(key: term, value: roster)
                        in otherRegistrations.entries) {
                      termRows.add((
                        term,
                        _TermRoster(
                          key: PageStorageKey((activity.id, 'published', term)),
                          title: formatTerm(term),
                          subtitle: 'VolunteerSignup.registeredParticipant'
                              .tr(),
                          count: 'VolunteerSignup.registrationCount'.tr(
                            namedArgs: {'count': '${roster.length}'},
                          ),
                          badges: () => [
                            for (final person in _sortPeople(roster))
                              _RosterBadge(
                                id: person.key,
                                name: person.value,
                                deleteTooltip: 'VolunteerSignup.cancel'.tr(),
                              ),
                          ],
                        ),
                      ));
                    }
                    people.addAll(registered);
                    termRows.sort((first, second) {
                      final a = first.$1;
                      final b = second.$1;
                      if (a == null) return b == null ? 0 : 1;
                      if (b == null) return -1;
                      final start = a.start.compareTo(b.start);
                      return start == 0 ? a.end.compareTo(b.end) : start;
                    });
                    final summary = [
                      if (activity.type case final type? when type.isNotEmpty)
                        type,
                      if (place != null) place,
                      if (terms.isEmpty)
                        'VolunteerSignup.noShifts'.tr()
                      else if (terms.length == 1)
                        formatTerm(terms.single)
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
                      children: [for (final (_, row) in termRows) row],
                    );
                  },
                ),
        ),
      ],
    );
  }
}

VolunteerParticipantTime? _assignmentTime(ActivityAssignmentModel assignment) {
  final start = assignment.startTime;
  final end = assignment.endTime;
  return start != null && end != null && end.isAfter(start)
      ? (start: start, end: end)
      : null;
}

List<MapEntry<String, String>> _sortPeople(Map<String, String> people) =>
    people.entries.toList()
      ..sort((first, second) => first.value.compareTo(second.value));

class _TermRoster extends StatelessWidget {
  const _TermRoster({
    super.key,
    required this.title,
    required this.subtitle,
    required this.count,
    required this.badges,
    this.editTooltip,
    this.onEdit,
  });

  final String title;
  final String subtitle;
  final String count;
  final List<Widget> Function() badges;
  final String? editTooltip;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 0, 0),
      child: ExpansionTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        minTileHeight: 40,
        shape: Border(
          bottom: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
        collapsedShape: Border(
          bottom: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
        title: Text(title, style: theme.textTheme.titleSmall),
        subtitle: Wrap(
          spacing: 10,
          children: [
            Text(count, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(subtitle),
          ],
        ),
        leading: onEdit == null
            ? const Icon(Icons.schedule, size: 18)
            : IconButton(
                tooltip: editTooltip,
                style: _compactAction,
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: onEdit,
              ),
        children: [
          Builder(
            builder: (context) {
              final people = badges();
              if (people.isEmpty) return const SizedBox.shrink();
              return Container(
                color: theme.colorScheme.surfaceContainerLow,
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Wrap(spacing: 6, runSpacing: 2, children: people),
              );
            },
          ),
        ],
      ),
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
