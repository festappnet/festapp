import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:material_ui/material_ui.dart';

import '../form_strings.dart';
import '../models/holder_models/form_holder.dart';
import 'form_helper.dart';

/// Keeps the existing FormBuilder fields registered while another page is open.
class FormPageFields extends StatelessWidget {
  const FormPageFields({
    super.key,
    required this.formKey,
    required this.holder,
  });

  final GlobalKey<FormBuilderState> formKey;
  final FormHolder holder;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final (index, page) in holder.pages.indexed)
        Offstage(
          key: ValueKey(page.id),
          offstage: index != holder.activePage,
          child: ExcludeFocus(
            excluding: index != holder.activePage,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Focus(
                  skipTraversal: true,
                  child: KeyedSubtree(
                    key: holder.pageHeadings[page.id],
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          FormStrings.pageProgress(index, holder.pages.length),
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        const SizedBox(height: 4),
                        Semantics(
                          header: true,
                          child: Text(
                            page.title,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (page.description case final description?
                    when description.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(description),
                  ),
                const SizedBox(height: 16),
                ...FormHelper.getFormFields(
                  context,
                  formKey,
                  holder,
                  holder.fieldsOnPage(index),
                ),
              ],
            ),
          ),
        ),
    ],
  );
}
