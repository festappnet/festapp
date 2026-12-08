import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/widgets/standard_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

class ProductBuyerFieldsEditor extends StatefulWidget {
  const ProductBuyerFieldsEditor({super.key, required this.product});

  final ProductModel product;

  static Future<ProductModel?> show(
    BuildContext context,
    ProductModel product,
  ) => showDialog<ProductModel>(
    context: context,
    builder: (_) => ProductBuyerFieldsEditor(product: product),
  );

  @override
  State<ProductBuyerFieldsEditor> createState() =>
      _ProductBuyerFieldsEditorState();
}

String _text(String key) => 'ProductBuyerFields.$key'.tr();

class _ChoiceDraft {
  _ChoiceDraft(this.id, this.label);

  final String id;
  final TextEditingController label;
}

class _FieldDraft {
  _FieldDraft(this.id, this.type, this.label, this.required, this.options);

  final String id;
  final ProductBuyerFieldType type;
  final TextEditingController label;
  bool required;
  final List<_ChoiceDraft> options;
  final anchor = GlobalKey();
}

class _ProductBuyerFieldsEditorState extends State<ProductBuyerFieldsEditor> {
  final _scrollController = ScrollController();
  final _controllers = <TextEditingController>[];
  late final List<_FieldDraft> _fields;
  _FieldDraft? _expandedQuestion;
  bool _showErrors = false;
  late int _purchaseLimit;

  bool get _quantityAllowed =>
      widget.product.allowsQuantity ??
      widget.product.productTypeString != ProductModel.spotType;

  TextEditingController _controller([String? text]) {
    final controller = TextEditingController(text: text);
    _controllers.add(controller);
    return controller;
  }

  @override
  void initState() {
    super.initState();
    _purchaseLimit = widget.product.maxPerParticipant ?? 1;
    _fields = [
      for (final field
          in widget.product.buyerFields ?? const <ProductBuyerField>[])
        _FieldDraft(
          field.id,
          field.type,
          _controller(field.label),
          field.required,
          [
            for (final option in field.options)
              _ChoiceDraft(option.id, _controller(option.label)),
          ],
        ),
    ];
  }

  @override
  void dispose() {
    _scrollController.dispose();
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _add(ProductBuyerFieldType type) {
    final field = _FieldDraft(const Uuid().v4(), type, _controller(), false, [
      if (type != ProductBuyerFieldType.text)
        _ChoiceDraft(const Uuid().v4(), _controller()),
    ]);
    setState(() {
      _fields.add(field);
      _expandedQuestion = field;
    });
    _reveal(field);
  }

  void _reveal(_FieldDraft field) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = field.anchor.currentContext;
      if (!mounted || anchor == null) return;
      Scrollable.ensureVisible(
        anchor,
        duration: const Duration(milliseconds: 180),
      );
    });
  }

  bool _validLabel(String value) {
    final length = value.trim().runes.length;
    return length > 0 && length <= ProductBuyerField.maxLabelLength;
  }

  bool _validQuestion(_FieldDraft field) =>
      _validLabel(field.label.text) &&
      (field.type == ProductBuyerFieldType.text ||
          (field.options.isNotEmpty &&
              field.options.every((option) => _validLabel(option.label.text))));

  void _save() {
    final invalid = _fields
        .where((field) => !_validQuestion(field))
        .firstOrNull;
    if (invalid != null) {
      setState(() {
        _showErrors = true;
        _expandedQuestion = invalid;
      });
      _reveal(invalid);
      return;
    }
    Navigator.of(context).pop(
      widget.product.copyWith(
        maxPerParticipant: _quantityAllowed ? _purchaseLimit : 1,
        buyerFields: [
          for (final field in _fields)
            ProductBuyerField(
              id: field.id,
              type: field.type,
              label: field.label.text.trim(),
              required: field.required,
              options: [
                for (final option in field.options)
                  ProductBuyerChoice(
                    id: option.id,
                    label: option.label.text.trim(),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  String _typeLabel(ProductBuyerFieldType type) => _text(switch (type) {
    ProductBuyerFieldType.text => 'noteType',
    ProductBuyerFieldType.select => 'singleChoiceType',
    ProductBuyerFieldType.selectMany => 'multipleChoiceType',
  });

  Widget _label(TextEditingController controller, String label) =>
      TextFormField(
        controller: controller,
        decoration: InputDecoration(labelText: label, isDense: true),
        autovalidateMode: _showErrors
            ? AutovalidateMode.always
            : AutovalidateMode.disabled,
        validator: (value) =>
            _validLabel(value ?? '') ? null : _text('invalid'),
      );

  void _moveQuestion(int index, int target) {
    setState(() => _fields.insert(target, _fields.removeAt(index)));
  }

  Widget _question(int index) {
    final field = _fields[index];
    final expanded = _expandedQuestion == field;
    final title = field.label.text.trim();
    final options = field.options
        .map((option) => option.label.text.trim())
        .where((label) => label.isNotEmpty)
        .join(', ');
    final theme = Theme.of(context);
    return Padding(
      key: field.anchor,
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: theme.colorScheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: theme.colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(12),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              expanded: expanded,
              child: ListTile(
                title: Text(title.isEmpty ? _text('label') : title),
                titleTextStyle: theme.textTheme.titleMedium,
                subtitle: Text(
                  [
                    _typeLabel(field.type),
                    _text(field.required ? 'required' : 'optional'),
                    if (!expanded && options.isNotEmpty) options,
                  ].join(' · '),
                  maxLines: expanded ? null : 3,
                  overflow: expanded ? null : TextOverflow.ellipsis,
                ),
                trailing: Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                ),
                onTap: () => setState(() {
                  _expandedQuestion = expanded ? null : field;
                }),
              ),
            ),
            if (expanded)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _label(field.label, _text('label')),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(_text('required')),
                      value: field.required,
                      onChanged: (value) =>
                          setState(() => field.required = value == true),
                    ),
                    if (field.type != ProductBuyerFieldType.text) ...[
                      for (final (optionIndex, option) in field.options.indexed)
                        Row(
                          key: ValueKey(option.id),
                          children: [
                            Expanded(
                              child: _label(
                                option.label,
                                '${_text('option')} ${optionIndex + 1}',
                              ),
                            ),
                            IconButton(
                              tooltip: CommonStrings.delete,
                              onPressed: field.options.length == 1
                                  ? null
                                  : () => setState(
                                      () => field.options.remove(option),
                                    ),
                              icon: const Icon(Icons.delete_outline),
                            ),
                          ],
                        ),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          onPressed:
                              field.options.length >=
                                  ProductBuyerField.maxOptions
                              ? null
                              : () => setState(
                                  () => field.options.add(
                                    _ChoiceDraft(
                                      const Uuid().v4(),
                                      _controller(),
                                    ),
                                  ),
                                ),
                          icon: const Icon(Icons.add),
                          label: Text(_text('addOption')),
                        ),
                      ),
                    ],
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: Wrap(
                        children: [
                          IconButton(
                            tooltip: _text('moveUp'),
                            onPressed: index == 0
                                ? null
                                : () => _moveQuestion(index, index - 1),
                            icon: const Icon(Icons.arrow_upward),
                          ),
                          IconButton(
                            tooltip: _text('moveDown'),
                            onPressed: index == _fields.length - 1
                                ? null
                                : () => _moveQuestion(index, index + 1),
                            icon: const Icon(Icons.arrow_downward),
                          ),
                          IconButton(
                            tooltip: CommonStrings.delete,
                            onPressed: () => setState(() {
                              _fields.removeAt(index);
                              _expandedQuestion = null;
                            }),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _quantityLabel(BuildContext context, int value) {
    final category = Intl.plural(
      value,
      locale: context.locale.toLanguageTag(),
      one: 'one',
      few: 'few',
      many: 'many',
      other: 'other',
    );
    return 'ProductBuyerFields.limitUnits.$category'.tr(
      namedArgs: {'count': '$value'},
    );
  }

  Widget _quantitySection(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 288),
        child: DropdownButtonFormField<int>(
          initialValue: _purchaseLimit,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _text('limitPerAttendee'),
            border: const OutlineInputBorder(),
          ),
          items: [
            for (var value = 1; value <= 20; value++)
              DropdownMenuItem(
                value: value,
                child: Text(_quantityLabel(context, value)),
              ),
          ],
          onChanged: (value) {
            if (value != null) setState(() => _purchaseLimit = value);
          },
        ),
      ),
      if (_purchaseLimit > 1 && _fields.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            _text('quantityAnswersHint'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
    ],
  );

  Widget _addQuestionMenu() => MenuAnchor(
    builder: (context, controller, _) => OutlinedButton.icon(
      onPressed: _fields.length >= ProductBuyerField.maxFields
          ? null
          : () => controller.isOpen ? controller.close() : controller.open(),
      icon: const Icon(Icons.add),
      label: Text(_text('addQuestion')),
    ),
    menuChildren: [
      for (final type in ProductBuyerFieldType.values)
        MenuItemButton(
          onPressed:
              type == ProductBuyerFieldType.text &&
                  _fields.any((field) => field.type == type)
              ? null
              : () => _add(type),
          child: Text(_typeLabel(type)),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final productTitle = widget.product.title?.trim() ?? '';
    return StandardDialog(
      maxWidth: 680,
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_text('title')),
          if (productTitle.isNotEmpty)
            Text(
              productTitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: Scrollbar(
              controller: _scrollController,
              thumbVisibility: true,
              child: SingleChildScrollView(
                controller: _scrollController,
                padding: const EdgeInsetsDirectional.fromSTEB(0, 12, 8, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_quantityAllowed) ...[
                      _quantitySection(context),
                      const SizedBox(height: 12),
                      const Divider(),
                      const SizedBox(height: 12),
                    ],
                    Text(
                      _text('questions'),
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    for (var index = 0; index < _fields.length; index++)
                      _question(index),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: _addQuestionMenu(),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const Divider(height: 16),
          AppDialogActions(
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).maybePop(),
                child: Text(CommonStrings.cancel),
              ),
              FilledButton(onPressed: _save, child: Text(CommonStrings.save)),
            ],
          ),
        ],
      ),
    );
  }
}
