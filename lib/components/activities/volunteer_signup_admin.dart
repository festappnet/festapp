import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import 'activity_model.dart';
import 'activity_table.dart';
import 'volunteer_personal_links_dialog.dart';
import 'volunteer_signup.dart';

class VolunteerSignupAdmin extends StatefulWidget {
  const VolunteerSignupAdmin({
    super.key,
    required this.occasionId,
    required this.publicationId,
    required this.activities,
    required this.places,
    required this.onEdit,
    this.onAddOffer,
    this.onAddParticipant,
    this.onRemoveAssignments,
    this.onEditTime,
    this.onEditOffer,
    required this.query,
    this.blockedShiftId,
    required this.dismissBlockedShift,
  });

  final String query;
  final int occasionId;
  final int? publicationId;
  final String? blockedShiftId;
  final VoidCallback dismissBlockedShift;
  final List<ActivityModel> activities;
  final List<ActivityPlaceModel> places;
  final ValueChanged<ActivityModel>? onEdit;
  final ValueChanged<ActivityModel>? onAddOffer;
  final AddVolunteerToTerm? onAddParticipant;
  final ValueChanged<List<ActivityAssignmentModel>>? onRemoveAssignments;
  final EditVolunteerRosterTime? onEditTime;
  final void Function(ActivityModel, String)? onEditOffer;

  @override
  State<VolunteerSignupAdmin> createState() => _VolunteerSignupAdminState();
}

class _VolunteerSignupAdminState extends State<VolunteerSignupAdmin> {
  late Future<Map> settings = load();
  bool busy = false;
  Map<String, dynamic>? pendingCancellation;
  SupabaseClient get client => Supabase.instance.client;

  Future<Map> load() async =>
      (await client.rpc(
        'get_volunteer_signup_admin',
        params: {'p_occasion': widget.occasionId},
      )) as Map? ??
      const {};

  @override
  void didUpdateWidget(VolunteerSignupAdmin oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.publicationId != oldWidget.publicationId ||
        (widget.blockedShiftId != null &&
            widget.blockedShiftId != oldWidget.blockedShiftId)) {
      settings = load();
    }
  }

  void refresh() => setState(() => settings = load());

  Future<void> update(bool open, int? target) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final result = await client.rpc(
        'set_volunteer_signup_settings',
        params: {
          'p_occasion': widget.occasionId,
          'p_open': open,
          'p_target': target,
        },
      ) as Map;
      if (mounted) setState(() => settings = Future.value(result));
    } catch (error) {
      if (mounted)
        showMessage(
          error is PostgrestException &&
                  error.message == 'publish_volunteer_offers_first'
              ? 'publishFirst'
              : 'loadFailed',
        );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void showMessage(String key) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('VolunteerSignup.$key'.tr())));
  }

  Future<void> editGoal(Map data) async {
    var text = data['target']?.toString() ?? '';
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text('VolunteerSignup.goal'.tr()),
        content: TextFormField(
          initialValue: text,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: 'VolunteerSignup.goalOptional'.tr(),
          ),
          onChanged: (value) => text = value,
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context, text.trim()),
            child: Text('VolunteerSignup.save'.tr()),
          ),
        ],
      ),
    );
    if (!mounted || result == null || widget.onEdit == null) return;
    final target = int.tryParse(result);
    if (result.isNotEmpty && (target == null || target < 1 || target > 1000)) {
      showMessage('invalidGoal');
      return;
    }
    await update(data['open'] == true, target);
  }

  Future<void> cancel(Map data, String shift, Map person) async {
    if (busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text('VolunteerSignup.cancel'.tr()),
        content: Text(person['name'] as String),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('VolunteerSignup.cancel'.tr()),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || widget.onEdit == null) return;
    final pending = pendingCancellation;
    if (pending != null && pending['p_registration'] != person['id']) {
      showMessage('retryCancellation');
      return;
    }
    final params = pendingCancellation ??= {
      'p_organization': AppConfig.organization,
      'p_link': data['link'],
      'p_shift': shift,
      'p_registration': person['id'],
      'p_join': false,
      'p_command_id': const Uuid().v4(),
    };
    setState(() => busy = true);
    try {
      final response =
          await client.rpc('change_volunteer_signup', params: params) as Map;
      pendingCancellation = null;
      if (mounted) {
        if (response['code'] != 200) showMessage('loadFailed');
        refresh();
      }
    } catch (_) {
      if (mounted) showMessage('retryCancellation');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void showPoints(int target, List volunteers) {
    showDialog<void>(
      context: context,
      builder: (context) {
        var belowGoal = false;
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final visible = volunteers
                .cast<Map>()
                .where(
                  (volunteer) =>
                      !belowGoal || (volunteer['points'] as num) < target,
                )
                .toList();
            return AppAlertDialog(
              title: Text('VolunteerSignup.pointsOverview'.tr()),
              content: SizedBox(
                width: 420,
                height: MediaQuery.sizeOf(context).height * .5,
                child: Column(
                  children: [
                    FilterChip(
                      label: Text('VolunteerSignup.belowGoal'.tr()),
                      selected: belowGoal,
                      onSelected: (value) =>
                          setDialogState(() => belowGoal = value),
                    ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: visible.length,
                        itemBuilder: (_, index) {
                          final volunteer = visible[index];
                          final points = volunteer['points'] as num;
                          return ListTile(
                            title: Text(volunteer['name'] as String),
                            subtitle: Text(
                              'VolunteerSignup.progress'.tr(
                                namedArgs: {
                                  'points': '$points',
                                  'target': '$target',
                                },
                              ),
                            ),
                            trailing: Text(
                              'VolunteerSignup.${points >= target ? 'goalMet' : 'belowGoal'}'
                                  .tr(),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Map>(
    future: settings,
    builder: (context, snapshot) {
      final data = snapshot.data ?? const {};
      final open = data['open'] == true;
      final enabled = widget.onEdit != null && !busy;
      final link = data['link'] as String?;
      final publishedAt = DateTime.tryParse(
        data['publishedAt'] as String? ?? '',
      );
      final url = link == null
          ? null
          : Uri.parse(AppConfig.webLink)
                .replace(pathSegments: ['activities', link]);
      final shifts = {
        for (final item in (data['shifts'] as List? ?? const []).cast<Map>())
          item['id'] as String: item,
      };
      final roster = shifts.map(
        (id, shift) =>
            MapEntry(id, (shift['participants'] as List).cast<Map>()),
      );
      List<VolunteerParticipantTime> registrationTimes(Map person) {
        return [
          for (final pair
              in (person['registrationTimes'] as List? ?? const [])
                  .cast<List>())
            if (pair case [final String startText, final String endText])
              if (DateTime.tryParse(startText) case final start?)
                if (DateTime.tryParse(endText) case final end?)
                  (start: start.toOccasionTime(), end: end.toOccasionTime()),
        ];
      }

      final publishedParticipants = {
        for (final entry
            in (data['activityParticipants'] as Map? ?? const {}).entries)
          entry.key as String: {
            for (final person in (entry.value as List).cast<Map>())
              person['user'] as String: (
                name: (person['name'] as String).trim(),
                registered: person['registered'] == true,
                registrationTimes: registrationTimes(person),
              ),
          },
      };
      final blocked = shifts[widget.blockedShiftId];
      final content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Wrap(
              spacing: 10,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('VolunteerSignup.${open ? 'open' : 'closed'}'.tr()),
                if (publishedAt != null)
                  Text(
                    'VolunteerSignup.lastPublication'.tr(
                      namedArgs: {
                        'date': DateFormat.yMMMd(context.locale.toString())
                            .add_Hm()
                            .format(publishedAt.toOccasionTime()),
                      },
                    ),
                  ),
                IconButton(
                  tooltip: 'VolunteerSignup.refresh'.tr(),
                  onPressed: busy ? null : refresh,
                  icon: const Icon(Icons.refresh),
                ),
                if (link != null) ...[
                  OutlinedButton(
                    onPressed: enabled
                        ? () => update(!open, (data['target'] as num?)?.toInt())
                        : null,
                    child: Text(
                      'VolunteerSignup.${open ? 'close' : 'enable'}'.tr(),
                    ),
                  ),
                  TextButton(
                    onPressed: enabled ? () => editGoal(data) : null,
                    child: Text('VolunteerSignup.goal'.tr()),
                  ),
                  if (data['target'] case final num target)
                    TextButton(
                      onPressed: () => showPoints(
                        target.toInt(),
                        data['volunteers'] as List? ?? const [],
                      ),
                      child: Text('VolunteerSignup.pointsOverview'.tr()),
                    ),
                ],
                if (url != null && widget.onEdit != null)
                  TextButton(
                    onPressed: busy ? null : () async {
                      await showDialog<void>(
                        context: context,
                        builder: (_) => VolunteerPersonalLinksDialog(
                          occasionId: widget.occasionId,
                          signupUrl: url,
                        ),
                      );
                      if (mounted) refresh();
                    },
                    child: Text('VolunteerSignup.personalLinks'.tr()),
                  ),
                if (url != null && widget.publicationId != null)
                  TextButton(
                    onPressed: () => launchUrl(
                      url.replace(queryParameters: {'preview': '1'}),
                    ),
                    child: Text('VolunteerSignup.preview'.tr()),
                  ),
                if (url != null && open && data['personalOnly'] != true) ...[
                  TextButton(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: url.toString()),
                      );
                      if (mounted) showMessage('copied');
                    },
                    child: Text('VolunteerSignup.copyLink'.tr()),
                  ),
                ],
                if (snapshot.hasError) Text('VolunteerSignup.loadFailed'.tr()),
              ],
            ),
          ),
          if (blocked != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ListTile(
                leading: const Icon(Icons.error_outline),
                title: Text(blocked['title'] as String),
                subtitle: Text(
                  DateFormat.yMMMd(context.locale.toString()).add_Hm().format(
                    DateTime.parse(blocked['startsAt'] as String)
                        .toOccasionTime(),
                  ),
                ),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (context) => AppAlertDialog(
                    title: Text(blocked['title'] as String),
                    content: SizedBox(
                      width: 420,
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final person
                                in roster[widget.blockedShiftId] ??
                                    const <Map>[])
                              ListTile(
                                title: Text(person['name'] as String),
                                trailing: IconButton(
                                  tooltip: 'VolunteerSignup.cancel'.tr(),
                                  onPressed: !enabled
                                      ? null
                                      : () {
                                          Navigator.pop(context);
                                          cancel(
                                            data,
                                            blocked['id'] as String,
                                            person,
                                          );
                                        },
                                  icon: const Icon(
                                    Icons.person_remove_outlined,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                trailing: IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  onPressed: widget.dismissBlockedShift,
                  icon: const Icon(Icons.close),
                ),
              ),
            ),
          Expanded(
            child: ActivityTable(
              query: widget.query,
              activities: widget.activities,
              places: widget.places,
              onEdit: widget.onEdit,
              onAddOffer: widget.onAddOffer,
              onAddParticipant: enabled ? widget.onAddParticipant : null,
              onRemoveAssignments: widget.onRemoveAssignments,
              onEditTime: widget.onEditTime,
              onEditOffer: widget.onEditOffer,
              participants: roster,
              publishedParticipants: publishedParticipants,
              onCancel: enabled
                  ? (shift, person) => cancel(data, shift, person)
                  : null,
            ),
          ),
        ],
      );
      return VolunteerTableContent(child: content);
    },
  );
}
