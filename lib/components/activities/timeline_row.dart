// timeline_row.dart
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'activity_timeline_geometry.dart';
import 'constants.dart';

class TimelineRow extends StatefulWidget {
  final ActivityTimelineGeometry geometry;
  final DateTime itemStart, itemEnd;
  final void Function(DateTime finalStart, DateTime finalEnd) onDragEnd;
  // MODIFIED: Changed back to accept TapUpDetails
  final void Function(TapUpDetails details)? onTapBar;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragCancel;
  final ValueNotifier<double> pan;
  final int gestureEpoch;
  final Color? barColor;
  final bool draggable;
  final void Function(dynamic droppedItemData)? onPlaceOrEventDropped;
  final ActivityAssignmentModel? assignment;
  final bool isDarkMode;
  final bool isPreview;
  // REMOVED: final LayerLink layerLink;

  const TimelineRow({
    super.key,
    required this.geometry,
    required this.itemStart,
    required this.itemEnd,
    required this.onDragEnd,
    this.onTapBar,
    this.onDragStart,
    this.onDragCancel,
    required this.pan,
    required this.gestureEpoch,
    this.barColor,
    this.draggable = true,
    this.onPlaceOrEventDropped,
    this.assignment,
    // REMOVED: required this.layerLink,
    required this.isDarkMode,
    this.isPreview = false,
  });

  @override
  _TimelineRowState createState() => _TimelineRowState();
}

class _TimelineRowState extends State<TimelineRow> {
  late double _leftPct, _widthPct;
  late DateTime _dragItemStartInternal, _dragItemEndInternal;
  double _dragStartX = 0;
  ActivityInterval? _gestureOriginal;
  bool _isPlaceOrEventDragOver = false;

  // Style Constants
  static const double _barHorizontalPadding = 3.0;
  static const double _minVisibleTextWidth = 25.0;
  static const double _spacing = 6.0;
  static const double _avatarSize = 20.0;
  static const double _avatarMarginRight = 6.0;
  static const double _iconSize = 14.0;
  static const double _countTextSize = 10.0;
  static const double _detailTextSize = 10.0;
  static const double _timeTextSize = 11.0;
  static const double _iconTextPadding = 2.0;

  @override
  void initState() {
    super.initState();
    _resetPreview();
  }

  @override
  void didUpdateWidget(covariant TimelineRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gestureEpoch != widget.gestureEpoch ||
        oldWidget.itemStart != widget.itemStart ||
        oldWidget.itemEnd != widget.itemEnd ||
        oldWidget.geometry != widget.geometry || !widget.draggable) {
      _resetPreview();
    }
  }

  void _resetPreview() {
    _gestureOriginal = null;
    _showInterval((start: widget.itemStart, end: widget.itemEnd));
  }

  void _showInterval(ActivityInterval interval) {
    _dragItemStartInternal = interval.start;
    _dragItemEndInternal = interval.end;
    final geometry = widget.geometry;
    final width = geometry.width;
    _leftPct = width <= 0 ? 0 : (geometry.xAt(interval.start) / width).clamp(0, 1);
    final right = width <= 0 ? 0 : (geometry.xAt(interval.end) / width).clamp(0, 1);
    _widthPct = (right - _leftPct).clamp(0, 1).toDouble();
  }

  void _startGesture(DragStartDetails details) {
    if (!widget.draggable) return;
    widget.onDragStart?.call();
    _dragStartX = details.globalPosition.dx - widget.pan.value;
    _gestureOriginal = (start: widget.itemStart, end: widget.itemEnd);
  }

  void _updateGesture(DragUpdateDetails details, ActivityGesture gesture) {
    final original = _gestureOriginal;
    if (!widget.draggable || original == null) return;
    final delta = widget.geometry.deltaForPixels(details.globalPosition.dx - widget.pan.value - _dragStartX);
    setState(() => _showInterval(widget.geometry.project(gesture, original, delta)));
  }

  void _finishGesture(DragEndDetails details) {
    if (!widget.draggable || _gestureOriginal == null) return;
    _gestureOriginal = null;
    widget.onDragEnd(_dragItemStartInternal, _dragItemEndInternal);
  }

  void _cancelGesture() {
    widget.onDragCancel?.call();
    setState(_resetPreview);
  }

  String _formatTime(DateTime dt) {
    return "${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}";
  }

  @override
  Widget build(BuildContext context) {
    final isPreviewItem = widget.isPreview;
    final Color contentColor = Colors.white.withOpacity(0.95);

    // Unified Text Styles
    final TextStyle timeTextStyle = TextStyle(
        color: contentColor,
        fontSize: _timeTextSize,
        fontWeight: FontWeight.w500);
    final TextStyle detailTextStyle = TextStyle(
        color: contentColor.withOpacity(0.85), fontSize: _detailTextSize);
    final TextStyle countTextStyle = TextStyle(
        fontSize: _countTextSize, color: contentColor.withOpacity(0.85));

    // Unified Icon Style
    final Color iconColor = contentColor.withOpacity(0.85);

    return LayoutBuilder(builder: (c, bc) {
      if (bc.maxWidth <= 0) return const SizedBox.shrink();

      final currentItemWidthPx =
          (bc.maxWidth * _widthPct).clamp(0.0, bc.maxWidth);
      if (currentItemWidthPx < 1.0 && widget.draggable && !isPreviewItem) {
        return const SizedBox.shrink();
      }

      List<Widget> barChildren = [];
      final borderWidth = _isPlaceOrEventDragOver
          ? 1.8
          : (widget.draggable || isPreviewItem ? 1.0 : 0.5);
      double availableWidthForContent =
          currentItemWidthPx - 2 * (_barHorizontalPadding + borderWidth);
      double textWidth(String value, TextStyle style) {
        final painter = TextPainter(
          text: TextSpan(
            text: value,
            style: DefaultTextStyle.of(context).style.merge(style),
          ),
          textScaler: MediaQuery.textScalerOf(context),
          textDirection: Directionality.of(context),
          maxLines: 1,
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      // 1. Avatar
      var userInfo = widget.assignment?.user;
      if (userInfo != null) {
        final initials = userInfo
            .toFullNameString()
            .split(' ')
            .map((w) => w.isNotEmpty ? w[0] : '')
            .take(2)
            .join()
            .toUpperCase();
        Color userAvatarBgColor = ActivityConstants.darkUserColors[
            userInfo.hashCode % ActivityConstants.darkUserColors.length];
        final double avatarWidgetWidth = _avatarSize + _avatarMarginRight;
        if (availableWidthForContent >= avatarWidgetWidth) {
          barChildren.add(Container(
            width: _avatarSize,
            height: _avatarSize,
            margin: EdgeInsets.only(right: _avatarMarginRight),
            decoration: BoxDecoration(
                color: userAvatarBgColor
                    .withOpacity(widget.isDarkMode ? 0.85 : 0.95),
                shape: BoxShape.circle,
                border: Border.all(
                    color: Colors.white.withOpacity(0.4), width: 0.75)),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                initials,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: _avatarSize * 0.4,
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ));
          availableWidthForContent -= avatarWidgetWidth;
        } else {
          const double minAvatarPlaceholder = 1.0;
          if (availableWidthForContent >= minAvatarPlaceholder) {
            barChildren.add(SizedBox(width: minAvatarPlaceholder));
            availableWidthForContent -= minAvatarPlaceholder;
          }
        }
      } else {
        const double noAvatarPadding = _spacing;
        if (availableWidthForContent >= noAvatarPadding) {
          barChildren.add(SizedBox(width: noAvatarPadding));
          availableWidthForContent -= noAvatarPadding;
        }
      }

      // 2. Time Text
      final String timeText =
          "${_formatTime(_dragItemStartInternal)} - ${_formatTime(_dragItemEndInternal)}";
      final timeTextMeasuredWidth = textWidth(timeText, timeTextStyle);
      bool timeTextAdded = false;
      bool timeTextExpanded = false;

      if (availableWidthForContent >= timeTextMeasuredWidth) {
        barChildren.add(Text(timeText,
            style: timeTextStyle,
            overflow: TextOverflow.clip,
            softWrap: false));
        availableWidthForContent -= timeTextMeasuredWidth;
        timeTextAdded = true;
      } else if (availableWidthForContent >= _minVisibleTextWidth) {
        barChildren.add(Expanded(
            child: Text(timeText,
                style: timeTextStyle,
                overflow: TextOverflow.ellipsis,
                softWrap: false)));
        availableWidthForContent = 0;
        timeTextAdded = true;
        timeTextExpanded = true;
      }

      // 3. Icons
      final placeCount = widget.assignment?.places.length ?? 0;
      final eventCount = widget.assignment?.events.length ?? 0;
      bool iconsAdded = false;

      if (timeTextAdded && (placeCount > 0 || eventCount > 0)) {
        double iconsRequiredWidth = 0;
        List<Widget> tempIconWidgets = [];

        if (placeCount > 0 || eventCount > 0) {
          iconsRequiredWidth += _spacing; // Space before first icon set

          if (placeCount > 0) {
            iconsRequiredWidth += _iconSize;
            if (placeCount > 1) {
              iconsRequiredWidth += _iconTextPadding +
                  textWidth('$placeCount', countTextStyle);
            }
          }
          if (placeCount > 0 && eventCount > 0)
            iconsRequiredWidth +=
                _spacing; // Space between place and event icons

          if (eventCount > 0) {
            iconsRequiredWidth += _iconSize;
            if (eventCount > 1) {
              iconsRequiredWidth += _iconTextPadding +
                  textWidth('$eventCount', countTextStyle);
            }
          }
        }

        if (availableWidthForContent >= iconsRequiredWidth) {
          tempIconWidgets.add(SizedBox(width: _spacing));

          if (placeCount > 0) {
            tempIconWidgets.add(
                Icon(Icons.location_pin, size: _iconSize, color: iconColor));
            if (placeCount > 1) {
              tempIconWidgets.add(Padding(
                padding: const EdgeInsets.only(left: _iconTextPadding),
                child: Text('$placeCount', style: countTextStyle),
              ));
            }
            if (eventCount > 0) tempIconWidgets.add(SizedBox(width: _spacing));
          }

          if (eventCount > 0) {
            tempIconWidgets
                .add(Icon(Icons.event, size: _iconSize, color: iconColor));
            if (eventCount > 1) {
              tempIconWidgets.add(Padding(
                padding: const EdgeInsets.only(left: _iconTextPadding),
                child: Text('$eventCount', style: countTextStyle),
              ));
            }
          }
          barChildren.addAll(tempIconWidgets);
          availableWidthForContent -= iconsRequiredWidth;
          iconsAdded = true;
        }
      }

      // 4. Detail Text (Place/Event Title)
      String? placeTitle;
      if (placeCount == 1) {
        placeTitle = widget.assignment?.places.firstOrNull?.title;
      }
      String? eventTitle;
      if (eventCount == 1) {
        eventTitle = widget.assignment?.events.firstOrNull?.title;
      }
      String detailText = placeTitle ?? eventTitle ?? "";
      bool detailTextExpanded = false;

      if ((timeTextAdded || iconsAdded) && detailText.isNotEmpty) {
        final double requiredSpaceForDetailText = _spacing +
            _minVisibleTextWidth; // Space before detail text + min width

        if (availableWidthForContent >= requiredSpaceForDetailText) {
          barChildren.add(SizedBox(width: _spacing));
          barChildren.add(Expanded(
            child: Text(
              detailText,
              style: detailTextStyle,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
            ),
          ));
          availableWidthForContent = 0;
          detailTextExpanded = true;
        }
      }

      bool hasExpandedChild = timeTextExpanded || detailTextExpanded;

      if (!hasExpandedChild) {
        if (barChildren.isNotEmpty || currentItemWidthPx > 0) {
          barChildren.add(const Expanded(child: SizedBox.shrink()));
        }
      }

      Widget barContent = Padding(
        padding: const EdgeInsets.symmetric(horizontal: _barHorizontalPadding),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.start,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: barChildren,
        ),
      );

      Widget itemBar = Container(
        decoration: BoxDecoration(
          color: (widget.barColor ?? Theme.of(context).primaryColor)
              .withOpacity(widget.draggable || isPreviewItem
                  ? (widget.isDarkMode ? 0.75 : 0.85)
                  : (widget.isDarkMode ? 0.45 : 0.55)),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: _isPlaceOrEventDragOver
                ? Colors.greenAccent.shade400
                : (widget.barColor ?? Theme.of(context).primaryColor)
                    .withOpacity(widget.isDarkMode ? 0.9 : 1.0),
            width: borderWidth,
          ),
          boxShadow: (widget.draggable || isPreviewItem)
              ? [
                  BoxShadow(
                      color: Colors.black.withOpacity(0.20),
                      blurRadius: 1.5,
                      offset: Offset(0, 1))
                ]
              : null,
        ),
        child: Stack(clipBehavior: Clip.hardEdge, children: [
          Positioned.fill(child: barContent),
          if (widget.draggable && !isPreviewItem) ...[
            Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: 10.clamp(0, currentItemWidthPx / 3).toDouble(),
                child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragStart: _startGesture,
                    onHorizontalDragUpdate: (d) =>
                        _updateGesture(d, ActivityGesture.resizeStart),
                    onHorizontalDragEnd: _finishGesture,
                    onHorizontalDragCancel: _cancelGesture,
                    child: MouseRegion(
                        cursor: SystemMouseCursors.resizeLeftRight,
                        child: Container(color: Colors.transparent)))),
            Positioned(
                right: 0,
                top: 0,
                bottom: 0,
                width: 10.clamp(0, currentItemWidthPx / 3).toDouble(),
                child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragStart: _startGesture,
                    onHorizontalDragUpdate: (d) =>
                        _updateGesture(d, ActivityGesture.resizeEnd),
                    onHorizontalDragEnd: _finishGesture,
                    onHorizontalDragCancel: _cancelGesture,
                    child: MouseRegion(
                        cursor: SystemMouseCursors.resizeLeftRight,
                        child: Container(color: Colors.transparent)))),
          ],
        ]),
      );

      // MODIFICATION POINT: This widget is now much simpler.
      Widget interactiveItemBar = GestureDetector(
        onTapUp: widget.draggable && !isPreviewItem
            ? (details) {
                if (widget.onTapBar != null) widget.onTapBar!(details);
              }
            : null,
        onHorizontalDragStart:
            widget.draggable && !isPreviewItem ? _startGesture : null,
        onHorizontalDragUpdate: widget.draggable && !isPreviewItem
            ? (d) => _updateGesture(d, ActivityGesture.move)
            : null,
        onHorizontalDragEnd:
            widget.draggable && !isPreviewItem ? _finishGesture : null,
        onHorizontalDragCancel:
            widget.draggable && !isPreviewItem ? _cancelGesture : null,
        child: itemBar,
      );

      return Stack(children: [
        Positioned(
          key: const ValueKey("assignment-bar"),
          left: (bc.maxWidth * _leftPct).clamp(
              0.0, bc.maxWidth - (widget.draggable || isPreviewItem ? 1 : 0)),
          width: currentItemWidthPx.clamp(
              widget.draggable || isPreviewItem ? 1.0 : 0.0, bc.maxWidth),
          top: 1,
          bottom: 1,
          child: widget.onPlaceOrEventDropped != null &&
                  widget.draggable &&
                  !isPreviewItem
              ? DragTarget<Object>(
                  builder: (BuildContext context, List<Object?> candidateData,
                      List<dynamic> rejectedData) {
                    return interactiveItemBar;
                  },
                  onWillAcceptWithDetails: (details) {
                    if (details.data is ActivityPlaceModel ||
                        details.data is ActivityEventModel) {
                      if (mounted) {
                        setState(() {
                          _isPlaceOrEventDragOver = true;
                        });
                      }
                      return true;
                    }
                    if (_isPlaceOrEventDragOver && mounted) {
                      setState(() {
                        _isPlaceOrEventDragOver = false;
                      });
                    }
                    return false;
                  },
                  onAcceptWithDetails: (details) {
                    widget.onPlaceOrEventDropped?.call(details.data);
                    if (mounted) {
                      setState(() {
                        _isPlaceOrEventDragOver = false;
                      });
                    }
                  },
                  onLeave: (data) {
                    if (mounted) {
                      setState(() {
                        _isPlaceOrEventDragOver = false;
                      });
                    }
                  },
                )
              : interactiveItemBar,
        ),
      ]);
    });
  }
}
