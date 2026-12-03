import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/forms.dart';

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
  });
  final List<FormFieldNavigationItem> fields;
  final List<FormPageDefinition> pages;
  final Object? selectedIdentity;
  final String? selectedSection;
  final VoidCallback onAvailability;
  final VoidCallback onIntroduction;
  final ValueChanged<FormFieldDraft> onField;

  Widget _fieldTile(FormFieldNavigationItem item) => ListTile(
    key: ValueKey(item.identity),
    selected: selectedIdentity == item.identity,
    title: Text(item.title),
    onTap: () => onField(item.field),
  );

  @override
  Widget build(BuildContext context) => ListView(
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
        selected: selectedIdentity == null && selectedSection == 'availability',
        title: Text(FormStrings.availability),
        onTap: onAvailability,
      ),
      ListTile(
        selected: selectedIdentity == null && selectedSection == 'introduction',
        title: Text(FormStrings.formIntroduction),
        onTap: onIntroduction,
      ),
      const Divider(),
      if (pages.isEmpty)
        for (final item in fields) _fieldTile(item)
      else
        for (final page in pages) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              page.title.trim().isEmpty
                  ? FormStrings.defaultPageTitle(page.order)
                  : page.title,
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          for (final item in fields)
            if (item.field.definition.pageId == page.id) _fieldTile(item),
        ],
    ],
  );
}
