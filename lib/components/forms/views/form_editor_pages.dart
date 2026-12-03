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
    required this.onChanged,
  });

  final FormEditorDraft form;
  final void Function(VoidCallback edit) onChanged;

  String _pageLabel(FormPageDefinition page) {
    final number = FormStrings.defaultPageTitle(page.order);
    final title = page.title.trim();
    return title.isEmpty || title == number ? number : '$number · $title';
  }

  String _pageAction(String action, FormPageDefinition page) =>
      '${FormStrings.page(action)} · ${_pageLabel(page)}';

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
          FormStrings.page('moveFrom').replaceFirst('{0}', _pageLabel(page)),
        ),
        children: [
          for (final other in alternatives)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, other),
              child: Text(_pageLabel(other)),
            ),
        ],
      ),
    );
    if (context.mounted && destination != null) {
      onChanged(() => form.removePage(page.id, destination.id));
    }
  }

  String _fieldTitle(FormFieldDraft field) =>
      field.definition.title?.trim().isNotEmpty == true
      ? field.definition.title!
      : FormHelper.fieldTypeToLocale(field.definition.type ?? '');

  @override
  Widget build(BuildContext context) {
    final pages = form.definition.pages;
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
              label: Text(FormStrings.page(pages.isEmpty ? 'split' : 'add')),
            ),
          ],
        ),
        if (pages.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(FormStrings.page('intro')),
          ),
        for (final page in pages)
          Card(
            key: ValueKey(page.id),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          FormStrings.defaultPageTitle(page.order),
                          style: Theme.of(context).textTheme.labelLarge,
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
                    initialValue: page.title,
                    maxLength: 160,
                    decoration: InputDecoration(
                      labelText: FormStrings.page('title'),
                      errorText: page.title.trim().isEmpty
                          ? FormStrings.page('titleRequired')
                          : null,
                    ),
                    onChanged: (title) =>
                        onChanged(() => form.editPage(page.id, title: title)),
                  ),
                  TextFormField(
                    initialValue: page.description,
                    maxLength: 1000,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: FormStrings.page('description'),
                    ),
                    onChanged: (description) => onChanged(
                      () => form.editPage(page.id, description: description),
                    ),
                  ),
                  if (!form.rootFields.any(
                    (field) => field.definition.pageId == page.id,
                  ))
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(FormStrings.page('emptyPage')),
                    ),
                  for (final field in form.rootFields.where(
                    (field) => field.definition.pageId == page.id,
                  ))
                    ListTile(
                      key: ObjectKey(field),
                      contentPadding: EdgeInsets.zero,
                      title: Text(_fieldTitle(field)),
                      trailing: PopupMenuButton<String>(
                        tooltip: FormStrings.page('moveQuestion')
                            .replaceFirst('{0}', _fieldTitle(field)),
                        icon: const Icon(Icons.drive_file_move_outline),
                        onSelected: (id) =>
                            onChanged(() => form.moveField(field, id)),
                        itemBuilder: (context) => [
                          for (final other in pages)
                            if (other.id != page.id)
                              PopupMenuItem(
                                value: other.id,
                                child: Text(_pageLabel(other)),
                              ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
