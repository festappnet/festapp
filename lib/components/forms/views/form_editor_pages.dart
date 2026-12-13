import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/widgets/app_dialog.dart';

import '../form_strings.dart';
import '../models/form_editor_draft.dart';
import '../models/form_field_draft.dart';
import '../widgets_view/form_helper.dart';

class FormEditorPages extends StatelessWidget {
  const FormEditorPages({
    super.key,
    required this.form,
    required this.buildField,
    required this.onAddField,
    required this.onChanged,
    this.pageAnchor,
  });

  final FormEditorDraft form;
  final Widget Function(FormFieldDraft field) buildField;
  final GlobalKey Function(String pageId)? pageAnchor;
  final ValueChanged<String> onAddField;
  final void Function(VoidCallback edit) onChanged;

  String _pageAction(String action, FormPageDefinition page) =>
      '${FormStrings.page(action)} · ${formEditorPageLabel(page)}';

  Future<void> _remove(BuildContext context, FormPageDefinition page) async {
    final alternatives = form.definition.pages
        .where((other) => other.id != page.id)
        .toList();
    if (alternatives.length == 1) {
      final merge = await showDialog<bool>(
        context: context,
        builder: (context) => AppAlertDialog(
          title: Text(FormStrings.page('merge')),
          content: Text(FormStrings.page('mergeHelp')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(CommonStrings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(FormStrings.page('merge')),
            ),
          ],
        ),
      );
      if (context.mounted && merge == true) {
        onChanged(() => form.removePage(page.id, alternatives.single.id));
      }
      return;
    }
    if (!form.rootFields.any((field) => field.definition.pageId == page.id)) {
      onChanged(() => form.removePage(page.id, alternatives.first.id));
      return;
    }
    final destination = await showDialog<FormPageDefinition>(
      context: context,
      builder: (context) => AppSimpleDialog(
        title: Text(
          FormStrings.page('moveFrom')
              .replaceFirst('{0}', formEditorPageLabel(page)),
        ),
        children: [
          for (final other in alternatives)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, other),
              child: Text(formEditorPageLabel(other)),
            ),
        ],
      ),
    );
    if (context.mounted && destination != null) {
      onChanged(() => form.removePage(page.id, destination.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = form.definition.pages;
    final fields = form.rootsInPageOrder;
    final pageIds = pages.map((page) => page.id).toSet();
    final unassigned = fields
        .where((field) => !pageIds.contains(field.definition.pageId))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                FormStrings.page('pages'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            TextButton.icon(
              onPressed: pages.length == 30
                  ? null
                  : () => onChanged(
                      () => form.addPage(FormStrings.defaultPageTitle),
                    ),
              icon: const Icon(Icons.add),
              label: Text(FormStrings.page('add')),
            ),
          ],
        ),
        for (final page in pages)
          Padding(
            key: ValueKey(page.id),
            padding: const EdgeInsets.only(top: 8, bottom: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  key: pageAnchor?.call(page.id),
                  children: [
                    Expanded(
                      child: TextFormField(
                        initialValue: page.title,
                        maxLength: 160,
                        decoration: InputDecoration(
                          labelText: FormStrings.page('title'),
                          counterText: '',
                          errorText: page.title.trim().isEmpty
                              ? FormStrings.page('titleRequired')
                              : null,
                        ),
                        onChanged: (title) => onChanged(
                          () => form.editPage(page.id, title: title),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: _pageAction('up', page),
                      onPressed: page.order == 0
                          ? null
                          : () => onChanged(
                              () => form.reorderPage(page.id, page.order - 1),
                            ),
                      icon: const Icon(Icons.arrow_upward),
                    ),
                    IconButton(
                      tooltip: _pageAction('down', page),
                      onPressed: page.order == pages.length - 1
                          ? null
                          : () => onChanged(
                              () => form.reorderPage(page.id, page.order + 1),
                            ),
                      icon: const Icon(Icons.arrow_downward),
                    ),
                    IconButton(
                      tooltip: _pageAction(
                        pages.length == 2 ? 'merge' : 'remove',
                        page,
                      ),
                      onPressed: () => _remove(context, page),
                      icon: Icon(
                        pages.length == 2
                            ? Icons.merge_type
                            : Icons.delete_outline,
                      ),
                    ),
                  ],
                ),
                TextFormField(
                  initialValue: page.description,
                  maxLength: 1000,
                  minLines: 1,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: FormStrings.page('description'),
                    counterText: '',
                  ),
                  onChanged: (description) => onChanged(
                    () => form.editPage(page.id, description: description),
                  ),
                ),
                for (final field in fields)
                  if (field.definition.pageId == page.id) buildField(field),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () => onAddField(page.id),
                    icon: const Icon(Icons.add),
                    label: Text(FormStrings.addFieldTitle),
                  ),
                ),
              ],
            ),
          ),
        if (unassigned.isNotEmpty) ...[
          Text(FormStrings.page('unassignedQuestions')),
          for (final field in unassigned) buildField(field),
        ],
      ],
    );
  }
}

String formEditorPageLabel(FormPageDefinition page) {
  final number = FormStrings.defaultPageTitle(page.order);
  final title = page.title.trim();
  return title.isEmpty || title == number ? number : '$number · $title';
}

Future<({String pageId, FormFieldDraft? before})?> showFormFieldPlacement(
  BuildContext context,
  FormEditorDraft form,
  FormFieldDraft field,
  String title,
) async {
  final action = FormStrings.page('moveQuestion').replaceFirst('{0}', title);
  final destination = await showDialog<FormPageDefinition>(
    context: context,
    builder: (context) => AppSimpleDialog(
      title: Text(action),
      children: [
        for (final page in form.definition.pages)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, page),
            child: Text(formEditorPageLabel(page)),
          ),
      ],
    ),
  );
  if (!context.mounted || destination == null) return null;
  final siblings = form.rootsInPageOrder
      .where(
        (other) =>
            !identical(field, other) &&
            other.definition.pageId == destination.id,
      )
      .toList();
  final titles = siblings.map(formEditorFieldTitle).toList();
  final seen = <String>{};
  final repeated = {
    for (final title in titles)
      if (!seen.add(title)) title,
  };
  return showDialog<({String pageId, FormFieldDraft? before})>(
    context: context,
    builder: (context) => AppSimpleDialog(
      title: Text(formEditorPageLabel(destination)),
      children: [
        for (final (index, sibling) in siblings.indexed)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, (
              pageId: destination.id,
              before: sibling,
            )),
            child: Text(
              FormStrings.page('moveBefore').replaceFirst(
                '{0}',
                repeated.contains(titles[index])
                    ? '${index + 1}. ${titles[index]}'
                    : titles[index],
              ),
            ),
          ),
        SimpleDialogOption(
          onPressed: () =>
              Navigator.pop(context, (pageId: destination.id, before: null)),
          child: Text(FormStrings.page('moveEnd')),
        ),
      ],
    ),
  );
}

String formEditorFieldTitle(FormFieldDraft field) =>
    field.definition.title?.trim().isNotEmpty == true
    ? field.definition.title!
    : FormHelper.defaultFieldTitle(
        field.definition.type,
        isRequired: field.definition.isRequired ?? false,
      );
