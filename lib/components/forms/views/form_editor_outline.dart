import 'package:festapp_core/forms.dart';
import 'package:flutter/rendering.dart' show RenderBox;
import 'package:material_ui/material_ui.dart';

import '../form_strings.dart';
import '../models/form_field_draft.dart';
import '../widgets_editor/form_fields_navigation_controller.dart';

class FormEditorOutline extends StatelessWidget {
  const FormEditorOutline({
    super.key,
    required this.fields,
    this.pages = const [],
    required this.selectedIdentity,
    required this.selectedSection,
    required this.onAvailability,
    required this.onIntroduction,
    required this.onField,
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
  final ValueChanged<String>? onAddPageField;
  final void Function(
    FormFieldDraft field,
    String pageId,
    FormFieldDraft? before,
  )?
  onPlacePageField;
  final ValueChanged<FormFieldDraft>? onMovePageField;

  Widget _fieldTile(FormFieldNavigationItem item) => ListTile(
    dense: true,
    selected: selectedIdentity == item.identity,
    title: Text(item.title),
    onTap: () => onField(item.field),
    trailing: onPlacePageField == null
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
              onPressed: () => onMovePageField?.call(item.field),
              icon: const Icon(Icons.drag_indicator),
            ),
          ),
  );

  Widget _pageTitle(BuildContext context, FormPageDefinition page) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 10, 8, 2),
    child: Text(
      page.title.trim().isEmpty
          ? FormStrings.defaultPageTitle(page.order)
          : page.title,
      style: Theme.of(context).textTheme.labelLarge,
    ),
  );

  Iterable<Widget> _pageItems(
    BuildContext context,
    FormPageDefinition page,
  ) sync* {
    final items = fields
        .where((item) => item.field.definition.pageId == page.id)
        .toList();
    final place = onPlacePageField;
    final title = _pageTitle(context, page);
    yield place == null
        ? title
        : _OutlineDropTarget(
            key: ValueKey(('page-drop', page.id)),
            onDrop: (field, _) =>
                place(field, page.id, items.firstOrNull?.field),
            child: title,
          );
    for (final (index, item) in items.indexed) {
      final tile = _fieldTile(item);
      yield place == null
          ? KeyedSubtree(key: ValueKey(item.identity), child: tile)
          : _OutlineDropTarget(
              key: ValueKey(item.identity),
              row: item.field,
              onDrop: (field, beforeRow) => place(
                field,
                page.id,
                beforeRow
                    ? item.field
                    : index + 1 < items.length
                    ? items[index + 1].field
                    : null,
              ),
              child: tile,
            );
    }
    if (items.isEmpty && onAddPageField != null) {
      yield _OutlineDropTarget(
        key: ValueKey(('empty-page-drop', page.id)),
        onDrop: (field, _) => place?.call(field, page.id, null),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: () => onAddPageField!(page.id),
            icon: const Icon(Icons.add, size: 16),
            label: Text(FormStrings.addFieldTitle),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pageIds = pages.map((page) => page.id).toSet();
    final unassigned = fields
        .where((item) => !pageIds.contains(item.field.definition.pageId))
        .toList();
    return ListView(
      primary: false,
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Text(
            FormStrings.formOutline,
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
        ListTile(
          selected:
              selectedIdentity == null && selectedSection == 'availability',
          title: Text(FormStrings.availability),
          onTap: onAvailability,
        ),
        ListTile(
          selected:
              selectedIdentity == null && selectedSection == 'introduction',
          title: Text(FormStrings.formIntroduction),
          onTap: onIntroduction,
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
              KeyedSubtree(
                key: ValueKey(item.identity),
                child: _fieldTile(item),
              ),
          ],
        ],
      ],
    );
  }
}

class _OutlineDropTarget extends StatefulWidget {
  const _OutlineDropTarget({
    super.key,
    required this.onDrop,
    required this.child,
    this.row,
  });

  final FormFieldDraft? row;
  final void Function(FormFieldDraft field, bool beforeRow) onDrop;
  final Widget child;

  @override
  State<_OutlineDropTarget> createState() => _OutlineDropTargetState();
}

class _OutlineDropTargetState extends State<_OutlineDropTarget> {
  bool? _before;

  bool _isBefore(Offset offset) {
    if (widget.row == null) return false;
    final box = context.findRenderObject() as RenderBox;
    return box.globalToLocal(offset).dy < box.size.height / 2;
  }

  @override
  Widget build(BuildContext context) => DragTarget<FormFieldDraft>(
    onWillAcceptWithDetails: (details) => !identical(details.data, widget.row),
    onMove: (details) {
      if (identical(details.data, widget.row)) return;
      final before = _isBefore(details.offset);
      if (before != _before) setState(() => _before = before);
    },
    onLeave: (_) {
      if (_before != null) setState(() => _before = null);
    },
    onAcceptWithDetails: (details) {
      final before = _isBefore(details.offset);
      setState(() => _before = null);
      widget.onDrop(details.data, before);
    },
    builder: (context, candidates, _) => Stack(
      children: [
        widget.child,
        if (candidates.isNotEmpty && _before != null)
          Positioned(
            left: 8,
            right: 8,
            top: _before! ? 0 : null,
            bottom: _before! ? null : 0,
            child: IgnorePointer(
              child: ColoredBox(
                color: Theme.of(context).colorScheme.primary,
                child: const SizedBox(height: 3),
              ),
            ),
          ),
      ],
    ),
  );
}
