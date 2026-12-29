import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/map.dart' show PlaceModel;
import 'package:fstapp/components/map/place_picker_field.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';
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
  bool showType = false;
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
    final edited = await showDialog<_VolunteerShiftEdit>(
      context: context,
      builder: (_) =>
          _ShiftEditor(current: current, defaultDifficulty: difficulty),
    );
    if (!mounted || edited == null) return;
    setState(() {
      if (index == null) {
        shifts.add(edited.shift);
      } else {
        shifts[index] = edited.shift;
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
              if (showType)
                TextFormField(
                  initialValue: type,
                  onChanged: (value) => type = value,
                  decoration: InputDecoration(
                    labelText: 'VolunteerSignup.type'.tr(),
                  ),
                )
              else
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () => setState(() => showType = true),
                    icon: const Icon(Icons.expand_more),
                    label: Text('VolunteerSignup.type'.tr()),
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
              _VolunteerPlaceField(
                places: widget.places,
                selectedPlaceId: selectedPlace,
                onChanged: (value) => setState(() => placeId = value),
              ),
              if (shifts.isNotEmpty && selectedPlace == null)
                Text('VolunteerSignup.offerPlaceRequired'.tr()),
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

class _VolunteerPlaceField extends StatelessWidget {
  const _VolunteerPlaceField({
    required this.places,
    required this.selectedPlaceId,
    required this.onChanged,
  });

  final List<ActivityPlaceModel> places;
  final int? selectedPlaceId;
  final ValueChanged<int?> onChanged;

  @override
  Widget build(BuildContext context) {
    final noPlace = 'VolunteerSignup.noPlace'.tr();
    return PlacePickerField(
      places: [
        for (final place in places)
          if (place.id != null && !place.isHidden)
            PlaceModel(id: place.id, title: place.title),
      ],
      selectedPlaceId: selectedPlaceId,
      labelText: 'VolunteerSignup.place'.tr(),
      placeholder: noPlace,
      unassignLabel: noPlace,
      onChanged: onChanged,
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
        isExpanded: true,
        decoration: InputDecoration(
          labelText: 'VolunteerSignup.difficulty'.tr(),
        ),
        items: [
          for (final choice in VolunteerDifficulty.values)
            DropdownMenuItem(
              value: choice,
              child: Text(
                choice.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (value) {
          if (value != null) onChanged(value);
        },
      );
}

typedef _VolunteerShiftEdit = ({VolunteerShift shift, int? placeId});

Future<VolunteerSignup?> showAddVolunteerOffer(
  BuildContext context,
  ActivityModel activity,
  List<ActivityPlaceModel> places,
) async {
  final signup = VolunteerSignup.fromActivity(activity);
  final visiblePlaces = places
      .where((place) => !place.isHidden && place.id != null)
      .toList();
  final savedPlace = visiblePlaces.any((place) => place.id == signup.placeId)
      ? signup.placeId
      : null;
  final now = TimeHelper.now();
  final futureTimes = <VolunteerParticipantTime>{
    for (final assignment
        in activity.assignments ?? const <ActivityAssignmentModel>[])
      if (assignment.startTime case final start? when start.isAfter(now))
        if (assignment.endTime case final end? when end.isAfter(start))
          (start: start, end: end),
  };
  final edited = await showDialog<_VolunteerShiftEdit>(
    context: context,
    builder: (_) => _ShiftEditor(
      current: null,
      defaultDifficulty: signup.difficulty,
      suggestedTime: futureTimes.length == 1 ? futureTimes.single : null,
      offerPlaces: signup.shifts.isEmpty || savedPlace == null
          ? visiblePlaces
          : null,
      offerPlaceId:
          savedPlace ??
          (visiblePlaces.length == 1 ? visiblePlaces.single.id : null),
      addingOffer: true,
    ),
  );
  if (edited == null || edited.placeId == null) return null;
  return VolunteerSignup(
    placeId: edited.placeId,
    description: signup.description,
    difficulty: signup.difficulty,
    shifts: [...signup.shifts, edited.shift],
  );
}

class _ShiftEditor extends StatefulWidget {
  const _ShiftEditor({
    required this.current,
    required this.defaultDifficulty,
    this.suggestedTime,
    this.offerPlaces,
    this.offerPlaceId,
    this.addingOffer = false,
  });

  final VolunteerShift? current;
  final VolunteerDifficulty defaultDifficulty;
  final VolunteerParticipantTime? suggestedTime;
  final List<ActivityPlaceModel>? offerPlaces;
  final int? offerPlaceId;
  final bool addingOffer;

  @override
  State<_ShiftEditor> createState() => _ShiftEditorState();
}

class _ShiftEditorState extends State<_ShiftEditor> {
  late DateTime start =
      widget.current?.start ??
      widget.suggestedTime?.start ??
      TimeHelper.now().add(const Duration(hours: 1));
  late DateTime end =
      widget.current?.end ??
      widget.suggestedTime?.end ??
      start.add(const Duration(hours: 1));
  late int? placeId = widget.offerPlaceId;
  late int? capacity = widget.current?.capacity ?? 1;
  late VolunteerDifficulty difficulty =
      widget.current?.difficulty ?? widget.defaultDifficulty;

  @override
  Widget build(BuildContext context) {
    final count = capacity;
    return AppAlertDialog(
      onClose: () => Navigator.pop(context),
      title: Text(
        widget.addingOffer
            ? 'VolunteerSignup.addOffer'.tr()
            : 'VolunteerSignup.shift'.tr(),
      ),
      scrollable: true,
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
          if (widget.offerPlaces case final places?)
            _VolunteerPlaceField(
              places: places,
              selectedPlaceId: placeId,
              onChanged: (value) => setState(() => placeId = value),
            ),
          if (widget.addingOffer &&
              placeId == null &&
              widget.offerPlaces?.isNotEmpty == true)
            Text('VolunteerSignup.offerPlaceRequired'.tr()),
          if (widget.offerPlaces?.isEmpty == true)
            Text('VolunteerSignup.noOfferPlaces'.tr()),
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
              count == null ||
                  count < 1 ||
                  count > 10000 ||
                  !end.isAfter(start) ||
                  (widget.addingOffer && placeId == null)
              ? null
              : () => Navigator.pop(context, (
                  shift: VolunteerShift(
                    id: widget.current?.id ?? const Uuid().v4(),
                    start: start,
                    end: end,
                    capacity: count,
                    difficulty: difficulty,
                  ),
                  placeId: placeId,
                )),
          child: Text('VolunteerSignup.save'.tr()),
        ),
      ],
    );
  }
}

Future<VolunteerParticipantTime?> showVolunteerAssignmentTime(
  BuildContext context,
  VolunteerParticipantTime initial,
) {
  var value = initial;
  return showDialog<VolunteerParticipantTime>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, update) => AppAlertDialog(
        title: Text('VolunteerSignup.editAssignmentTime'.tr()),
        scrollable: true,
        content: _VolunteerTimeFields(
          value: value,
          onChanged: (next) => update(() => value = next),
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

class _VolunteerTimeFields extends StatelessWidget {
  const _VolunteerTimeFields({required this.value, required this.onChanged});

  final VolunteerParticipantTime value;
  final ValueChanged<VolunteerParticipantTime> onChanged;

  static Future<DateTime?> _resolveWallTime(
    BuildContext context,
    DateTime wallTime,
  ) async {
    final zone = TimeHelper.eventTime;
    final options = zone
        .instantsForWallTime(wallTime)
        .map(zone.atInstant)
        .toList();
    if (options.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('VolunteerSignup.missingWallTime'.tr())),
      );
      return null;
    }
    if (options.length == 1) return options.single;
    final format = DateFormat.Hm(context.locale.toString());
    return showDialog<DateTime>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text('VolunteerSignup.repeatedWallTime'.tr()),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in options)
              TextButton(
                onPressed: () => Navigator.pop(context, option),
                child: Text('${format.format(option)} ${option.timeZoneName}'),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => TimeDateRangePicker(
    start: value.start,
    end: value.end,
    minDate: DateTime(2000),
    maxDate: DateTime(2100),
    resolveWallTime: _resolveWallTime,
    onStartChanged: (picked) {
      if (picked == null) return;
      final (:start, :end) = value;
      onChanged((
        start: picked,
        end: end.isAfter(picked) ? end : picked.add(end.difference(start)),
      ));
    },
    onEndChanged: (picked) {
      if (picked != null) onChanged((start: value.start, end: picked));
    },
  );
}
