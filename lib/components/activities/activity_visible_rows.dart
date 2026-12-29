import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'constants.dart';

typedef ActivityGestureRow = ({String activityId, String userId});

/// Keeps the whole activity in the reorderable list, while the contained bars
/// are built only near the same outer vertical viewport.
class ActivityVisibleRows extends StatefulWidget {
  const ActivityVisibleRows({
    required this.activityId,
    required this.scroll,
    required this.rowKeys,
    required this.buildRow,
    required this.activeRow,
    super.key,
  });

  final String activityId;
  final ScrollController scroll;
  final List<String> rowKeys;
  final IndexedWidgetBuilder buildRow;
  final ValueListenable<ActivityGestureRow?> activeRow;

  @override
  State<ActivityVisibleRows> createState() => _ActivityVisibleRowsState();
}

class _ActivityVisibleRowsState extends State<ActivityVisibleRows>
    with AutomaticKeepAliveClientMixin<ActivityVisibleRows> {
  static const _overscanRows = 6;
  static const _rowHeight = ActivityConstants.kTimelineRowHeight;

  final _mountedRows = <String, Widget>{};
  double? _top;
  bool _measureQueued = false;
  int _first = 0;
  int _end = 24;
  int _pinned = -1;

  @override
  bool get wantKeepAlive =>
      widget.activeRow.value?.activityId == widget.activityId;

  @override
  void initState() {
    super.initState();
    widget.scroll.addListener(_scrollChanged);
    widget.activeRow.addListener(_activeRowChanged);
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant ActivityVisibleRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scroll != widget.scroll) {
      oldWidget.scroll.removeListener(_scrollChanged);
      widget.scroll.addListener(_scrollChanged);
      _top = null;
    }
    if (oldWidget.activeRow != widget.activeRow) {
      oldWidget.activeRow.removeListener(_activeRowChanged);
      widget.activeRow.addListener(_activeRowChanged);
    }
    _mountedRows.clear();
    _scheduleMeasure();
  }

  void _scheduleMeasure() {
    if (_measureQueued) return;
    _measureQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureQueued = false;
      if (!mounted || widget.scroll.positions.length != 1) return;
      final render = context.findRenderObject();
      final viewport = RenderAbstractViewport.maybeOf(render);
      if (render is! RenderBox ||
          !render.hasSize ||
          !render.attached ||
          viewport == null)
        return;
      _top = viewport.getOffsetToReveal(render, 0).offset;
      _updateRange();
    });
  }

  void _activeRowChanged() {
    updateKeepAlive();
    _scrollChanged();
  }

  void _scrollChanged() {
    if (_top == null ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks) {
      _scheduleMeasure();
    } else {
      _updateRange();
    }
  }

  void _updateRange() {
    final top = _top;
    if (top == null || widget.scroll.positions.length != 1) return;
    final position = widget.scroll.position;
    if (!position.hasViewportDimension) return;
    final length = widget.rowKeys.length;
    final first =
        (((position.pixels - top) / _rowHeight).floor() - _overscanRows).clamp(
          0,
          length,
        );
    final end =
        (((position.pixels + position.viewportDimension - top) / _rowHeight)
                    .ceil() +
                _overscanRows)
            .clamp(first, length);
    final active = widget.activeRow.value;
    final index = active?.activityId == widget.activityId
        ? widget.rowKeys.indexOf(active!.userId)
        : -1;
    final pinned = index >= first && index < end ? -1 : index;
    if (first == _first && end == _end && pinned == _pinned) return;
    setState(() {
      _first = first;
      _end = end;
      _pinned = pinned;
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final length = widget.rowKeys.length;
    // Keep an active drag mounted if scrolling moves its original row away.
    final indexes = [
      if (_pinned >= 0 && _pinned < _first && _pinned < length) _pinned,
      for (var index = _first; index < _end && index < length; index++) index,
      if (_pinned >= _end && _pinned < length) _pinned,
    ];
    final wantedKeys = {for (final index in indexes) widget.rowKeys[index]};
    _mountedRows.removeWhere((key, _) => !wantedKeys.contains(key));
    return SizedBox(
      height: length * _rowHeight,
      child: Stack(
        children: [
          for (final index in indexes)
            Positioned(
              key: ValueKey(widget.rowKeys[index]),
              top: index * _rowHeight,
              left: 0,
              right: 0,
              height: _rowHeight,
              child: _mountedRows.putIfAbsent(
                widget.rowKeys[index],
                () => widget.buildRow(context, index),
              ),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    widget.scroll.removeListener(_scrollChanged);
    widget.activeRow.removeListener(_activeRowChanged);
    super.dispose();
  }
}
