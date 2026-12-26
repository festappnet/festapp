import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/app_logger.dart';

import 'activity_commands.dart';
import 'activity_data_helper.dart';
import 'activity_history_helper.dart';
import 'activity_model.dart';
import 'activity_plan.dart';
import 'constants.dart';
import 'db_activities.dart';

enum ActivityEditorPhase { loading, editing, publishing, conflict, recovering }

enum ActivityConflictChoice { useDraft, usePublished }

enum ActivityConflictReason {
  publishedChanged,
  staleDraft,
  remainingDraft,
  expiredWrite,
}

typedef ActivityConflictPrompt = Future<ActivityConflictChoice?> Function(
  ActivityConflictReason reason,
);

class VolunteerEditorSession extends ChangeNotifier {
  VolunteerEditorSession({
    required this.occasionId,
    required this.currentActor,
    required this.read,
    required this.commands,
    required this.pending,
    required this.resume,
    required this.prepareHtml,
    required this.chooseConflict,
    required this.onPublished,
    required this.onWriteFailed,
    this.onPublishRejected,
    this.readyToAutosave,
    this.autosaveDelay = ActivityConstants.autosaveInterval,
  }) : actor = currentActor();

  final int occasionId;
  final String? actor;
  final String? Function() currentActor;
  final Future<ActivityEditorSession> Function(int) read;
  final ActivityCommands commands;
  final Future<ClientCommandIntent?> Function(int) pending;
  final Future<PublishActivitiesResult> Function(ClientCommandIntent) resume;
  final Future<String> Function(String) prepareHtml;
  final ActivityConflictPrompt chooseConflict;
  final VoidCallback onPublished;
  final VoidCallback onWriteFailed;
  final void Function(String reason, String? shiftId)? onPublishRejected;
  final Duration autosaveDelay;
  final bool Function()? readyToAutosave;

  final _history = ActivityHistoryHelper();
  bool get canUndo => canEdit && _history.canUndo;
  bool get canRedo => canEdit && _history.canRedo;
  List<ActivityModel>? _workingActivities;
  bool get hasPlan => _workingActivities != null;
  List<ActivityModel> get activities => hasPlan
      ? UnmodifiableListView(_workingActivities!)
      : const [];
  List<ActivityUserInfoModel> _users = const [];
  List<ActivityUserInfoModel> get users => _users;
  List<ActivityPlaceModel> _places = const [];
  List<ActivityPlaceModel> get places => _places;
  List<ActivityEventModel> _events = const [];
  List<ActivityEventModel> get events => _events;
  int _aggregateVersion = 0;
  int get aggregateVersion => _aggregateVersion;
  int? _latestPublishId;
  int? get latestPublishId => _latestPublishId;
  ActivityEditorPhase _phase = ActivityEditorPhase.loading;
  ActivityEditorPhase get phase => _phase;
  int _revision = 0;
  int get revision => _revision;
  int _planGeneration = 0;
  int get planGeneration => _planGeneration;
  int _savedRevision = 0;
  int _loadedDraftRevision = -1;
  bool _loadedDraft = false;
  int? _draftId;
  int? get selectedDraftId => _draftId;
  int? _savedDraftId;
  bool _disposed = false;
  bool get isCurrent => !_disposed && currentActor() == actor;
  bool get canEdit =>
      isCurrent &&
      hasPlan &&
      _phase == ActivityEditorPhase.editing &&
      !needsRead &&
      (_pendingIntent == null ||
          _pendingIntent!.operation == ActivityWrite.draft.rpc);
  bool _needsRead = false;
  Future<void> Function()? _retryRead;
  bool get needsRead => _needsRead;
  ClientCommandIntent? _pendingIntent;
  bool get hasPendingWrite => _pendingIntent != null;
  bool get hasPendingPublish =>
      _pendingIntent?.operation == ActivityWrite.publish.rpc;
  bool _autosavePausedOnConflict = false;
  bool get isSaved => _savedDraftId != null && _savedRevision == _revision;
  bool get canPublish =>
      canEdit && !hasPendingWrite && (_loadedDraft || _differentFromPublished);
  bool _differentFromPublished = false;
  ActivityPlanSnapshot? _publishedPlan;
  Timer? _timer;
  Future<void>? _saving;
  int? _pendingDraftRevision;
  bool _draftSaveFailed = false;
  bool get draftSaveFailed => _draftSaveFailed;

  ActivityPlanSnapshot _snapshot() => ActivityPlanSnapshot(
    _workingActivities ?? const [],
    previous: _history.current,
  );

  void _updatePublicationStatus() {
    final current = _history.current;
    _differentFromPublished =
        current != null && _publishedPlan?.sameContent(current) != true;
  }

  Future<void> open() async {
    if (!isCurrent) return;
    _phase = ActivityEditorPhase.loading;
    _notify();
    try {
      _pendingIntent = await pending(occasionId);
      if (!isCurrent) return;
      await _readAndInstall(
        explicitDraftChoice: _needsRead,
        offerDraft: !hasPendingWrite,
      );
    } catch (error) {
      _readFailed(error);
    } finally {
      _finishExclusiveOperation();
    }
  }

  Future<void> _readAndInstall({
    bool offerDraft = true,
    bool explicitDraftChoice = false,
  }) async {
    final session = await read(occasionId);
    if (!isCurrent) return;
    final published = session.bundle;
    final draft = session.draft;
    bool useDraft = false;
    bool stale = false;
    if (offerDraft && draft != null) {
      stale = draft.parentHistoryId != published.parentHistoryId;
      if (stale || explicitDraftChoice) {
        final choice = await chooseConflict(
          stale
              ? ActivityConflictReason.staleDraft
              : ActivityConflictReason.remainingDraft,
        );
        if (!isCurrent) return;
        useDraft = choice == ActivityConflictChoice.useDraft;
        final id = draft.id;
        if (choice == ActivityConflictChoice.usePublished && id != null) {
          try {
            final result = await commands.discardDraft(
              occasionId: occasionId,
              expectedDraftId: id,
            );
            if (!isCurrent) return;
            if (result.conflicted) {
              // The selected draft disappeared. Read again before offering any
              // other draft. A new ID always requires a new user decision.
              await _readAndInstall(explicitDraftChoice: true);
              return;
            }
            if (!result.confirmed) onWriteFailed();
          } catch (error) {
            await _observePending(error);
          }
        }
      } else {
        useDraft = true;
      }
    }
    if (!isCurrent) return;
    _needsRead = false;
    _retryRead = null;
    _install(published, useDraft ? draft : null, stale: stale);
  }

  void _install(
    EditDataBundle published,
    EditDataBundle? draft, {
    required bool stale,
  }) {
    _users = List.unmodifiable(published.users ?? const []);
    _places = List.unmodifiable(published.places ?? const []);
    _events = List.unmodifiable(published.events ?? const []);
    _aggregateVersion = published.aggregateVersion;
    _latestPublishId = published.parentHistoryId;
    _workingActivities = List.of(published.activities ?? const [])
      ..sort((a, b) => (a.order ?? 0).compareTo(b.order ?? 0));
    _publishedPlan = ActivityPlanSnapshot(_workingActivities!);
    _draftId = draft?.id;
    _savedDraftId = _draftId;
    if (draft != null) {
      _workingActivities = _hydrate(draft);
    }
    _planGeneration++;
    _revision++;
    _draftSaveFailed = false;
    _autosavePausedOnConflict = false;
    _savedRevision = stale && draft != null ? -1 : _revision;
    _loadedDraft = draft != null;
    _loadedDraftRevision = _revision;
    _history.clear(draft == null ? _publishedPlan! : _snapshot());
    _updatePublicationStatus();
  }

  List<ActivityModel> _hydrate(EditDataBundle document) {
    document.users = _users;
    document.places = _places;
    document.events = _events;
    ActivityDataHelper.linkAssignmentsToActivities(document);
    return (document.activities ?? [])
      ..sort((a, b) => (a.order ?? 0).compareTo(b.order ?? 0));
  }

  bool edit(bool Function(ActivityPlan) apply) {
    if (!canEdit || !apply(ActivityPlan(_workingActivities!)))
      return false;
    _record();
    return true;
  }

  void _record() {
    _history.record(_snapshot());
    _didEdit();
  }

  void undo() {
    if (canEdit) _restore(_history.undo());
  }

  void redo() {
    if (canEdit) _restore(_history.redo());
  }

  void _restore(ActivityPlanSnapshot? snapshot) {
    if (snapshot == null) return;
    _workingActivities = snapshot.materialize();
    _planGeneration++;
    _didEdit();
  }

  Future<void> restoreHistory(
    Future<EditDataBundle?> Function() getHistory,
  ) async {
    if (!canEdit) return;
    final revision = _revision;
    final document = await getHistory();
    if (!canEdit || document == null || _revision != revision) return;
    // Keep the current write precondition. A competing publication must still
    // be resolved explicitly through the usual conflict flow.
    _workingActivities = _hydrate(document);
    _planGeneration++;
    _record();
  }

  void _didEdit() {
    _autosavePausedOnConflict = false;
    _revision++;
    _updatePublicationStatus();
    _scheduleSave();
    _notify();
  }

  void _scheduleSave() {
    _timer?.cancel();
    if (canEdit &&
        !hasPendingWrite &&
        !_autosavePausedOnConflict &&
        _savedRevision != _revision) {
      _timer = Timer(autosaveDelay, () => unawaited(saveNow()));
    }
  }

  Future<EditDataBundle> _prepare() async {
    final document = EditDataBundle(
      activities: _history.current!.materialize(),
      id: _draftId,
      aggregateVersion: _aggregateVersion,
      parentHistoryId: _latestPublishId,
    );
    for (final activity in document.activities!) {
      activity.description = await prepareHtml(activity.description ?? '');
    }
    return document;
  }

  Future<void> saveNow() {
    if (_saving != null) return _saving!;
    if (!canEdit ||
        hasPendingWrite ||
        readyToAutosave?.call() == false ||
        _savedRevision == _revision)
      return Future.value();
    _draftSaveFailed = false;
    final revision = _revision;
    final operation = _save(revision);
    _saving = operation;
    return operation.whenComplete(() {
      _saving = null;
      if (_revision != revision) _scheduleSave();
    });
  }

  Future<void> _save(int revision) async {
    try {
      final document = await _prepare();
      if (!canEdit || _revision != revision) return;
      _pendingDraftRevision = revision;
      final result = await commands.saveDraft(
        occasionId: occasionId,
        expectedVersion: document.aggregateVersion,
        history: document.toJsonEditor(),
        parentHistoryId: document.parentHistoryId,
      );
      if (!isCurrent) return;
      if (result.confirmed) {
        _acceptDraftReceipt(result, revision);
      } else if (result.conflicted && _phase == ActivityEditorPhase.editing) {
        await _resolveConflict();
      } else if (!result.conflicted) {
        _draftSaveFailed = true;
        onWriteFailed();
      }
    } catch (error) {
      await _observePending(error);
      _draftSaveFailed = true;
    } finally {
      _notify();
    }
  }

  void _acceptDraftReceipt(PublishActivitiesResult result, int? revision) {
    _savedDraftId = result.draftId;
    // An unchanged result can identify an equivalent draft another tab saved.
    // The published request may consume only a draft actually selected here.
    if (result.status == 'applied' && revision != null) {
      _draftId = result.draftId;
    }
    _savedRevision = revision ?? -1;
    _draftSaveFailed = false;
  }

  Future<void> publish(Future<bool> Function() confirmPreparation) async {
    if (!canPublish) return;
    _phase = ActivityEditorPhase.publishing;
    _timer?.cancel();
    _notify();
    try {
      await _saving;
      if (!isCurrent ||
          hasPendingWrite ||
          !await confirmPreparation() ||
          !isCurrent)
        return;
      final document = await _prepare();
      if (!isCurrent) return;
      final result = await commands.publish(
        occasionId: occasionId,
        expectedVersion: document.aggregateVersion,
        activities: DbActivities.buildUpdatePayload(document),
        history: {
          ...document.toJsonEditor(),
          '_consume_autosave': {'id': document.id},
        },
        parentHistoryId: document.parentHistoryId,
      );
      if (!isCurrent) return;
      if (result.confirmed) {
        await _publicationConfirmed(result);
      } else if (result.conflicted) {
        await _resolveConflict();
      } else if (result.rejectionReason != null && onPublishRejected != null) {
        onPublishRejected!(result.rejectionReason!, result.rejectedShiftId);
      } else {
        onWriteFailed();
      }
    } catch (error) {
      await _observePending(error);
    } finally {
      _finishExclusiveOperation();
    }
  }

  Future<void> _publicationConfirmed(PublishActivitiesResult result) async {
    _aggregateVersion = result.version;
    _latestPublishId = result.historyId;
    _draftId = null;
    _savedDraftId = null;
    _loadedDraft = false;
    _differentFromPublished = false;
    _publishedPlan = _history.current;
    _history.clear(_publishedPlan!);
    _savedRevision = _revision;
    onPublished();
    try {
      await _readAndInstall(explicitDraftChoice: true);
    } catch (error) {
      _readFailed(error);
    }
  }

  Future<void> _resolveConflict() async {
    _autosavePausedOnConflict = true;
    _phase = ActivityEditorPhase.conflict;
    _notify();
    try {
      final choice = await chooseConflict(
        ActivityConflictReason.publishedChanged,
      );
      if (!isCurrent || choice == null) return;
      if (choice == ActivityConflictChoice.usePublished) {
        try {
          if (isCurrent) await _readAndInstall(offerDraft: false);
        } catch (error) {
          _readFailed(error, retry: () => _readAndInstall(offerDraft: false));
        }
      } else {
        try {
          await _rebase();
        } catch (error) {
          _readFailed(error, retry: _rebase);
        }
      }
    } finally {
      if (isCurrent) _phase = ActivityEditorPhase.editing;
      _notify();
    }
  }

  Future<void> _rebase() async {
    final session = await read(occasionId);
    if (!isCurrent) return;
    // Keep only the selected draft even if the server advertises a newer ID.
    _aggregateVersion = session.bundle.aggregateVersion;
    _latestPublishId = session.bundle.parentHistoryId;
    _publishedPlan = ActivityPlanSnapshot(
      session.bundle.activities ?? const [],
    );
    _autosavePausedOnConflict = false;
    _savedRevision = -1;
    _revision++;
    _needsRead = false;
    _retryRead = null;
    _updatePublicationStatus();
  }

  Future<void> retryRead() async {
    if (!isCurrent || _phase != ActivityEditorPhase.editing) return;
    final readAgain = _retryRead;
    if (readAgain == null) {
      await open();
      return;
    }
    _phase = ActivityEditorPhase.loading;
    _notify();
    try {
      await readAgain();
    } catch (error) {
      _readFailed(error, retry: readAgain);
    } finally {
      _finishExclusiveOperation();
    }
  }

  Future<void> retry() async {
    if (!isCurrent || _phase != ActivityEditorPhase.editing) return;
    final intent = _pendingIntent;
    if (intent == null) {
      if (needsRead) {
        await retryRead();
      } else {
        await saveNow();
      }
      return;
    }
    _phase = ActivityEditorPhase.recovering;
    _notify();
    try {
      final result = await resume(intent);
      if (!isCurrent) return;
      if (result.acknowledgeExpired case final acknowledge?) {
        await _resolveExpired(acknowledge);
        return;
      }
      _pendingIntent = null;
      if (result.confirmed &&
          intent.operation == ActivityWrite.publish.rpc &&
          hasPlan) {
        await _publicationConfirmed(result);
      } else if (result.confirmed &&
          intent.operation == ActivityWrite.draft.rpc &&
          _revision != _loadedDraftRevision) {
        _acceptDraftReceipt(result, _pendingDraftRevision);
      } else if (result.conflicted && _revision != _loadedDraftRevision) {
        await _resolveConflict();
      } else if (intent.operation == ActivityWrite.publish.rpc &&
          hasPlan &&
          result.rejectionReason != null &&
          onPublishRejected != null) {
        onPublishRejected!(result.rejectionReason!, result.rejectedShiftId);
      } else {
        try {
          await _readAndInstall(explicitDraftChoice: true);
        } catch (error) {
          _readFailed(error);
        }
      }
    } catch (error) {
      await _observePending(error);
    } finally {
      _finishExclusiveOperation();
    }
  }

  Future<void> _resolveExpired(Future<void> Function() acknowledge) async {
    final session = await read(occasionId);
    if (!isCurrent) return;
    final choice = await chooseConflict(ActivityConflictReason.expiredWrite);
    if (!isCurrent || choice == null) return;
    await acknowledge();
    if (!isCurrent) return;
    _pendingIntent = null;
    _needsRead = false;
    if (choice == ActivityConflictChoice.usePublished ||
        !hasPlan ||
        _revision == _loadedDraftRevision) {
      _install(session.bundle, null, stale: false);
    } else {
      _aggregateVersion = session.bundle.aggregateVersion;
      _latestPublishId = session.bundle.parentHistoryId;
      _draftId = null;
      _savedDraftId = null;
      _publishedPlan = ActivityPlanSnapshot(
        session.bundle.activities ?? const [],
      );
      _savedRevision = -1;
      _revision++;
      _updatePublicationStatus();
    }
  }

  Future<void> _observePending(Object error) async {
    if (!isCurrent) return;
    AppLogger.error('Activity editor write failed: $error');
    try {
      final intent = await pending(occasionId);
      if (isCurrent) _pendingIntent = intent;
    } catch (lookupError) {
      AppLogger.error('Activity editor recovery lookup failed: $lookupError');
      _needsRead = true;
    }
    if (isCurrent) onWriteFailed();
  }

  void _readFailed(Object error, {Future<void> Function()? retry}) {
    if (!isCurrent) return;
    AppLogger.error('Activity editor read failed: $error');
    _needsRead = true;
    _retryRead = retry;
  }

  void _finishExclusiveOperation() {
    if (!isCurrent) return;
    _phase = ActivityEditorPhase.editing;
    _scheduleSave();
    _notify();
  }

  void _notify() {
    if (isCurrent) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
