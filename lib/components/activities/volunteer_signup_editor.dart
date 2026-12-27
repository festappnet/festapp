import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'activity_model.dart';
import 'volunteer_signup.dart';

typedef ActivitySignupEdit = ({
  String title,
  String type,
  VolunteerSignup signup,
});

class VolunteerSignupEditor extends StatefulWidget {
  const VolunteerSignupEditor({
    super.key,
    required this.activity,
    required this.places,
    this.initialShiftId,
  });

  final ActivityModel activity;
  final List<ActivityPlaceModel> places;
  final String? initialShiftId;

  @override
  State<VolunteerSignupEditor> createState() => _VolunteerSignupEditorState();
}

class _VolunteerSignupEditorState extends State<VolunteerSignupEditor> {
  late final initial = VolunteerSignup.fromActivity(widget.activity);
  late final shifts = initial.shifts.toList();
  late String title = widget.activity.title ?? '';
  late String type = widget.activity.type ?? '';
  late String description = initial.description;
  late int? placeId = initial.placeId;
  late VolunteerDifficulty difficulty = initial.difficulty;

  @override
  void initState() {
    super.initState();
    final index = shifts.indexWhere(
      (shift) => shift.id == widget.initialShiftId,
    );
    if (index >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) editShift(index);
      });
    }
  }

  Future<void> editShift([int? index]) async {
    final current = index == null ? null : shifts[index];
    final shift = await showDialog<VolunteerShift>(
      context: context,
      builder: (_) =>
          _ShiftEditor(current: current, defaultDifficulty: difficulty),
    );
    if (!mounted || shift == null) return;
    setState(() {
      if (index == null) {
        shifts.add(shift);
      } else {
        shifts[index] = shift;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final date = DateFormat.MMMEd(context.locale.toString()).add_Hm();
    final selectedPlace =
        widget.places.any((place) => !place.isHidden && place.id == placeId)
        ? placeId
        : null;
    return AppAlertDialog(
      onClose: () => Navigator.pop(context),
      title: Text('VolunteerSignup.edit'.tr()),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: title,
                onChanged: (value) => setState(() => title = value),
                decoration: InputDecoration(
                  labelText: 'VolunteerSignup.title'.tr(),
                ),
              ),
              TextFormField(
                initialValue: type,
                onChanged: (value) => type = value,
                decoration: InputDecoration(
                  labelText: 'VolunteerSignup.type'.tr(),
                ),
              ),
              TextFormField(
                initialValue: description,
                onChanged: (value) => description = value,
                maxLines: 3,
                maxLength: 2000,
                decoration: InputDecoration(
                  labelText: 'VolunteerSignup.description'.tr(),
                ),
              ),
              DropdownButtonFormField<int>(
                initialValue: selectedPlace,
                decoration: InputDecoration(
                  labelText: 'VolunteerSignup.place'.tr(),
                ),
                items: [
                  for (final place in widget.places)
                    if (!place.isHidden && place.id != null)
                      DropdownMenuItem(
                        value: place.id,
                        child: Text(place.title ?? ''),
                      ),
                ],
                onChanged: (value) => setState(() => placeId = value),
              ),
              _DifficultyField(
                value: difficulty,
                onChanged: (value) => setState(() => difficulty = value),
              ),
              for (final (index, shift) in shifts.indexed)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${date.format(shift.start)} – ${date.format(shift.end)}',
                  ),
                  subtitle: Text(
                    '${shift.difficulty.label} · ${'VolunteerSignup.capacity'.tr(namedArgs: {'count': '${shift.capacity}'})}',
                  ),
                  onTap: () => editShift(index),
                  trailing: IconButton(
                    tooltip: 'VolunteerSignup.remove'.tr(),
                    onPressed: () => setState(() => shifts.removeAt(index)),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: shifts.length >= 100 ? null : () => editShift(),
                  icon: const Icon(Icons.add),
                  label: Text('VolunteerSignup.addShift'.tr()),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        FilledButton(
          onPressed:
              title.trim().isEmpty ||
                  (shifts.isNotEmpty && selectedPlace == null)
              ? null
              : () => Navigator.pop(context, (
                  title: title.trim(),
                  type: type.trim(),
                  signup: VolunteerSignup(
                    placeId: selectedPlace,
                    description: description.trim(),
                    difficulty: difficulty,
                    shifts: shifts.toList(),
                  ),
                )),
          child: Text('VolunteerSignup.save'.tr()),
        ),
      ],
    );
  }
}

class _DifficultyField extends StatelessWidget {
  const _DifficultyField({required this.value, required this.onChanged});

  final VolunteerDifficulty value;
  final ValueChanged<VolunteerDifficulty> onChanged;

  @override
  Widget build(BuildContext context) =>
      DropdownButtonFormField<VolunteerDifficulty>(
        initialValue: value,
        decoration: InputDecoration(
          labelText: 'VolunteerSignup.difficulty'.tr(),
        ),
        items: [
          for (final choice in VolunteerDifficulty.values)
            DropdownMenuItem(value: choice, child: Text(choice.label)),
        ],
        onChanged: (value) {
          if (value != null) onChanged(value);
        },
      );
}

class _ShiftEditor extends StatefulWidget {
  const _ShiftEditor({required this.current, required this.defaultDifficulty});

  final VolunteerShift? current;
  final VolunteerDifficulty defaultDifficulty;

  @override
  State<_ShiftEditor> createState() => _ShiftEditorState();
}

class _ShiftEditorState extends State<_ShiftEditor> {
  late DateTime start =
      widget.current?.start ?? TimeHelper.now().add(const Duration(hours: 1));
  late DateTime end =
      widget.current?.end ?? start.add(const Duration(hours: 1));
  late int? capacity = widget.current?.capacity ?? 1;
  late VolunteerDifficulty difficulty =
      widget.current?.difficulty ?? widget.defaultDifficulty;

  @override
  Widget build(BuildContext context) {
    final count = capacity;
    return AppAlertDialog(
      onClose: () => Navigator.pop(context),
      title: Text('VolunteerSignup.shift'.tr()),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _VolunteerTimeFields(
            value: (start: start, end: end),
            onChanged: (value) => setState(() {
              start = value.start;
              end = value.end;
            }),
          ),
          TextFormField(
            initialValue: '${widget.current?.capacity ?? 1}',
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: 'VolunteerSignup.capacityLabel'.tr(),
            ),
            onChanged: (value) =>
                setState(() => capacity = int.tryParse(value)),
          ),
          _DifficultyField(
            value: difficulty,
            onChanged: (value) => setState(() => difficulty = value),
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed:
              count == null || count < 1 || count > 10000 || !end.isAfter(start)
              ? null
              : () => Navigator.pop(
                  context,
                  VolunteerShift(
                    id: widget.current?.id ?? const Uuid().v4(),
                    start: start,
                    end: end,
                    capacity: count,
                    difficulty: difficulty,
                  ),
                ),
          child: Text('VolunteerSignup.save'.tr()),
        ),
      ],
    );
  }
}

Future<VolunteerParticipantTime?> chooseVolunteerAssignmentTime(
  BuildContext context,
  Set<VolunteerParticipantTime> times,
) async {
  if (times.length <= 1) return times.firstOrNull;
  final ordered = times.toList()..sort((a, b) => a.start.compareTo(b.start));
  final format = DateFormat.yMMMd(context.locale.toString()).add_Hm();
  return showDialog<VolunteerParticipantTime>(
    context: context,
    builder: (context) => AppSimpleDialog(
      title: Text('VolunteerSignup.editAssignmentTime'.tr()),
      children: [
        for (final time in ordered)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, time),
            child: Text(
              '${format.format(time.start)} – ${format.format(time.end)}',
            ),
          ),
      ],
    ),
  );
}

Future<VolunteerParticipantTime?> showVolunteerAssignmentTime(
  BuildContext context,
  VolunteerParticipantTime initial,
  int people,
) {
  var value = initial;
  return showDialog<VolunteerParticipantTime>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, update) => AppAlertDialog(
        title: Text('VolunteerSignup.editAssignmentTime'.tr()),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'VolunteerSignup.participantCount'.tr(
                namedArgs: {'count': '$people'},
              ),
            ),
            _VolunteerTimeFields(
              value: value,
              onChanged: (next) => update(() => value = next),
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: value != initial && value.end.isAfter(value.start)
                ? () => Navigator.pop(context, value)
                : null,
            child: Text('VolunteerSignup.save'.tr()),
          ),
        ],
      ),
    ),
  );
}

class _VolunteerTimeFields extends StatefulWidget {
  const _VolunteerTimeFields({required this.value, required this.onChanged});

  final VolunteerParticipantTime value;
  final ValueChanged<VolunteerParticipantTime> onChanged;

  @override
  State<_VolunteerTimeFields> createState() => _VolunteerTimeFieldsState();
}

class _VolunteerTimeFieldsState extends State<_VolunteerTimeFields> {
  Future<void> pick(bool isStart) async {
    final (:start, :end) = widget.value;
    final current = isStart ? start : end;
    final day = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (!mounted || day == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(current),
    );
    if (!mounted || time == null) return;
    final zone = TimeHelper.eventTime;
    final options = zone
        .instantsForWallTime(
          DateTime.utc(day.year, day.month, day.day, time.hour, time.minute),
        )
        .map(zone.atInstant)
        .toList();
    if (options.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('VolunteerSignup.missingWallTime'.tr())),
      );
      return;
    }
    final picked = options.length == 1
        ? options.single
        : await showDialog<DateTime>(
            context: context,
            builder: (context) => AppAlertDialog(
              title: Text('VolunteerSignup.repeatedWallTime'.tr()),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final option in options)
                    TextButton(
                      onPressed: () => Navigator.pop(context, option),
                      child: Text(
                        '${DateFormat.Hm(context.locale.toString()).format(option)} ${option.timeZoneName}',
                      ),
                    ),
                ],
              ),
            ),
          );
    if (!mounted || picked == null) return;
    if (isStart) {
      widget.onChanged((
        start: picked,
        end: end.isAfter(picked) ? end : picked.add(end.difference(start)),
      ));
    } else {
      widget.onChanged((start: start, end: picked));
    }
  }

  @override
  Widget build(BuildContext context) {
    final format = DateFormat.yMMMd(context.locale.toString()).add_Hm();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          title: Text('VolunteerSignup.start'.tr()),
          subtitle: Text(format.format(widget.value.start)),
          onTap: () => pick(true),
        ),
        ListTile(
          title: Text('VolunteerSignup.end'.tr()),
          subtitle: Text(format.format(widget.value.end)),
          onTap: () => pick(false),
        ),
      ],
    );
  }
}
