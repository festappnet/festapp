import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_model.dart';
import 'activity_projection.dart';
import 'constants.dart';
import 'volunteer_signup.dart';

class VolunteerTableContent extends StatelessWidget {
  const VolunteerTableContent({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1440),
      child: child,
    ),
  );
}

const _compactAction = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(28, 28)),
  padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

typedef AddVolunteerToTerm = void Function(
  ActivityModel activity,
  VolunteerParticipantTime time,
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
    this.onAddParticipant,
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
  final AddVolunteerToTerm? onAddParticipant;

  @override
  State<ActivityTable> createState() => _ActivityTableState();
}

class _ActivityTableState extends State<ActivityTable> {
  String? type;
  String? day;
  bool noTerms = false;
  bool? hidden;

  @override
  Widget build(BuildContext context) =>
      VolunteerTableContent(child: _buildTable(context));

  Widget _buildTable(BuildContext context) {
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
      (row) {
        final published = widget.publishedParticipants[row.activity.id];
        return [
          row.activity.title,
          row.activity.type,
          names[row.signup.placeId],
          row.signup.description,
          for (final item
              in row.activity.assignments ??
                  const <ActivityAssignmentModel>[]) ...[
            published?[item.userInfo ?? item.user?.id]?.name ??
                item.user?.toFullNameString(),
            for (final place in item.places) place.title,
            for (final event in item.events) ...[
              event.title,
              event.place?.title,
            ],
          ],
          for (final shift in row.signup.shifts)
            for (final person in widget.participants[shift.id] ?? const <Map>[])
              person['name'] as String?,
          for (final person
              in published?.values ?? const <PublishedActivityParticipant>[])
            if (person.registered) person.name,
        ].nonNulls.join(' ');
      },
    );

    Widget filter(
      String key,
      List<String> options,
      String? selected,
      ValueChanged<String?> onChanged,
    ) {
      final label = 'VolunteerSignup.$key'.tr();
      return DropdownButton<String>(
        isDense: true,
        isExpanded: true,
        value: selected,
        hint: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        items: [
          DropdownMenuItem(child: Text(label)),
          for (final option in options)
            DropdownMenuItem(
              value: option,
              child: Tooltip(
                message: option,
                child: Text(
                  option,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
        ],
        onChanged: onChanged,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              const gap = 12.0;
              final width = constraints.maxWidth;
              final textScale = MediaQuery.textScalerOf(context);
              final preferred = textScale.scale(184).clamp(184.0, 248.0);
              final filterWidth = width < textScale.scale(264)
                  ? width
                  : ((width - gap) / 2).clamp(0.0, preferred).toDouble();
              Widget control(Widget child) =>
                  SizedBox(width: filterWidth, child: child);
              return Wrap(
                spacing: gap,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  control(
                    filter(
                      'day',
                      days,
                      activeDay,
                      (value) => setState(() {
                        day = value;
                        if (day != null) noTerms = false;
                      }),
                    ),
                  ),
                  control(
                    filter(
                      'type',
                      types,
                      activeType,
                      (value) => setState(() => type = value),
                    ),
                  ),
                  control(
                    DropdownButton<bool>(
                      isDense: true,
                      isExpanded: true,
                      value: hidden,
                      hint: Text('VolunteerSignup.status'.tr()),
                      items: [
                        DropdownMenuItem(
                          child: Text('VolunteerSignup.status'.tr()),
                        ),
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
              );
            },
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
                    final rosters = <VolunteerParticipantTime?, _TermPeople>{};
                    final registered = <String>{};
                    final offered = <(String, VolunteerParticipantTime)>{};
                    for (final assignment
                        in activity.assignments ??
                            const <ActivityAssignmentModel>[]) {
                      final id = assignment.userInfo ?? assignment.user?.id;
                      if (id == null) continue;
                      final group = rosters[_assignmentTime(assignment)] ??=
                          _TermPeople();
                      (group.assignments[id] ??= []).add(assignment);
                      group.names[id] =
                          published?[id]?.name ??
                          assignment.user?.toFullNameString() ??
                          '';
                    }
                    for (final shift in signup.shifts) {
                      final term = (start: shift.start, end: shift.end);
                      final group = rosters[term] ??= _TermPeople();
                      final participants = <String, Map>{
                        for (final person
                            in widget.participants[shift.id] ?? const <Map>[])
                          person['user'] as String: person,
                      };
                      group.offers.add((
                        shift: shift,
                        participants: participants,
                      ));
                      for (final entry in participants.entries) {
                        registered.add(entry.key);
                        offered.add((entry.key, term));
                        group.names[entry.key] = entry.value['name'] as String;
                      }
                    }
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
                        if (term != null && offered.contains((entry.key, term)))
                          continue;
                        final group = rosters[term] ??= _TermPeople();
                        group.names[entry.key] = entry.value.name;
                      }
                    }
                    final people = {
                      for (final group in rosters.values) ...group.names.keys,
                    };
                    String formatTerm(VolunteerParticipantTime? term) {
                      if (term == null) return 'VolunteerSignup.noShifts'.tr();
                      final (:start, :end) = term;
                      return '${date.format(start)} – '
                          '${DateUtils.isSameDay(start, end) ? time.format(end) : date.format(end)}';
                    }

                    final orderedTerms = rosters.keys.toList()
                      ..sort((a, b) {
                        if (a == null) return b == null ? 0 : 1;
                        if (b == null) return -1;
                        final start = a.start.compareTo(b.start);
                        return start == 0 ? a.end.compareTo(b.end) : start;
                      });
                    String offerLabel(_TermOffer offer) => [
                      'VolunteerSignup.registrationCount'.tr(
                        namedArgs: {
                          'count':
                              '${offer.participants.length}/${offer.shift.capacity}',
                        },
                      ),
                      offer.shift.difficulty.label,
                      'VolunteerSignup.points'.tr(
                        namedArgs: {
                          'count': '${offer.shift.difficulty.points}',
                        },
                      ),
                    ].join(' · ');
                    String numberedOffer(int index, _TermOffer offer) =>
                        '${index + 1}. ${offerLabel(offer)}';

                    Widget termRow(
                      VolunteerParticipantTime? term,
                      _TermPeople group,
                    ) {
                      final onEditTime = widget.onEditTime;
                      final editTime =
                          term == null ||
                              onEditTime == null ||
                              activity.isHidden == true ||
                              group.assignments.isEmpty
                          ? null
                          : (List<ActivityAssignmentModel> assignments) =>
                                onEditTime(activity, assignments, term);
                      final editableOffers = [
                        for (final (index, offer) in group.offers.indexed)
                          if (widget.onEditOffer != null &&
                              offer.participants.isEmpty)
                            (index, offer),
                      ];
                      final editSingleOffer =
                          editTime == null &&
                          group.offers.length == 1 &&
                          editableOffers.isNotEmpty;
                      final editTimeLabel = 'VolunteerSignup.editAssignmentTime'
                          .tr();
                      final editOfferLabel = 'VolunteerSignup.shift'.tr();
                      return _TermRoster(
                        key: PageStorageKey((activity.id, term)),
                        onAdd:
                            term == null ||
                                activity.isHidden == true ||
                                widget.onAddParticipant == null
                            ? null
                            : () => widget.onAddParticipant!(activity, term),
                        title: formatTerm(term),
                        summaries: [
                          for (final offer in group.offers) offerLabel(offer),
                        ],
                        count: 'VolunteerSignup.participantCount'.tr(
                          namedArgs: {'count': '${group.names.length}'},
                        ),
                        editTooltip: editSingleOffer
                            ? editOfferLabel
                            : editTimeLabel,
                        onEdit: editTime != null
                            ? () => editTime(
                                group.assignments.values
                                    .expand((items) => items)
                                    .toList(),
                              )
                            : editSingleOffer
                            ? () => widget.onEditOffer!(
                                activity,
                                editableOffers.single.$2.shift.id,
                              )
                            : null,
                        offerActions: [
                          if (!editSingleOffer)
                            for (final (index, offer) in editableOffers)
                              TextButton.icon(
                                style: _compactAction,
                                onPressed: () => widget.onEditOffer!(
                                  activity,
                                  offer.shift.id,
                                ),
                                icon: const Icon(Icons.edit_outlined, size: 16),
                                label: Text(
                                  '$editOfferLabel · ${group.offers.length == 1 ? offerLabel(offer) : numberedOffer(index, offer)}',
                                ),
                              ),
                        ],
                        badges: () => [
                          for (final person in _sortPeople(group.names))
                            _RosterBadge(
                              id: person.key,
                              name: person.value,
                              onPressed:
                                  editTime == null ||
                                      !group.assignments.containsKey(person.key)
                                  ? null
                                  : () => editTime(
                                      group.assignments[person.key]!,
                                    ),
                              removalActions: [
                                if (widget.onRemoveAssignments != null &&
                                    group.assignments.containsKey(person.key))
                                  (
                                    'VolunteerSignup.removeManualParticipant'
                                        .tr(),
                                    () => widget.onRemoveAssignments!(
                                      group.assignments[person.key]!,
                                    ),
                                  ),
                                for (final (index, offer)
                                    in group.offers.indexed)
                                  if (widget.onCancel != null &&
                                      offer.participants.containsKey(
                                        person.key,
                                      ))
                                    (
                                      group.offers.length == 1
                                          ? 'VolunteerSignup.cancel'.tr()
                                          : '${'VolunteerSignup.cancel'.tr()} · ${numberedOffer(index, offer)}',
                                      () => widget.onCancel!(
                                        offer.shift.id,
                                        offer.participants[person.key]!,
                                      ),
                                    ),
                              ],
                            ),
                        ],
                      );
                    }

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
                      shape: const Border(),
                      collapsedShape: const Border(),
                      title: LayoutBuilder(
                        builder: (context, constraints) {
                          final showLabel =
                              constraints.maxWidth >=
                              MediaQuery.textScalerOf(context).scale(480);
                          return Row(
                            children: [
                              Expanded(child: Text(title)),
                              if (canAddOffer)
                                if (showLabel)
                                  TextButton.icon(
                                    style: _compactAction,
                                    onPressed: () =>
                                        widget.onAddOffer!(activity),
                                    icon: const Icon(Icons.add, size: 16),
                                    label: Text(addLabel),
                                  )
                                else
                                  IconButton(
                                    tooltip: addLabel,
                                    style: _compactAction,
                                    onPressed: () =>
                                        widget.onAddOffer!(activity),
                                    icon: const Icon(Icons.add, size: 16),
                                  ),
                            ],
                          );
                        },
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
                        if (orderedTerms.isEmpty)
                          _RosterMessage('VolunteerSignup.emptyActivity'.tr()),
                        for (final (index, term) in orderedTerms.indexed) ...[
                          if (index > 0) const Divider(height: 1, indent: 16),
                          termRow(term, rosters[term]!),
                        ],
                      ],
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

typedef _TermOffer = ({VolunteerShift shift, Map<String, Map> participants});

class _TermPeople {
  final names = <String, String>{};
  final assignments = <String, List<ActivityAssignmentModel>>{};
  final offers = <_TermOffer>[];
}

class _RosterMessage extends StatelessWidget {
  const _RosterMessage(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 16, 8),
      child: Text(message, style: Theme.of(context).textTheme.bodySmall),
    ),
  );
}

class _TermRoster extends StatelessWidget {
  const _TermRoster({
    super.key,
    required this.title,
    required this.summaries,
    required this.offerActions,
    required this.count,
    required this.badges,
    this.editTooltip,
    this.onEdit,
    this.onAdd,
  });

  final String title;
  final List<String> summaries;
  final List<Widget> offerActions;
  final String count;
  final List<Widget> Function() badges;
  final String? editTooltip;
  final VoidCallback? onEdit;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 0, 0),
      child: ExpansionTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        minTileHeight: 40,
        shape: const Border(),
        collapsedShape: const Border(),
        title: Text(title, style: theme.textTheme.titleSmall),
        subtitle: Wrap(
          spacing: 10,
          children: [
            Text(count, style: const TextStyle(fontWeight: FontWeight.w600)),
            for (final summary in summaries) Text(summary),
          ],
        ),
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (onEdit != null)
              IconButton(
                tooltip: editTooltip,
                style: _compactAction,
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: onEdit,
              )
            else if (onAdd == null)
              const Icon(Icons.schedule, size: 18),
            if (onAdd != null)
              IconButton(
                tooltip: 'VolunteerSignup.addParticipant'.tr(),
                style: _compactAction,
                icon: const Icon(Icons.add, size: 18),
                onPressed: onAdd,
              ),
          ],
        ),
        children: [
          if (offerActions.isNotEmpty)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Wrap(children: offerActions),
            ),
          Builder(
            builder: (context) {
              final people = badges();
              if (people.isEmpty) {
                return _RosterMessage('VolunteerSignup.emptyRoster'.tr());
              }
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
    required this.removalActions,
    this.onPressed,
  });

  final String id;
  final String name;
  final List<(String, VoidCallback)> removalActions;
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
      padding: const EdgeInsetsDirectional.only(start: 4),
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      avatarBoxConstraints: const BoxConstraints.tightFor(
        width: 20,
        height: 20,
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
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    initials,
                    maxLines: 1,
                    softWrap: false,
                    style: const TextStyle(
                      fontSize: 10,
                      height: 1,
                      letterSpacing: 0,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
      ),
      onPressed: onPressed,
      onDeleted: removalActions.isEmpty
          ? null
          : removalActions.length == 1
          ? removalActions.single.$2
          : () async {
              final action = await showDialog<VoidCallback>(
                context: context,
                builder: (context) => AppSimpleDialog(
                  title: Text(displayName),
                  children: [
                    for (final (label, action) in removalActions)
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, action),
                        child: Text(label),
                      ),
                  ],
                ),
              );
              if (context.mounted) action?.call();
            },
      deleteButtonTooltipMessage: removalActions.length == 1
          ? removalActions.single.$1
          : 'VolunteerSignup.removeParticipant'.tr(),
    );
  }
}
