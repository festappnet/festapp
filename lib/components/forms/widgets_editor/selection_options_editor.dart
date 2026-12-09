import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/form_field_draft.dart';
import 'package:fstapp/components/forms/models/form_option_draft.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:material_ui/material_ui.dart';

import 'description_tooltip.dart';
import 'option_editor_dialog.dart';

class SelectionOptionsEditor extends StatefulWidget {
  const SelectionOptionsEditor({
    super.key,
    required this.field,
    required this.occasionId,
    required this.onChanged,
  });

  final FormFieldDraft field;
  final int? occasionId;
  final VoidCallback onChanged;

  static Widget preview(BuildContext context, FormFieldDraft field) {
    final options = field.options.where(
      (option) => option.title.trim().isNotEmpty,
    );
    if (options.isEmpty) {
      return Text(
        FormStrings.noOptions,
        style: Theme.of(context).textTheme.bodyMedium,
      );
    }
    return Column(
      children: [
        for (final option in options)
          Row(
            children: [
              _defaultControl(field, option.title),
              Flexible(child: Text(option.title)),
              if (option.description?.trim().isNotEmpty == true)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: DescriptionTooltip(
                    description: option.description!,
                    child: const Icon(Icons.description, size: 16),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  @override
  State<SelectionOptionsEditor> createState() => _SelectionOptionsEditorState();
}

bool _isMultiple(FormFieldDraft field) =>
    field.definition.type == FormMetadata.fieldTypeSelectMany;

Widget _defaultControl(
  FormFieldDraft field,
  String title, {
  ValueChanged<bool>? onChanged,
}) {
  final selected = DefaultValueHelper.read(field.definition.data);
  if (_isMultiple(field)) {
    return Checkbox(
      value: selected is List && selected.contains(title),
      onChanged: onChanged == null ? null : (value) => onChanged(value == true),
    );
  }
  return Radio<String>(
    value: title,
    groupValue: selected is String ? selected : null,
    onChanged: onChanged == null ? null : (value) => onChanged(value != null),
  );
}

class _SelectionOptionsEditorState extends State<SelectionOptionsEditor> {
  final _newOption = TextEditingController();

  FormFieldDraft get _field => widget.field;

  void _edit(VoidCallback change) {
    setState(change);
    widget.onChanged();
  }

  void _setMetadata(Object? data) {
    _field.definition = _field.definition.copyWith(data: data);
  }

  Future<void> _editDescription(FormOptionDraft option) async {
    final coordinator = HtmlEditingScope.maybeOf(context);
    await showDialog(
      context: context,
      builder: (context) => OptionDetailEditorDialog(
        option: option,
        coordinator: coordinator,
        occasionId: widget.occasionId,
      ),
    );
    if (mounted) _edit(() {});
  }

  void _addOption() {
    final title = _newOption.text;
    if (title.trim().isEmpty) return;
    _edit(() {
      _field.options.add(FormOptionDraft(title, title));
      _newOption.clear();
    });
  }

  @override
  void dispose() {
    _newOption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final multiple = _isMultiple(_field);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          FormStrings.options,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 2),
        Text(
          multiple
              ? FormStrings.defaultSelectionHintMulti
              : FormStrings.defaultSelectionHintSingle,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        for (final (index, option) in _field.options.indexed)
          Row(
            key: ObjectKey(option),
            children: [
              _defaultControl(
                _field,
                option.title,
                onChanged: option.title.trim().isEmpty
                    ? null
                    : (selected) => _edit(() {
                        final data = _field.definition.data;
                        _setMetadata(
                          multiple
                              ? DefaultValueHelper.toggleInList(
                                  data,
                                  option.title,
                                  selected,
                                )
                              : DefaultValueHelper.write(
                                  data,
                                  selected ? option.title : null,
                                ),
                        );
                      }),
              ),
              Expanded(
                child: _OptionLabel(
                  option: option,
                  onChanged: (value) => _edit(() {
                    _setMetadata(
                      DefaultValueHelper.rename(
                        _field.definition.data,
                        option.title,
                        value,
                      ),
                    );
                    option.title = value;
                  }),
                ),
              ),
              PopupMenuButton<String>(
                onSelected: (_) => _editDescription(option),
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'additional_settings',
                    child: Text(FormStrings.additionalSettings),
                  ),
                ],
                icon: const Icon(Icons.more_vert),
              ),
              IconButton(
                icon: const Icon(Icons.delete),
                onPressed: _field.options.length == 1
                    ? null
                    : () => _edit(() {
                        _field.options.removeAt(index);
                        _setMetadata(
                          DefaultValueHelper.remove(
                            _field.definition.data,
                            option.title,
                          ),
                        );
                      }),
              ),
            ],
          ),
        if (!multiple &&
            DefaultValueHelper.readString(_field.definition.data) != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: TextButton.icon(
              icon: const Icon(Icons.clear, size: 16),
              label: Text(FormStrings.clearDefaultSelection),
              onPressed: () => _edit(() {
                _setMetadata(
                  DefaultValueHelper.write(_field.definition.data, null),
                );
              }),
            ),
          ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _newOption,
                decoration: InputDecoration(
                  hintText: FormStrings.enterOptionValue,
                  border: const UnderlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(icon: const Icon(Icons.add), onPressed: _addOption),
          ],
        ),
      ],
    );
  }
}

class _OptionLabel extends StatefulWidget {
  const _OptionLabel({required this.option, required this.onChanged});

  final FormOptionDraft option;
  final ValueChanged<String> onChanged;

  @override
  State<_OptionLabel> createState() => _OptionLabelState();
}

class _OptionLabelState extends State<_OptionLabel> {
  late final _controller = TextEditingController(text: widget.option.title);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      decoration: InputDecoration(
        border: const UnderlineInputBorder(),
        hintText: FormStrings.enterOptionValue,
        suffixIcon: widget.option.description?.trim().isNotEmpty == true
            ? DescriptionTooltip(
                description: widget.option.description!,
                child: const Icon(Icons.description, size: 20),
              )
            : null,
      ),
      onChanged: widget.onChanged,
    );
  }
}
