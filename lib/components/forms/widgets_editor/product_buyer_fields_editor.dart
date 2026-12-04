import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/widgets/standard_dialog.dart';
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
}

class _ProductBuyerFieldsEditorState extends State<ProductBuyerFieldsEditor> {
  final _form = GlobalKey<FormState>();
  final _controllers = <TextEditingController>[];
  late final List<_FieldDraft> _fields;
  late bool _allowMultiple;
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
    final quantity = widget.product.maxPerParticipant ?? 1;
    _allowMultiple = quantity > 1;
    _purchaseLimit = _allowMultiple ? quantity : 2;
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
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _add(ProductBuyerFieldType type) {
    setState(
      () => _fields.add(
        _FieldDraft(const Uuid().v4(), type, _controller(), false, [
          if (type != ProductBuyerFieldType.text)
            _ChoiceDraft(const Uuid().v4(), _controller()),
        ]),
      ),
    );
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    Navigator.of(context).pop(
      widget.product.copyWith(
        maxPerParticipant: _quantityAllowed && _allowMultiple ? _purchaseLimit : 1,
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

  Widget _label(TextEditingController controller, String label) =>
      TextFormField(
        controller: controller,
        decoration: InputDecoration(labelText: label),
        validator: (value) {
          final length = (value ?? '').trim().runes.length;
          return length > 0 && length <= ProductBuyerField.maxLabelLength
              ? null
              : _text('invalid');
        },
      );

  Widget _field(int index) {
    final field = _fields[index];
    return Card(
      key: ValueKey(field.id),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_text(switch (field.type) {
              ProductBuyerFieldType.text => 'noteType',
              ProductBuyerFieldType.select => 'singleChoiceType',
              ProductBuyerFieldType.selectMany => 'multipleChoiceType',
            })),
            Row(
              children: [
                Expanded(child: _label(field.label, _text('label'))),
                IconButton(
                  tooltip: _text('moveUp'),
                  onPressed: index == 0
                      ? null
                      : () => setState(() {
                          _fields.removeAt(index);
                          _fields.insert(index - 1, field);
                        }),
                  icon: const Icon(Icons.arrow_upward),
                ),
                IconButton(
                  tooltip: CommonStrings.delete,
                  onPressed: () => setState(() => _fields.removeAt(index)),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_text('required')),
              value: field.required,
              onChanged: (value) =>
                  setState(() => field.required = value == true),
            ),
            if (field.type != ProductBuyerFieldType.text) ...[
              for (final (index, option) in field.options.indexed)
                Row(
                  key: ValueKey(option.id),
                  children: [
                    Expanded(
                      child: _label(
                        option.label,
                        '${_text('option')} ${index + 1}',
                      ),
                    ),
                    IconButton(
                      tooltip: CommonStrings.delete,
                      onPressed: field.options.length == 1
                          ? null
                          : () => setState(() => field.options.remove(option)),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed:
                      field.options.length >= ProductBuyerField.maxOptions
                      ? null
                      : () => setState(
                          () => field.options.add(
                            _ChoiceDraft(const Uuid().v4(), _controller()),
                          ),
                        ),
                  icon: const Icon(Icons.add),
                  label: Text(_text('addOption')),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => StandardDialog(
    title: Text(_text('title')),
    content: SingleChildScrollView(
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_quantityAllowed)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_text('allowMultiple')),
                value: _allowMultiple,
                onChanged: (enabled) => setState(() => _allowMultiple = enabled),
              ),
            if (_quantityAllowed && _allowMultiple)
              DropdownButtonFormField<int>(
                initialValue: _purchaseLimit,
                decoration: InputDecoration(labelText: _text('purchaseLimit')),
                items: [
                  for (var value = 2; value <= 20; value++)
                    DropdownMenuItem(value: value, child: Text('$value')),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _purchaseLimit = value);
                },
              ),
            for (var index = 0; index < _fields.length; index++) _field(index),
            Wrap(
              children: [
                TextButton.icon(
                  icon: const Icon(Icons.add),
                  label: Text(_text('addNote')),
                  onPressed:
                      _fields.length >= ProductBuyerField.maxFields ||
                          _fields.any(
                            (field) => field.type == ProductBuyerFieldType.text,
                          )
                      ? null
                      : () => _add(ProductBuyerFieldType.text),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.add),
                  label: Text(_text('addChoice')),
                  onPressed: _fields.length >= ProductBuyerField.maxFields
                      ? null
                      : () => _add(ProductBuyerFieldType.select),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.add),
                  label: Text(_text('addMultipleChoice')),
                  onPressed: _fields.length >= ProductBuyerField.maxFields
                      ? null
                      : () => _add(ProductBuyerFieldType.selectMany),
                ),
              ],
            ),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton(
                onPressed: _save,
                child: Text(CommonStrings.save),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
