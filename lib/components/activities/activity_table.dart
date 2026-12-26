import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';

import 'activity_model.dart';
import 'activity_projection.dart';
import 'volunteer_signup.dart';

class ActivityTable extends StatefulWidget {
  const ActivityTable({
    super.key,
    required this.activities,
    required this.places,
    required this.onEdit,
    this.query = '',
    this.participants = const {},
    this.onCancel,
  });

  final List<ActivityModel> activities;
  final String query;
  final List<ActivityPlaceModel> places;
  final ValueChanged<ActivityModel>? onEdit;
  final Map<String, List<Map>> participants;
  final void Function(String shift, Map participant)? onCancel;

  @override
  State<ActivityTable> createState() => _ActivityTableState();
}

class _ActivityTableState extends State<ActivityTable> {
  String? type;
  String? day;
  bool noShifts = false;
  bool? hidden;

  @override
  Widget build(BuildContext context) {
    final names = {for (final place in widget.places) place.id: place.title};
    final date = DateFormat.MMMEd(context.locale.toString()).add_Hm();
    final time = DateFormat.Hm(context.locale.toString());
    final dayFormat = DateFormat.yMMMd(context.locale.toString());
    final rows = [
      for (final activity in widget.activities)
        (activity: activity, signup: VolunteerSignup.fromActivity(activity)),
    ];
    final types = {
      for (final row in rows)
        if (row.activity.type case final value? when value.isNotEmpty) value,
    }.toList()..sort();
    final days = {
      for (final row in rows)
        for (final shift in row.signup.shifts) dayFormat.format(shift.start),
    }.toList();
    final activeType = types.contains(type) ? type : null;
    final activeDay = days.contains(day) ? day : null;
    final visible = filterActivityCatalog(
      rows.where(
        (row) =>
            (activeType == null || row.activity.type == activeType) &&
            (activeDay == null ||
                row.signup.shifts.any(
                  (shift) => dayFormat.format(shift.start) == activeDay,
                )) &&
            (!noShifts || row.signup.shifts.isEmpty) &&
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
                  if (day != null) noShifts = false;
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
                selected: noShifts,
                onSelected: (value) => setState(() {
                  noShifts = value;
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
                    final (activity: activity, signup: signup) = visible[index];
                    final title = activity.title ?? '';
                    final place = names[signup.placeId];
                    final summary = [
                      if (activity.type case final type? when type.isNotEmpty)
                        type,
                      if (place != null) place,
                      signup.shifts.isEmpty
                          ? 'VolunteerSignup.noShifts'.tr()
                          : 'VolunteerSignup.shiftCount'.tr(
                              namedArgs: {'count': '${signup.shifts.length}'},
                            ),
                      if (signup.shifts.isNotEmpty)
                        '${signup.shifts.fold<int>(0, (total, shift) => total + (widget.participants[shift.id]?.length ?? 0))}/${signup.shifts.fold<int>(0, (total, shift) => total + shift.capacity)}',
                      'VolunteerSignup.${activity.isHidden == true ? 'hidden' : 'visible'}'
                          .tr(),
                    ].join(' · ');
                    return ExpansionTile(
                      key: ValueKey('activity-table-${activity.id}'),
                      title: Text(title),
                      subtitle: Text(summary),
                      trailing: IconButton(
                        tooltip: 'VolunteerSignup.edit'.tr(),
                        onPressed: widget.onEdit == null
                            ? null
                            : () => widget.onEdit!(activity),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      children: [
                        if (signup.shifts.isEmpty && widget.onEdit != null)
                          TextButton.icon(
                            icon: const Icon(Icons.add),
                            label: Text('VolunteerSignup.addShift'.tr()),
                            onPressed: () => widget.onEdit!(activity),
                          ),
                        for (final shift in signup.shifts)
                          ExpansionTile(
                            title: Text(
                              '${date.format(shift.start)} – '
                              '${shift.start.day == shift.end.day ? time.format(shift.end) : date.format(shift.end)}',
                            ),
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
