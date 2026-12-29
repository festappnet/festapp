import 'dart:async';

import 'package:festapp_core/time.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/activities/activities_component_strings.dart';
import 'package:fstapp/components/activities/activities_content.dart';
import 'package:fstapp/components/activities/activity_commands.dart';
import 'package:fstapp/components/activities/activity_data_helper.dart';
import 'package:fstapp/components/activities/activity_editor_session.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'package:fstapp/components/activities/activity_projection.dart';
import 'package:fstapp/components/activities/activity_table.dart';
import 'package:fstapp/components/activities/activity_timeline_geometry.dart';
import 'package:fstapp/components/activities/db_activities.dart';
import 'package:fstapp/components/activities/timeline_painter.dart';
import 'package:fstapp/components/activities/timeline_row.dart';
import 'package:fstapp/components/activities/users_panel.dart';
import 'package:fstapp/components/activities/volunteer_signup.dart';
import 'package:fstapp/components/inventory/views/place_search_dialog.dart';
import 'package:fstapp/components/map/place_picker_field.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../support/fixtures/widget_environment_fixture.dart';
import '../../support/fixtures/localization_log_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  late WidgetEnvironmentFixture environment;
  setUpAll(() async {
    OccasionTimeContext.initializeTimeZones();
    environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: const {
        'VolunteerSignup': {
          'timeline': 'Časová osa', 'table': 'Tabulka', 'noShifts': 'Bez termínu',
          'all': 'Vše', 'day': 'Den', 'type': 'Typ aktivity', 'edit': 'Upravit aktivitu',
          'noActivities': 'Žádné aktivity',
          'addOffer': 'Přidat termín k přihlášení',
          'addParticipant': 'Přidat dobrovolníka',
          'noMatchingParticipants': 'Žádní odpovídající dobrovolníci.',
          'capacityLabel': 'Počet míst',
          'participantCount': 'Účastníci: {count}',
          'registrationCount': 'Přihlášení: {count}',
          'registeredParticipant': 'Přihlášení přes odkaz',
          'emptyActivity': 'Zatím žádné termíny.',
          'emptyRoster': 'Zatím žádní účastníci.',
          'removeParticipant': 'Odebrat účastníka',
          'cancel': 'Zrušit přihlášku',
          'light': 'Lehká',
          'hard': 'Těžká',
          'difficulty': 'Obtížnost',
          'place': 'Místo konání',
          'noPlace': 'Bez místa',
          'offerPlaceRequired': 'Pro termíny k přihlášení vyberte místo konání.',
          'points': 'Body: {count}',
          'differentTimes': 'Různé časy',
          'assignedParticipant': 'Přiřazení organizátorem',
          'editAssignmentTime': 'Upravit čas přiřazení',
          'removeManualParticipant': 'Odebrat z termínu',
          'start': 'Začátek', 'end': 'Konec', 'save': 'Uložit',
        },
        'Inventory': {
          'searchDialogHint': 'Hledat místo',
          'searchDialogTitlePlace': 'Vybrat místo',
        },
        'Common': {
          'start': 'Začátek',
          'end': 'Konec',
          'startDate': 'Datum začátku',
          'endDate': 'Datum konce',
        },
        'ActivitiesComponentStrings': {
          'buttonPublish': 'Publikovat',
          'menuDelete': 'Smazat',
          'buttonCopyToUser': 'Kopírovat uživateli...',
          'textSelectAll': 'Vybrat vše',
          'dialogTitleAssignmentsFor': 'Přiřazení pro uživatele {user}',
          'labelTotalTime': 'Celkový čas',
          'toastAssignmentsDeletedInDialog': 'Počet smazaných přiřazení: {count}',
          'tooltipDeleteAssignment': 'Smazat přiřazení',
          'tooltipActivityOptions': 'Možnosti aktivity',
          'hintSearchUsers': 'Hledat dobrovolníky...',
          'hintSearchPlaces': 'Hledat místa...',
          'hintSearchEvents': 'Hledat události...',
          'hintGlobalFilter': 'Hledat v aktivitách...',
          'tooltipAddNewActivity': 'Přidat aktivitu',
          'tooltipZoomIn': 'Přiblížit',
          'tooltipZoomOut': 'Oddálit',
        },
      },
    );
  });

  setUp(() {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
  });

  test('late autosave confirms its own revision and undo back to published persists', () async {
    final server = _Server();
    final editor = server.editor();
    addTearDown(editor.dispose);
    await editor.open();
    final generation = editor.planGeneration;
    editor.edit((plan) => plan.rename('night', 'Výdej čaje'));
    expect(editor.planGeneration, generation);
    final started = Completer<void>();
    final receipt = Completer<PublishActivitiesResult>();
    server.onSave = (_) {
      started.complete();
      return receipt.future;
    };
    final first = editor.saveNow();
    await started.future;
    editor.edit((plan) => plan.rename('night', 'Výdej snídaně'));
    receipt.complete(
      const PublishActivitiesResult(
        status: 'applied',
        version: 3,
        historyId: null,
        draftId: 31,
      ),
    );
    await first;
    expect(editor.selectedDraftId, 31);
    expect(editor.activities.first.title, 'Výdej snídaně');
    expect(editor.isSaved, isFalse);
    server.onSave = null;
    await editor.saveNow();
    expect(server.savedTitles, ['Výdej čaje', 'Výdej snídaně']);
    expect(editor.isSaved, isTrue);
    editor.undo();
    editor.undo();
    expect(editor.planGeneration, generation + 2);
    expect(editor.activities.first.title, 'Noční služba');
    expect(editor.aggregateVersion, 3);
    expect(editor.latestPublishId, 20);
    expect(editor.selectedDraftId, 42);
    await editor.saveNow();
    expect(server.savedTitles.last, 'Noční služba');
    expect(editor.isSaved, isTrue);
  });

  test('publication drains autosave, cancels cleanly and reads after a confirmed write', () async {
    final server = _Server();
    final editor = server.editor();
    addTearDown(editor.dispose);
    await editor.open();
    editor.edit((plan) => plan.rename('night', 'Výdej čaje'));
    await editor.publish(() async => false);
    expect(editor.canEdit, isTrue);
    expect(server.publications, 0);
    final started = Completer<void>();
    final saved = Completer<PublishActivitiesResult>();
    server.onSave = (_) {
      started.complete();
      return saved.future;
    };
    final saving = editor.saveNow();
    await started.future;
    editor.edit((plan) => plan.rename('night', 'Výdej snídaně'));
    final publishing = editor.publish(() async => true);
    expect(editor.canEdit, isFalse);
    expect(editor.edit((plan) => plan.removeActivities({'night'})), isFalse);
    await editor.publish(() async => true);
    expect(server.publications, 0);
    server.failRead = true;
    saved.complete(
      const PublishActivitiesResult(
        status: 'applied',
        version: 3,
        historyId: null,
        draftId: 99,
      ),
    );
    await saving;
    await publishing;
    expect(server.publications, 1);
    expect(server.consumedSelections, [99]);
    expect(server.publishedTitle, 'Výdej snídaně');
    expect(editor.aggregateVersion, 4);
    expect(editor.needsRead, isTrue);
    expect(editor.canEdit, isFalse);
    server.failRead = false;
    await editor.retry();
    expect(editor.needsRead, isFalse);
    expect(editor.canEdit, isTrue);
    expect(server.publications, 1);
  });

  test(
    'stale draft choice and conflict rebase keep another tab draft unselected',
    () async {
      final server = _Server()..draftId = 50;
      var prompts = 0;
      final editor = server.editor(
        choose: (reason) async {
          if (prompts++ == 0) {
            expect(reason, ActivityConflictReason.staleDraft);
            return null;
          }
          expect(reason, ActivityConflictReason.publishedChanged);
          return ActivityConflictChoice.useDraft;
        },
      );
      addTearDown(editor.dispose);
      await editor.open();
      expect(editor.selectedDraftId, isNull);
      editor.edit((plan) => plan.rename('night', 'Nová směna'));
      server.version = 4;
      await editor.publish(() async => true);
      expect(editor.aggregateVersion, 4);
      expect(editor.selectedDraftId, isNull);
      expect(editor.activities.first.title, 'Nová směna');
      server.draftId = null;
      await editor.publish(() async => true);
      expect(server.consumedSelections, [null, null]);
    },
  );

  test(
    'actor change ignores a delayed save and leaves the new editor independent',
    () async {
      final server = _Server();
      final original = server.editor();
      addTearDown(original.dispose);
      await original.open();
      original.edit((plan) => plan.rename('night', 'Výdej čaje'));
      final started = Completer<void>();
      final receipt = Completer<PublishActivitiesResult>();
      server.onSave = (_) {
        started.complete();
        return receipt.future;
      };
      final save = original.saveNow();
      await started.future;
      server.actor = 'new-account';
      final replacement = server.editor();
      addTearDown(replacement.dispose);
      await replacement.open();
      receipt.complete(
        const PublishActivitiesResult(
          status: 'applied',
          version: 3,
          historyId: null,
          draftId: 14,
        ),
      );
      await save;
      expect(original.canEdit, isFalse);
      expect(original.selectedDraftId, isNull);
      expect(replacement.selectedDraftId, isNull);
      expect(replacement.activities.first.title, 'Noční služba');
    },
  );

  test('plan commands preserve shift identity, filtered ordering, links and totals', () async {
    final editor = _Server().editor();
    addTearDown(editor.dispose);
    await editor.open();
    final plan = editor;
    final night = plan.activities.first;
    final shift = night.assignments!.first;
    final originalStart = shift.startTime!;
    final originalEnd = shift.endTime!;
    expect(ActivityProjection(plan.activities, 'nadvorí').visibleActivities, [
      night,
    ]);
    expect(
      editor.edit(
        (p) => p.changeLink('night', shift.id, plan.places.single, add: false),
      ),
      isTrue,
    );
    expect(
      ActivityProjection(plan.activities, 'nádvoří').visibleActivities,
      isEmpty,
    );
    editor.undo();
    expect(
      ActivityProjection(
        plan.activities,
        'nadvorí',
      ).visibleActivities.single.id,
      'night',
    );
    editor.edit((p) => p.reorder('morning', 'night', after: false));
    expect(plan.activities.map((a) => a.id), ['morning', 'night', 'hidden']);
    editor.edit(
      (p) => p.describe(
        'night',
        '<p>Sraz u brány</p><img src="https://example.invalid/sraz.png">',
      ),
    );
    editor.edit((p) => p.toggleVisibility('hidden'));
    editor.edit(
      (p) => p.retime(
        'night',
        shift.id,
        originalStart.add(const Duration(minutes: 5)),
        originalEnd,
      ),
    );
    editor.edit((p) => p.copyToUser(plan.users.last, [shift]));
    final current = plan.activities[1].assignments!;
    expect(current.first.id, shift.id);
    expect(current.last.id, isNot(shift.id));
    expect(current.last.places.single.title, 'Nádvoří');
    expect(current.last.events.single.title, 'Půlnoční koncert');
    expect(
      ActivityProjection(plan.activities, 'tereza').hours[plan.users.last.id],
      originalEnd.difference(originalStart) - const Duration(minutes: 5),
    );
    editor.edit((p) => p.removeAssignments([current.last]));
    editor.edit((p) => p.removeUser('night', plan.users.first.id));
    expect(plan.activities[1].assignments, isEmpty);
    editor.undo();
    expect(plan.activities[1].assignments!.single.id, shift.id);
    editor.edit((p) => p.removeActivities({'night', 'hidden', 'morning'}));
    final emptyPlan = EditDataBundle(activities: plan.activities);
    expect(emptyPlan.toJsonEditor()['activity_assignments'], isEmpty);
    expect(DbActivities.buildUpdatePayload(emptyPlan), isEmpty);
  });

  test('history restore rebuilds known links and keeps the selected draft and live version', () async {
    final server = _Server()..draftId = 50;
    final editor = server.editor(
      choose: (_) async => ActivityConflictChoice.useDraft,
    );
    addTearDown(editor.dispose);
    await editor.open();
    expect(editor.canPublish, isTrue);
    final start = '2026-10-25T01:30:00Z';
    final restored = EditDataBundle.fromJson({
      'activities': [
        {'id': 'historical', 'title': 'U brány', 'is_hidden': false},
      ],
      'activity_assignments': [
        {
          'id': 'historical-shift',
          'activity_id': 'historical',
          'user': 'jiri',
          'start_time': start,
          'end_time': '2026-10-25T02:30:00Z',
        },
      ],
      'assignmentPlaceLinks': [
        {'assignment_id': 'historical-shift', 'place_id': 1},
        {'assignment_id': 'historical-shift', 'place_id': 999},
      ],
      'assignmentEventLinks': [
        {'assignment_id': 'historical-shift', 'event_id': 2},
      ],
    });
    await editor.restoreHistory(() async => restored);
    final item = editor.activities.single.assignments!.single;
    expect(item.startTime!.toUtc(), DateTime.parse(start));
    expect(item.user!.toFullNameString(), 'Jiří Šimek');
    expect(item.places.single.title, 'Nádvoří');
    expect(item.events.single.title, 'Půlnoční koncert');
    editor.undo();
    expect(editor.activities.single.title, 'Koncept druhé záložky');
    editor.redo();
    expect(editor.activities.single.title, 'U brány');
    expect(editor.aggregateVersion, 3);
    expect(editor.latestPublishId, 20);
    expect(editor.selectedDraftId, 50);
    expect(editor.canPublish, isTrue);
  });

  test(
    'unchanged autosave from another tab never becomes the selected draft',
    () async {
      final server = _Server();
      final editor = server.editor();
      addTearDown(editor.dispose);
      await editor.open();
      editor.edit((plan) => plan.rename('night', 'Výdej čaje'));
      server.onSave = (_) async => const PublishActivitiesResult(
        status: 'unchanged',
        version: 3,
        historyId: null,
        draftId: 71,
      );
      await editor.saveNow();
      expect(editor.isSaved, isTrue);
      expect(editor.selectedDraftId, isNull);
      await editor.publish(() async => true);
      expect(server.consumedSelections, [null]);
    },
  );

  test('geometry uses occasion midnight, both repeated hours, and the animated pan', () {
    final prague = OccasionTimeContext.named('Europe/Prague');
    for (final (month, day, hours) in [(3, 29, 23), (10, 25, 25)]) {
      final start = tz.TZDateTime(prague.location, 2026, month, day);
      final end = tz.TZDateTime(prague.location, 2026, month, day + 1);
      final geometry = ActivityTimelineGeometry(start, end, 0.2);
      final band = geometry.days(prague).single;
      expect(band.right - band.left, hours * 3600 * geometry.pixelsPerSecond);
      final repeated = geometry.ticks.where((t) => t.time.hour == 2).toList();
      expect(repeated, hasLength(hours == 23 ? 0 : 2));
      if (repeated.isNotEmpty) {
        expect(
          repeated.last.time.difference(repeated.first.time),
          const Duration(hours: 1),
        );
      }
      final viewport = ActivityTimelineViewport();
      addTearDown(viewport.dispose);
      viewport.offset.value = -140;
      final center = geometry.timeAt(460);
      viewport.zoom(1.25, 800, geometry);
      final zoomed = ActivityTimelineGeometry(start, end, viewport.scale);
      expect(zoomed.timeAt(320 - viewport.offset.value), center);
    }
    final start = tz.TZDateTime(prague.location, 2026, 10, 24);
    final end = start.add(const Duration(hours: 5, minutes: 1));
    for (final (scale, snap) in [(0.49, 15), (0.50, 5)]) {
      final geometry = ActivityTimelineGeometry(start, end, scale);
      expect(geometry.snapStep, Duration(minutes: snap));
      final span = geometry.place(end, const Duration(minutes: 35));
      expect(span.end, end);
      expect(span.end.difference(span.start), const Duration(minutes: 35));
    }
  });

  testWidgetsWithEnvironment(
    () => environment,
    'keyboard edits are blocked while a publication receipt is delayed',
    (tester) async {
      final server = _Server();
      final publishing = Completer<void>();
      server.publishDelay = publishing.future;
      final editor = await _pumpEditor(tester, environment, server);
      final add = find.byTooltip(
        ActivitiesComponentStrings.tooltipAddNewActivity,
      );
      final publish = find.text(ActivitiesComponentStrings.buttonPublish);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(editor.activities, hasLength(4));
      await tester.tap(publish);
      await tester.pump();
      expect(server.publications, 1);
      expect(editor.canEdit, isFalse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(editor.activities, hasLength(4));
      expect(editor.canUndo, isFalse);
      publishing.complete();
      await tester.pumpAndSettle();
      expect(editor.aggregateVersion, 4);
      expect(editor.activities, hasLength(4));
      expect(editor.canUndo, isFalse);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'fine zoom move and both resize handles commit the visible preview',
    (tester) async {
      final editor = await _pumpEditor(tester, environment, _Server());
      final zoom = find.byTooltip(ActivitiesComponentStrings.tooltipZoomIn);
      for (var i = 0; i < 6; i++) {
        await tester.tap(zoom);
        await tester.pumpAndSettle();
      }
      final painter = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((widget) => widget.painter)
          .whereType<TimelinePainter>()
          .single;
      expect(painter.geometry.snapStep, const Duration(minutes: 5));

      final row = find.byKey(const ValueKey('night-shift'));
      final bar = find.descendant(
        of: row,
        matching: find.byKey(const ValueKey('assignment-bar')),
      );
      final left = painter.geometry.xAt(
        editor.activities.first.assignments!.single.startTime!,
      );
      // Put the first shift where both handles are inside the editable viewport.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      final point = Offset(600, tester.getCenter(row).dy);
      await mouse.addPointer(location: point);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: point,
          scrollDelta: Offset(left - 100 + painter.pan.value, 0),
        ),
      );
      await tester.pumpAndSettle();
      await mouse.removePointer();

      for (final mode in [
        ActivityGesture.move,
        ActivityGesture.resizeStart,
        ActivityGesture.resizeEnd,
      ]) {
        final initial = tester.getRect(bar);
        final start = switch (mode) {
          ActivityGesture.move => initial.center,
          ActivityGesture.resizeStart => Offset(
            initial.left + 3,
            initial.center.dy,
          ),
          ActivityGesture.resizeEnd => Offset(
            initial.right - 3,
            initial.center.dy,
          ),
        };
        final gesture = await tester.startGesture(
          start,
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveBy(const Offset(19, 0));
        await gesture.moveBy(const Offset(23, 0));
        await tester.pump();
        final preview = tester.getRect(bar);
        expect(preview, isNot(initial));
        if (mode == ActivityGesture.move)
          expect(preview.width, closeTo(initial.width, 0.001));
        if (mode == ActivityGesture.resizeStart)
          expect(preview.right, closeTo(initial.right, 0.001));
        if (mode == ActivityGesture.resizeEnd)
          expect(preview.left, closeTo(initial.left, 0.001));
        await gesture.up();
        await tester.pumpAndSettle();
        final confirmed = tester.getRect(bar);
        expect(confirmed.left, closeTo(preview.left, 0.001));
        expect(confirmed.right, closeTo(preview.right, 0.001));
      }
      final beforeCancel = tester.getRect(bar);
      final cancelled = await tester.startGesture(
        beforeCancel.center,
        kind: PointerDeviceKind.mouse,
      );
      await cancelled.moveBy(const Offset(60, 0));
      await tester.pump();
      await cancelled.cancel();
      await tester.pumpAndSettle();
      expect(tester.getRect(bar), beforeCancel);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'a dropped volunteer and copied shift share the plan and undo through fullscreen',
    (tester) async {
      final server = _Server();
      final editor = await _pumpEditor(tester, environment, server);
      final morning = find.byKey(const ValueKey('morning'));
      final volunteer = find.text('Tereza Novotná').first;
      final target = tester.getRect(morning);
      final dropPoint = Offset(target.left + 400, target.center.dy);
      final drop = await tester.startGesture(
        tester.getCenter(volunteer),
        kind: PointerDeviceKind.mouse,
      );
      await drop.moveBy(const Offset(15, 15));
      await drop.moveTo(dropPoint);
      await tester.pump();
      expect(editor.activities.last.assignments, isEmpty);
      await drop.up();
      await tester.pumpAndSettle();
      final activity = editor.activities.last;
      expect(activity.assignments!.single.userInfo, 'tereza');
      final shift = activity.assignments!.single;
      final bar = find.descendant(
        of: find.byKey(ValueKey(shift.id)),
        matching: find.byKey(const ValueKey('assignment-bar')),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      final drag = await tester.startGesture(
        tester.getCenter(bar),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(18, 0));
      await drag.moveBy(const Offset(45, 0));
      await tester.pump();
      expect(activity.assignments, hasLength(1));
      final preview = tester.widget<TimelineRow>(
          find.byKey(ValueKey('preview-copy-${shift.id}')));
      expect(preview.isPreview, isTrue);
      final previewStart = preview.itemStart;
      final previewEnd = preview.itemEnd;
      await drag.up();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(activity.assignments, hasLength(2));
      expect(activity.assignments!.last.id, isNot(shift.id));
      expect(activity.assignments!.last.startTime, previewStart);
      expect(activity.assignments!.last.endTime, previewEnd);
      expect(
        activity.assignments!.last.endTime!.difference(
          activity.assignments!.last.startTime!,
        ),
        shift.endTime!.difference(shift.startTime!),
      );
      await tester.tap(
        find.byTooltip(ActivitiesComponentStrings.tooltipEnterFullscreen),
      );
      await tester.pumpAndSettle();
      expect(find.text('Tereza Novotná'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip(ActivitiesComponentStrings.tooltipUndo));
      await tester.pumpAndSettle();
      expect(editor.activities.last.assignments!.single.id, shift.id);
      await tester.tap(find.byTooltip(ActivitiesComponentStrings.tooltipRedo));
      await tester.pumpAndSettle();
      expect(editor.activities.last.assignments, hasLength(2));
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'large groups build only nearby rows and retain details and an active drag on scroll',
    (tester) async {
      final editor = await _pumpEditor(
        tester,
        environment,
        _Server(extraUsers: 159),
      );
      final list = tester.widget<ReorderableListView>(
        find.byType(ReorderableListView),
      );
      final scroll = list.scrollController!;
      final first = find.byKey(const ValueKey('night-shift'));
      final last = find.byWidgetPredicate((widget) =>
          widget is TimelineRow && widget.key == const ValueKey('roman-99'));
      final rowBar = find.descendant(
        of: first,
        matching: find.byKey(const ValueKey('assignment-bar')),
      );
      expect(first, findsOneWidget);
      expect(last, findsNothing);
      expect(find.byType(TimelineRow).evaluate().length, lessThan(45));

      await tester.tap(rowBar);
      await tester.pumpAndSettle();
      final detail = find.byTooltip(
        ActivitiesComponentStrings.tooltipDeleteAssignment,
      );
      expect(detail, findsOneWidget);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(last, findsOneWidget);
      expect(first, findsNothing);
      expect(detail, findsOneWidget);
      await tester.tapAt(const Offset(20, 200));
      await tester.pumpAndSettle();

      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      final windowStart = tester.getCenter(rowBar);
      final shift = editor.activities.first.assignments!.first;
      final original = shift.startTime;
      final drag = await tester.startGesture(
        windowStart,
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(25, 0));
      await drag.moveBy(const Offset(48, 0));
      await tester.pump();
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(first, findsOneWidget);
      expect(last, findsOneWidget);
      await drag.up();
      await tester.pumpAndSettle();
      expect(shift.startTime, isNot(original));
      expect(first, findsNothing);

      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      final moved = shift.startTime;
      final cancelled = await tester.startGesture(
        tester.getCenter(rowBar),
        kind: PointerDeviceKind.mouse,
      );
      await cancelled.moveBy(const Offset(25, 0));
      await cancelled.moveBy(const Offset(48, 0));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await cancelled.up();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(shift.startTime, moved);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'assignment dialog selection and removal follow the working plan',
    (tester) async {
      final editor = await _pumpEditor(tester, environment, _Server());
      editor.edit((plan) => plan.copy('night', 'night-shift'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
        of: find.byType(UsersPanel),
        matching: find.text('Jiří Šimek'),
      ));
      await tester.pumpAndSettle();
      final dialog = find.byType(AppAlertDialog);
      final checks = find.descendant(of: dialog, matching: find.byType(Checkbox));
      expect(checks, findsNWidgets(3));
      await tester.tap(checks.first);
      await tester.pump();
      expect(tester.widget<Checkbox>(checks.first).value, isTrue);
      await tester.tap(checks.at(1));
      await tester.pump();
      expect(tester.widget<Checkbox>(checks.first).value, isFalse);
      await tester.tap(find.descendant(
        of: dialog,
        matching: find.text(ActivitiesComponentStrings.menuDelete),
      ));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(checks, findsNWidgets(2));
      expect(editor.activities.first.assignments!.single.id, 'night-shift');
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'table and timeline share untimed activities and undo',
    (tester) async {
      final editor = await _pumpEditor(
        tester,
        environment,
        _Server(extraUsers: 2, variedActivityEnd: true),
      );
      final addActivity = find.byTooltip(
        ActivitiesComponentStrings.tooltipAddNewActivity,
      );
      expect(
        tester.getCenter(find.text('Tabulka')).dy,
        closeTo(tester.getCenter(addActivity).dy, 1),
      );
      final switchSize = tester.getSize(find.byType(SegmentedButton<bool>));
      expect(switchSize.height, lessThan(tester.getSize(addActivity).height));
      expect(switchSize.width, lessThanOrEqualTo(205));
      await tester.tap(find.text('Tabulka'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('activity-table-morning')),
        findsOneWidget,
      );
      final night = find.byKey(const ValueKey('activity-table-night'));
      expect(
        find.descendant(
          of: night,
          matching: find.textContaining('Účastníci: 3'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: night,
          matching: find.textContaining('Bez termínu'),
        ),
        findsNothing,
      );
      await tester.tap(
        find.descendant(of: night, matching: find.text('Noční služba')),
      );
      await tester.pumpAndSettle();
      Finder roster(String end) => find.ancestor(
        of: find.descendant(of: night, matching: find.textContaining(end)),
        matching: find.byWidgetPredicate(
          (widget) => widget is ExpansionTile && widget.title is Text,
        ),
      );
      for (final row in [night, roster('0:55'), roster('1:00')]) {
        final tile = tester.widget<ExpansionTile>(row);
        expect(tile.shape, const Border());
        expect(tile.collapsedShape, const Border());
      }
      expect(
        find.descendant(of: night, matching: find.byType(Divider)),
        findsOneWidget,
      );
      Finder badge(String name, {Finder? within}) => find.ancestor(
        of: find.descendant(of: within ?? night, matching: find.text(name)),
        matching: find.byType(InputChip),
      );
      Finder termHeader(String end) =>
          find.descendant(of: roster(end), matching: find.textContaining(end));
      await tester.ensureVisible(termHeader('0:55'));
      expect(badge('Jiří Šimek'), findsNothing);
      expect(badge('Roman Dvořák 1'), findsNothing);
      expect(
        find.descendant(
          of: roster('0:55'),
          matching: find.text('Účastníci: 1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: roster('1:00'),
          matching: find.text('Účastníci: 3'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: night, matching: find.textContaining('Různé časy')),
        findsOneWidget,
      );

      await tester.tap(termHeader('0:55'));
      await tester.pumpAndSettle();
      expect(badge('Roman Dvořák 1'), findsOneWidget);
      expect(badge('Jiří Šimek'), findsNothing);
      expect(badge('Roman Dvořák 0'), findsNothing);
      await tester.tap(termHeader('1:00'));
      await tester.pumpAndSettle();
      expect(badge('Jiří Šimek'), findsOneWidget);
      expect(tester.getSize(badge('Jiří Šimek')).height, lessThanOrEqualTo(32));
      expect(badge('Roman Dvořák 0'), findsOneWidget);

      Future<void> shortcut(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      final beforeIndividualEdit = editor.revision;
      await tester.tap(
        find.descendant(
          of: badge('Jiří Šimek'),
          matching: find.text('Jiří Šimek'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('Účastníci:'),
        ),
        findsNothing,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byIcon(Icons.close),
        ),
      );
      await tester.pumpAndSettle();
      expect(editor.revision, beforeIndividualEdit);

      await tester.tap(
        find.descendant(
          of: badge('Roman Dvořák 1', within: roster('0:55')),
          matching: find.byTooltip('Odebrat z termínu'),
        ),
      );
      await tester.pumpAndSettle();
      expect(editor.activities.first.assignments, hasLength(3));
      expect(badge('Roman Dvořák 1', within: roster('1:00')), findsOneWidget);
      await shortcut(LogicalKeyboardKey.keyZ);
      expect(roster('0:55'), findsOneWidget);
      final shortBadge = badge('Roman Dvořák 1', within: roster('0:55'));
      if (shortBadge.evaluate().isEmpty) {
        await tester.tap(termHeader('0:55'));
        await tester.pumpAndSettle();
      }
      expect(shortBadge, findsOneWidget);
      await shortcut(LogicalKeyboardKey.keyY);
      expect(roster('0:55'), findsNothing);
      expect(badge('Roman Dvořák 1', within: roster('1:00')), findsOneWidget);
      await shortcut(LogicalKeyboardKey.keyZ);

      await tester.tap(
        find.descendant(
          of: roster('1:00'),
          matching: find.byTooltip('Upravit čas přiřazení'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Upravit čas přiřazení'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('Účastníci:'),
        ),
        findsNothing,
      );
      final range = find.byType(TimeDateRangePicker);
      Finder rangeField(String label) => find.descendant(
        of: range,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is TextField && widget.decoration?.labelText == label,
        ),
      );
      await tester.tap(rangeField('Datum konce'));
      await tester.pumpAndSettle();

      Future<void> confirmPicker(Type type) async {
        final picker = find.byType(type);
        final ok = MaterialLocalizations.of(tester.element(picker))
            .okButtonLabel;
        await tester.tap(find.descendant(of: picker, matching: find.text(ok)));
        await tester.pumpAndSettle();
      }

      await confirmPicker(DatePickerDialog);
      await tester.tap(rangeField('Konec'));
      await tester.pumpAndSettle();
      final keyboardToggle = find.byIcon(Icons.keyboard_outlined);
      if (keyboardToggle.evaluate().isNotEmpty) {
        await tester.tap(keyboardToggle);
        await tester.pumpAndSettle();
      }
      final timeFields = find.descendant(
        of: find.byType(TimePickerDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(timeFields.first, '02');
      await tester.enterText(timeFields.last, '05');
      await confirmPicker(TimePickerDialog);
      expect(find.textContaining(' CEST'), findsOneWidget);
      await tester.tap(find.textContaining(' CET'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Uložit'));
      await tester.pumpAndSettle();
      expect(
        editor.activities.first.assignments!.map(
          (item) => item.endTime!.minute,
        ),
        [5, 5, 55, 5],
      );
      expect(
        editor.activities.first.assignments!.first.endTime!.timeZoneOffset,
        const Duration(hours: 1),
      );
      await shortcut(LogicalKeyboardKey.keyZ);
      expect(
        editor.activities.first.assignments!.map(
          (item) => item.endTime!.minute,
        ),
        [0, 0, 55, 0],
      );
      await shortcut(LogicalKeyboardKey.keyY);
      expect(
        editor.activities.first.assignments!.map(
          (item) => item.endTime!.minute,
        ),
        [5, 5, 55, 5],
      );
      await tester.tap(
        find.descendant(of: night, matching: find.text('Noční služba')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byTooltip(ActivitiesComponentStrings.tooltipAddNewActivity),
      );
      await tester.pumpAndSettle();
      final activity = editor.activities.last;
      expect(
        find.byKey(ValueKey('activity-table-${activity.id}')),
        findsOneWidget,
      );
      final newRow = find.byKey(ValueKey('activity-table-${activity.id}'));
      final newTitle = find.descendant(
        of: newRow,
        matching: find.text(activity.title!),
      );
      await tester.tap(newTitle);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: newRow,
          matching: find.text('Zatím žádné termíny.'),
        ),
        findsOneWidget,
      );
      await tester.tap(newTitle);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: newRow,
          matching: find.text('Přidat termín k přihlášení'),
        ),
      );
      await tester.pumpAndSettle();
      final offerDialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: offerDialog, matching: find.text('Počet míst')),
        findsOneWidget,
      );
      await tester.enterText(
        find
            .descendant(of: offerDialog, matching: find.byType(TextFormField))
            .last,
        '8',
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: offerDialog, matching: find.text('Uložit')),
      );
      await tester.pumpAndSettle();
      final offer = (editor.activities.last.data!['volunteerSignup'] as Map);
      expect(((offer['shifts'] as List).single as Map)['capacity'], 8);
      expect(offer['placeId'], 1);
      await tester.tap(
        find.descendant(of: newRow, matching: find.text(activity.title!)),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: newRow,
          matching: find.textContaining('Přihlášení: 0/8'),
        ),
        findsOneWidget,
      );
      await shortcut(LogicalKeyboardKey.keyZ);
      expect(editor.activities.last.data?['volunteerSignup'], isNull);
      final revision = editor.revision;
      await tester.tap(find.text('Časová osa'));
      await tester.pumpAndSettle();
      expect(editor.revision, revision);
      expect(find.byKey(ValueKey(activity.id)), findsOneWidget);
      await tester.tap(find.byTooltip(ActivitiesComponentStrings.tooltipUndo));
      await tester.pumpAndSettle();
      expect(editor.activities.any((item) => item.id == activity.id), isFalse);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'term roster deduplicates manual and registered participants',
    (tester) async {
      final oldZone = tz.local;
      tz.setLocalLocation(tz.getLocation('Europe/Prague'));
      addTearDown(() => tz.setLocalLocation(oldZone));
      final zone = OccasionTimeContext.local();
      final start = zone.atInstant(DateTime.utc(2026, 8, 16, 20));
      final end = start.add(const Duration(hours: 1));
      const id = 'double-role';
      const name = 'Žaneta Kovářová';
      final user = ActivityUserInfoModel(id: id, name: name);
      final assignment = ActivityAssignmentModel(
        id: 'manual',
        activityId: 'meeting',
        user: user,
        userInfo: id,
        startTime: start,
        endTime: end,
      );
      const offerId = 'public-term';
      final signup = VolunteerSignup(
        shifts: [
          VolunteerShift(
            id: offerId,
            start: start,
            end: end,
            capacity: 5,
            difficulty: VolunteerDifficulty.light,
          ),
        ],
      );
      final removed = <String>[];
      final cancelled = <(String, Object?)>[];
      await environment.pumpWidget(
        tester,
        MaterialApp(
          home: Scaffold(
            body: ActivityTable(
              activities: [
                ActivityModel(
                  id: 'meeting',
                  title: 'Porada týmu',
                  assignments: [assignment],
                  data: {VolunteerSignup.key: signup.toJson()},
                ),
              ],
              places: const [],
              onEdit: null,
              participants: const {
                offerId: [
                  {'user': id, 'name': name},
                ],
              },
              publishedParticipants: {
                'meeting': {
                  id: (
                    name: name,
                    registered: true,
                    registrationTimes: [(start: start, end: end)],
                  ),
                },
              },
              onRemoveAssignments: (items) =>
                  removed.addAll(items.map((item) => item.id)),
              onCancel: (shift, person) =>
                  cancelled.add((shift, person['user'])),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Porada týmu'));
      await tester.pumpAndSettle();
      final term = find.byWidgetPredicate(
        (widget) => widget is ExpansionTile && widget.title is Text,
      );
      expect(term, findsOneWidget);
      expect(find.text('Účastníci: 1'), findsOneWidget);
      expect(find.textContaining('Přihlášení: 1/5'), findsOneWidget);
      expect(find.text('Přiřazení organizátorem'), findsNothing);
      expect(find.text(name), findsNothing);
      await tester.tap(
        find.descendant(of: term, matching: find.textContaining('23:00')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(InputChip), findsOneWidget);
      expect(find.text(name), findsOneWidget);
      await tester.tap(find.byTooltip('Odebrat účastníka'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Odebrat z termínu'));
      await tester.pumpAndSettle();
      expect(removed, ['manual']);
      expect(cancelled, isEmpty);
      await tester.tap(find.byTooltip('Odebrat účastníka'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Zrušit přihlášku'));
      await tester.pumpAndSettle();
      expect(removed, ['manual']);
      expect(cancelled, [(offerId, id)]);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'term plus assigns a volunteer after debounced search and activity type starts collapsed',
    (tester) async {
      final editor = await _pumpEditor(
        tester,
        environment,
        _Server(extraUsers: 1),
      );
      await tester.tap(find.text('Tabulka'));
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('activity-table-night'));
      await tester.tap(
        find.descendant(of: row, matching: find.text('Noční služba')),
      );
      await tester.pumpAndSettle();
      final term = find.ancestor(
        of: find.descendant(of: row, matching: find.textContaining('1:00')),
        matching: find.byWidgetPredicate(
          (widget) => widget is ExpansionTile && widget.title is Text,
        ),
      );
      final plus = find.descendant(
        of: term,
        matching: find.byTooltip('Přidat dobrovolníka'),
      );
      await tester.tap(plus);
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      Finder within(Finder finder) =>
          find.descendant(of: dialog, matching: finder);
      final search = within(find.byType(TextField));
      expect(within(find.text('Jiří Šimek')), findsNothing);
      expect(within(find.text('Tereza Novotná')), findsOneWidget);
      await tester.enterText(search, 'dvorak');
      await tester.pump(const Duration(milliseconds: 100));
      expect(within(find.text('Tereza Novotná')), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 100));
      expect(within(find.text('Tereza Novotná')), findsNothing);
      await tester.tap(within(find.text('Roman Dvořák 0')));
      await tester.pumpAndSettle();

      final assignments = editor.activities.first.assignments!;
      final original = assignments.first;
      final added = assignments.last;
      expect(
        (added.userInfo, added.startTime, added.endTime),
        ('roman-0', original.startTime, original.endTime),
      );
      await tester.tap(plus);
      await tester.pumpAndSettle();
      expect(within(find.text('Roman Dvořák 0')), findsNothing);
      await tester.enterText(search, 'nikdo takovy');
      await tester.pump(const Duration(milliseconds: 180));
      expect(
        within(find.text('Žádní odpovídající dobrovolníci.')),
        findsOneWidget,
      );
      await tester.tap(within(find.byIcon(Icons.close)));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        editor.activities.first.assignments!.any((item) => item.id == added.id),
        isFalse,
      );

      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('Upravit aktivitu')),
      );
      await tester.pumpAndSettle();
      final typeField = within(
        find.byWidgetPredicate(
          (widget) =>
              widget is TextField &&
              widget.decoration?.labelText == 'Typ aktivity',
        ),
      );
      expect(typeField, findsNothing);
      await tester.tap(within(find.text('Typ aktivity')));
      await tester.pumpAndSettle();
      await tester.enterText(typeField, 'Organizace');
      await tester.tap(within(find.text('Uložit')));
      await tester.pumpAndSettle();
      expect(editor.activities.first.type, 'Organizace');
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'volunteer table adapts filters and actions to wide and narrow viewports',
    (tester) async {
      final editor = await _pumpEditor(
        tester,
        environment,
        _Server(extraUsers: 2),
      );
      await tester.tap(find.text('Tabulka'));
      await tester.pumpAndSettle();
      final activity = editor.activities.first;
      editor.edit(
        (plan) => plan.configureSignup(
          activity.id,
          'Noční služba',
          'Příprava prostor a odbavení návštěvníků před večerním programem',
          const VolunteerSignup(),
        ),
      );
      await tester.pumpAndSettle();
      final table = find.byKey(const ValueKey('volunteer-activity-table'));
      final row = find.byKey(const ValueKey('activity-table-night'));
      final addOffer = find.descendant(
        of: row,
        matching: find.byTooltip('Přidat termín k přihlášení'),
      );

      tester.view.physicalSize = const Size(2200, 1000);
      await tester.pumpAndSettle();
      final wide = tester.getRect(table);
      expect(wide.width, lessThan(1600));
      expect(wide.center.dx, closeTo(1100, 2));
      expect(
        find.descendant(
          of: row,
          matching: find.text('Přidat termín k přihlášení'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(320, 900);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      expect(tester.getRect(table).width, lessThanOrEqualTo(320));
      expect(addOffer, findsOneWidget);
      expect(
        find.byTooltip(ActivitiesComponentStrings.tooltipZoomIn),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      await tester.tap(
        find.descendant(of: row, matching: find.text('Noční služba')),
      );
      await tester.pumpAndSettle();
      final term = find.descendant(
        of: row,
        matching: find.textContaining('1:00'),
      );
      await tester.ensureVisible(term);
      await tester.pumpAndSettle();
      await tester.tap(term);
      await tester.pumpAndSettle();
      expect(find.byType(InputChip), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(addOffer);
      await tester.pumpAndSettle();
      await tester.tap(addOffer);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'table search finds assignment details and both views share clearable place search',
    (tester) async {
      final editor = await _pumpEditor(tester, environment, _Server());
      await tester.tap(find.text('Tabulka'));
      await tester.pumpAndSettle();
      final night = find.byKey(const ValueKey('activity-table-night'));
      final morning = find.byKey(const ValueKey('activity-table-morning'));
      final search = find.byWidgetPredicate(
        (widget) => widget is TextField &&
            widget.decoration?.hintText == ActivitiesComponentStrings.hintGlobalFilter,
      );
      for (final query in [' nocni sluzba ', 'jiri simek', 'nadvori', 'pulnocni koncert']) {
        await tester.enterText(search, query);
        await tester.pumpAndSettle();
        expect(night, findsOneWidget);
        expect(morning, findsNothing);
      }
      await tester.enterText(search, 'nenalezeno');
      await tester.pumpAndSettle();
      expect(night, findsNothing);
      await tester.enterText(search, '');
      await tester.pumpAndSettle();
      expect(morning, findsOneWidget);

      final field = find.byType(PlacePickerField);
      final picker = find.byType(PlaceSearchDialog);
      Finder inPicker(Finder child) => find.descendant(of: picker, matching: child);
      await tester.tap(find.descendant(of: night, matching: find.byTooltip('Upravit aktivitu')));
      await tester.pumpAndSettle();
      expect(find.text('Bez místa'), findsOneWidget);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.enterText(inPicker(find.byType(TextField)), 'nadvori');
      await tester.pumpAndSettle();
      await tester.tap(inPicker(find.text('Nádvoří')));
      await tester.pumpAndSettle();
      expect(tester.widget<PlacePickerField>(field).selectedPlaceId, 1);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(inPicker(find.byIcon(Icons.close)));
      await tester.pumpAndSettle();
      expect(tester.widget<PlacePickerField>(field).selectedPlaceId, 1);
      await tester.tap(find.text('Uložit'));
      await tester.pumpAndSettle();
      expect(VolunteerSignup.fromActivity(editor.activities.first).placeId, 1);

      await tester.tap(find.text('Časová osa'));
      await tester.pumpAndSettle();
      final timelineActivity = find.byKey(const ValueKey('night'));
      await tester.tap(find.descendant(
        of: timelineActivity,
        matching: find.byTooltip(ActivitiesComponentStrings.tooltipActivityOptions),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upravit aktivitu'));
      await tester.pumpAndSettle();
      expect(tester.widget<PlacePickerField>(field).selectedPlaceId, 1);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(inPicker(find.text('Bez místa')));
      await tester.pumpAndSettle();
      expect(tester.widget<PlacePickerField>(field).selectedPlaceId, isNull);
      await tester.tap(find.text('Uložit'));
      await tester.pumpAndSettle();
      expect(VolunteerSignup.fromActivity(editor.activities.first).placeId, isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'three panels and the timeline filter search Czech data without diacritics',
    (tester) async {
      await _pumpEditor(tester, environment, _Server(extraUsers: 24));
      final fields = <String, (String, String)>{
        ActivitiesComponentStrings.hintSearchUsers: ('jiri', 'Jiří Šimek'),
        ActivitiesComponentStrings.hintSearchPlaces: ('nadvorí', 'Nádvoří'),
        ActivitiesComponentStrings.hintSearchEvents: (
          'pulnocni',
          'Půlnoční koncert',
        ),
        ActivitiesComponentStrings.hintGlobalFilter: ('nocni', 'Noční služba'),
      };
      for (final entry in fields.entries) {
        final field = find.byWidgetPredicate(
          (widget) =>
              widget is TextField && widget.decoration?.hintText == entry.key,
        );
        await tester.enterText(field, entry.value.$1);
        await tester.pumpAndSettle();
        expect(find.text(entry.value.$2), findsWidgets);
      }
      expect(find.text('Úklid po snídani'), findsNothing);
      expect(find.text('Příprava zázemí'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<VolunteerEditorSession> _pumpEditor(
  WidgetTester tester,
  WidgetEnvironmentFixture environment,
  _Server server,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1440, 900);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  late VolunteerEditorSession editor;
  final oldZone = tz.local;
  tz.setLocalLocation(tz.getLocation('Europe/Prague'));
  addTearDown(() => tz.setLocalLocation(oldZone));
  await environment.pumpWidget(
    tester,
    MaterialApp(
      builder: DependencyMaterialBridge.builder,
      home: Scaffold(
        body: ActivitiesContent(
          occasionId: 7,
          createSession: (_, choose, onPublished, onWriteFailed) =>
              editor = server.editor(choose: choose),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return editor;
}

class _Server implements ActivityCommands {
  _Server({this.extraUsers = 0, this.variedActivityEnd = false});

  final int extraUsers;
  final bool variedActivityEnd;
  String actor = 'organizer';
  int version = 3;
  int? draftId;
  int publishes = 0;
  int publications = 0;
  bool failRead = false;
  Future<void>? publishDelay;
  Future<PublishActivitiesResult> Function(Map<String, dynamic>)? onSave;
  final savedTitles = <String>[];
  final consumedSelections = <int?>[];
  List<Map<String, dynamic>>? _published;
  Map<String, dynamic>? _publishedHistory;
  String get publishedTitle => _published!.first['title'] as String;

  VolunteerEditorSession editor({ActivityConflictPrompt? choose}) =>
      VolunteerEditorSession(
        occasionId: 7,
        currentActor: () => actor,
        read: _read,
        commands: this,
        pending: (_) async => null,
        resume: (_) async => throw StateError('No pending receipt'),
        prepareHtml: (html) async => html,
        chooseConflict: choose ?? (_) async => null,
        onPublished: () {},
        onWriteFailed: () {},
        autosaveDelay: const Duration(minutes: 1),
      );

  Future<ActivityEditorSession> _read(int occasion) async {
    if (failRead) throw StateError('Read unavailable');
    final time = OccasionTimeContext.named('Europe/Prague');
    final place = ActivityPlaceModel(id: 1, title: 'Nádvoří');
    DateTime at(int day, int hour) =>
        tz.TZDateTime(time.location, 2026, 10, day, hour);
    final event = ActivityEventModel(
      id: 2,
      title: 'Půlnoční koncert',
      startTime: at(25, 0),
      endTime: at(25, 1),
      place: place,
    );
    final jiri = ActivityUserInfoModel(
      id: 'jiri',
      name: 'Jiří',
      surname: 'Šimek',
    );
    final tereza = ActivityUserInfoModel(
      id: 'tereza',
      name: 'Tereza',
      surname: 'Novotná',
    );
    final others = [
      for (var i = 0; i < extraUsers; i++)
        ActivityUserInfoModel(
          id: 'roman-$i',
          name: 'Roman',
          surname: 'Dvořák $i',
        ),
    ];
    final live = EditDataBundle(
      aggregateVersion: version,
      parentHistoryId: 20 + publishes,
      users: [jiri, ...others, tereza],
      places: [place],
      events: [event],
      activities: [
        ActivityModel(
          id: 'night',
          title: 'Noční služba',
          order: 0,
          isHidden: false,
          assignments: [
            ActivityAssignmentModel(
              id: 'night-shift',
              activityId: 'night',
              user: jiri,
              userInfo: jiri.id,
              places: [place],
              events: [event],
              startTime: at(24, 23),
              endTime: at(25, 1),
            ),
            for (final user in others)
              ActivityAssignmentModel(
                id: user.id,
                activityId: 'night',
                user: user,
                userInfo: user.id,
                startTime: variedActivityEnd ? at(24, 23) : at(25, 10),
                endTime: variedActivityEnd
                    ? at(25, 1).subtract(Duration(minutes: user.id == 'roman-1' ? 5 : 0))
                    : at(25, 12),
              ),
            if (variedActivityEnd)
              ActivityAssignmentModel(
                id: 'roman-1-long',
                activityId: 'night',
                user: others.last,
                userInfo: others.last.id,
                startTime: at(24, 23),
                endTime: at(25, 1),
              ),
          ],
        ),
        ActivityModel(
          id: 'hidden',
          title: 'Příprava zázemí',
          order: 1,
          isHidden: true,
          assignments: [],
        ),
        ActivityModel(
          id: 'morning',
          title: 'Úklid po snídani',
          order: 2,
          isHidden: false,
          assignments: [],
        ),
      ],
    );
    if (_publishedHistory case final published?) {
      final restored = EditDataBundle.fromJson(published)
        ..users = live.users
        ..events = live.events
        ..places = live.places;
      ActivityDataHelper.linkAssignmentsToActivities(restored);
      live.activities = restored.activities;
    }
    final draft = draftId == null
        ? null
        : EditDataBundle(
            id: draftId,
            parentHistoryId: 19,
            activities: [
              ActivityModel(
                id: 'other',
                title: 'Koncept druhé záložky',
                isHidden: false,
              ),
            ],
          );
    return ActivityEditorSession(live, draft);
  }

  @override
  Future<PublishActivitiesResult> discardDraft({
    required int occasionId,
    required int? expectedDraftId,
  }) async {
    if (draftId != expectedDraftId) {
      return PublishActivitiesResult(
        status: 'conflict',
        version: version,
        historyId: null,
      );
    }
    draftId = null;
    return PublishActivitiesResult(
      status: 'applied',
      version: version,
      historyId: null,
    );
  }

  @override
  Future<PublishActivitiesResult> publish({
    required int occasionId,
    required int expectedVersion,
    required List<Map<String, dynamic>> activities,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  }) async {
    publications++;
    consumedSelections.add((history['_consume_autosave'] as Map)['id'] as int?);
    await publishDelay;
    if (expectedVersion != version) {
      return PublishActivitiesResult(
        status: 'conflict',
        version: version,
        historyId: null,
      );
    }
    final fromHistory = EditDataBundle.fromJson(history);
    fromHistory.places = [ActivityPlaceModel(id: 1, title: 'Nádvoří')];
    final time = OccasionTimeContext.named('Europe/Prague');
    fromHistory.events = [
      ActivityEventModel(id: 2, startTime: time.now(), endTime: time.now()),
    ];
    ActivityDataHelper.linkAssignmentsToActivities(fromHistory);
    expect(DbActivities.buildUpdatePayload(fromHistory), activities);
    _published = activities;
    _publishedHistory = history;
    publishes++;
    version++;
    return PublishActivitiesResult(
      status: 'applied',
      version: version,
      historyId: 20 + publishes,
    );
  }

  @override
  Future<PublishActivitiesResult> saveDraft({
    required int occasionId,
    required int expectedVersion,
    required Map<String, dynamic> history,
    required int? parentHistoryId,
  }) async {
    savedTitles.add(
      ((history['activities'] as List).first as Map)['title'] as String,
    );
    if (onSave case final save?) return save(history);
    return PublishActivitiesResult(
      status: 'applied',
      version: version,
      historyId: null,
      draftId: 42,
    );
  }
}
