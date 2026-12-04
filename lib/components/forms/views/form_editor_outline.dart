import 'package:festapp_core/forms.dart';
import 'package:flutter/rendering.dart' show RenderBox;
import 'package:flutter/widgets.dart' show EdgeDraggingAutoScroller;
import 'package:material_ui/material_ui.dart';

import '../form_strings.dart';
import '../models/form_field_draft.dart';
import '../widgets_editor/form_fields_navigation_controller.dart';

class FormEditorOutline extends StatefulWidget {
  const FormEditorOutline({
    super.key,
    required this.fields,
    this.pages = const [],
    required this.selectedIdentity,
    required this.selectedSection,
    required this.onAvailability,
    required this.onIntroduction,
    required this.onField,
    this.onPage,
    this.onAddPageField,
    this.onPlacePageField,
    this.onMovePageField,
  });

  final List<FormFieldNavigationItem> fields;
  final List<FormPageDefinition> pages;
  final Object? selectedIdentity;
  final String? selectedSection;
  final VoidCallback onAvailability;
  final VoidCallback onIntroduction;
  final ValueChanged<FormFieldDraft> onField;
  final ValueChanged<String>? onPage;
  final ValueChanged<String>? onAddPageField;
  final void Function(
    FormFieldDraft field,
    String pageId,
    FormFieldDraft? before,
  )?
  onPlacePageField;
  final ValueChanged<FormFieldDraft>? onMovePageField;

  @override
  State<FormEditorOutline> createState() => _FormEditorOutlineState();
}

typedef _DropSlot = ({
  String pageId,
  FormFieldDraft? row,
  FormFieldDraft? before,
  FormFieldDraft? after,
});

class _FormEditorOutlineState extends State<FormEditorOutline> {
  final _scroll = ScrollController();
  final _viewportKey = GlobalKey();
  final _slotKeys = <Object, GlobalKey>{};
  final _slots = <Object, _DropSlot>{};
  EdgeDraggingAutoScroller? _autoScroller;
  DragTargetDetails<FormFieldDraft>? _drag;
  ({Object key, bool upper})? _indicator;

  RenderBox? _box(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  ({Object key, bool upper})? _slotAt(Offset offset) {
    final viewport = _box(_viewportKey);
    if (viewport == null ||
        !(Offset.zero & viewport.size).contains(
          viewport.globalToLocal(offset),
        )) {
      return null;
    }
    for (final entry in _slots.entries) {
      final box = _box(_slotKeys[entry.key]!);
      if (box == null) continue;
      final local = box.globalToLocal(offset);
      if ((Offset.zero & box.size).contains(local)) {
        return (
          key: entry.key,
          upper: entry.value.row != null && local.dy < box.size.height / 2,
        );
      }
    }
    return null;
  }

  void _updateIndicator() {
    final drag = _drag;
    if (!mounted || drag == null) return;
    final position = _slotAt(drag.offset);
    final next =
        position != null && !identical(_slots[position.key]?.row, drag.data)
        ? position
        : null;
    if (next != _indicator) setState(() => _indicator = next);
  }

  void _trackDrag(DragTargetDetails<FormFieldDraft> details) {
    _drag = details;
    _updateIndicator();
    final viewport = _box(_viewportKey);
    if (viewport == null || !_scroll.hasClients) return;
    final scrollable = _scroll.position.context as ScrollableState;
    if (_autoScroller?.scrollable != scrollable) {
      _autoScroller?.stopAutoScroll();
      _autoScroller = EdgeDraggingAutoScroller(
        scrollable,
        velocityScalar: 18,
        onScrollViewScrolled: () {
          final drag = _drag;
          if (mounted && drag != null) _trackDrag(drag);
        },
      );
    }
    final bandHeight = viewport.size.height.clamp(0, 48).toDouble();
    _autoScroller!.startAutoScrollIfNecessary(
      Rect.fromCenter(center: details.offset, width: 0, height: bandHeight),
    );
  }

  void _clearDrag() {
    _autoScroller?.stopAutoScroll();
    _drag = null;
    if (_indicator != null) setState(() => _indicator = null);
  }

  void _drop(DragTargetDetails<FormFieldDraft> details) {
    // Scrolling can move the rows under a stationary pointer.
    final position = _slotAt(details.offset);
    _clearDrag();
    if (position == null) return;
    final slot = _slots[position.key];
    if (slot != null && !identical(details.data, slot.row)) {
      widget.onPlacePageField?.call(
        details.data,
        slot.pageId,
        position.upper ? slot.before : slot.after,
      );
    }
  }

  @override
  void dispose() {
    _autoScroller?.stopAutoScroll();
    _scroll.dispose();
    super.dispose();
  }

  Widget _fieldTile(FormFieldNavigationItem item) => ListTile(
    dense: true,
    selected: widget.selectedIdentity == item.identity,
    title: Text(item.title),
    onTap: () => widget.onField(item.field),
    trailing: widget.onPlacePageField == null
        ? null
        : Draggable<FormFieldDraft>(
            data: item.field,
            maxSimultaneousDrags: 1,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            feedback: Material(
              elevation: 3,
              borderRadius: BorderRadius.circular(8),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 216),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(item.title),
                ),
              ),
            ),
            child: IconButton(
              key: ValueKey(('drag-field', item.identity)),
              tooltip: FormStrings.page('moveQuestion')
                  .replaceFirst('{0}', item.title),
              onPressed: () => widget.onMovePageField?.call(item.field),
              icon: const Icon(Icons.drag_indicator),
            ),
          ),
  );

  Widget _pageTitle(BuildContext context, FormPageDefinition page) => ListTile(
    dense: true,
    selected:
        widget.selectedIdentity == null && widget.selectedSection == page.id,
    onTap: widget.onPage == null ? null : () => widget.onPage!(page.id),
    title: Text(
      page.title.trim().isEmpty
          ? FormStrings.defaultPageTitle(page.order)
          : page.title,
      style: Theme.of(context).textTheme.labelLarge,
    ),
  );

  Widget _slot(Object id, _DropSlot slot, Widget child) {
    if (widget.onPlacePageField == null) {
      return KeyedSubtree(key: ValueKey(id), child: child);
    }
    _slots[id] = slot;
    final position = _indicator;
    return Stack(
      key: ValueKey(id),
      children: [
        KeyedSubtree(
          key: _slotKeys.putIfAbsent(id, GlobalKey.new),
          child: child,
        ),
        if (position != null && position.key == id)
          Positioned(
            left: 8,
            right: 8,
            top: position.upper ? 0 : null,
            bottom: position.upper ? null : 0,
            child: IgnorePointer(
              child: ColoredBox(
                color: Theme.of(context).colorScheme.primary,
                child: const SizedBox(height: 3),
              ),
            ),
          ),
      ],
    );
  }

  Iterable<Widget> _pageItems(
    BuildContext context,
    FormPageDefinition page,
  ) sync* {
    final items = widget.fields
        .where((item) => item.field.definition.pageId == page.id)
        .toList();
    yield _slot(
      ('page-drop', page.id),
      (
        pageId: page.id,
        row: null,
        before: null,
        after: items.firstOrNull?.field,
      ),
      _pageTitle(context, page),
    );
    for (final (index, item) in items.indexed) {
      yield _slot(item.identity, (
        pageId: page.id,
        row: item.field,
        before: item.field,
        after: index + 1 < items.length ? items[index + 1].field : null,
      ), _fieldTile(item));
    }
    if (items.isEmpty && widget.onAddPageField != null) {
      yield _slot(
        ('empty-page-drop', page.id),
        (pageId: page.id, row: null, before: null, after: null),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: () => widget.onAddPageField!(page.id),
            icon: const Icon(Icons.add, size: 16),
            label: Text(FormStrings.addFieldTitle),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = widget.pages;
    final fields = widget.fields;
    final pageIds = pages.map((page) => page.id).toSet();
    final unassigned = fields
        .where((item) => !pageIds.contains(item.field.definition.pageId))
        .toList();
    _slots.clear();
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Text(
          FormStrings.formOutline,
          style: Theme.of(context).textTheme.titleSmall,
        ),
      ),
      ListTile(
        selected:
            widget.selectedIdentity == null &&
            widget.selectedSection == 'availability',
        title: Text(FormStrings.availability),
        onTap: widget.onAvailability,
      ),
      ListTile(
        selected:
            widget.selectedIdentity == null &&
            widget.selectedSection == 'introduction',
        title: Text(FormStrings.formIntroduction),
        onTap: widget.onIntroduction,
      ),
      const Divider(),
      if (pages.isEmpty)
        for (final item in fields)
          KeyedSubtree(key: ValueKey(item.identity), child: _fieldTile(item))
      else ...[
        for (final page in pages) ..._pageItems(context, page),
        if (unassigned.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 2),
            child: Text(FormStrings.page('unassignedQuestions')),
          ),
          for (final item in unassigned)
            KeyedSubtree(key: ValueKey(item.identity), child: _fieldTile(item)),
        ],
      ],
    ];
    _slotKeys.removeWhere((key, _) => !_slots.containsKey(key));
    return DragTarget<FormFieldDraft>(
      onWillAcceptWithDetails: (details) =>
          widget.onPlacePageField != null &&
          fields.any((item) => identical(item.field, details.data)),
      onMove: _trackDrag,
      onLeave: (_) => _clearDrag(),
      onAcceptWithDetails: _drop,
      builder: (context, _, _) => ListView(
        key: _viewportKey,
        controller: _scroll,
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: 12),
        children: children,
      ),
    );
  }
}
