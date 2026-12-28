import 'activity_plan.dart';

class ActivityHistoryHelper {
  final List<ActivityPlanSnapshot> _undoStack = [];
  final List<ActivityPlanSnapshot> _redoStack = [];

  void clear(ActivityPlanSnapshot initialState) {
    _undoStack.clear();
    _redoStack.clear();
    _undoStack.add(initialState);
  }

  void record(ActivityPlanSnapshot newState) {
    _redoStack.clear();
    _undoStack.add(newState);
  }

  ActivityPlanSnapshot? undo() {
    if (!canUndo) return null;
    _redoStack.add(_undoStack.removeLast());
    return _undoStack.last;
  }

  ActivityPlanSnapshot? redo() {
    if (!canRedo) return null;
    final nextState = _redoStack.removeLast();
    _undoStack.add(nextState);
    return nextState;
  }

  bool get canUndo => _undoStack.length > 1;
  bool get canRedo => _redoStack.isNotEmpty;
  ActivityPlanSnapshot? get current => _undoStack.lastOrNull;
}
