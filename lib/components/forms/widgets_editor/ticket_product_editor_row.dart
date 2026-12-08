import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/services/decimal_input.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/eshop/orders_strings.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/html/html_helper.dart';
import 'product_buyer_fields_editor.dart';
import 'product_buyer_fields_summary.dart';
import 'product_detail_editor_dialog.dart';
import 'ticket_editor_widgets.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'description_tooltip.dart';

class TicketProductEditorRow extends StatefulWidget {
  final ProductModel Function() readProduct;
  final ValueChanged<ProductModel> replaceProduct;
  ProductModel get product => readProduct();
  final VoidCallback onDelete;
  final VoidCallback? onChanged;
  final List<String> availableCurrencies;
  final bool canHide;
  final bool canDelete;

  const TicketProductEditorRow({
    super.key,
    required this.readProduct,
    required this.replaceProduct,
    required this.onDelete,
    this.onChanged,
    required this.availableCurrencies,
    this.canHide = true,
    this.canDelete = true,
  });

  @override
  _TicketProductEditorRowState createState() => _TicketProductEditorRowState();
}

class _TicketProductEditorRowState extends State<TicketProductEditorRow> {
  static final _priceInputPattern = RegExp(r'^[0-9]*([.,][0-9]*)?$');

  void _refresh(VoidCallback change) {
    setState(change);
    widget.onChanged?.call();
  }

  late TextEditingController _titleController;
  late TextEditingController _priceController;
  late TextEditingController _depositController;
  late TextEditingController _metaSurchargeController;
  late TextEditingController _surchargeCurrencyController;
  late String selectedCurrency;
  String? _depositError;

  bool get _isVirtualMode => FeatureService.isDepositVirtualMode();

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.product.title ?? "");
    _priceController =
        TextEditingController(text: (widget.product.price ?? 0).toString());
    _depositController = TextEditingController(
        text: widget.product.depositAmount?.toString() ?? "");
    _metaSurchargeController = TextEditingController(
        text: widget.product.metaSurchargeAmount?.toString() ?? "");
    _surchargeCurrencyController =
        TextEditingController(text: widget.product.metaSurchargeCurrency ?? "");
    _titleController.addListener(() {
      widget.replaceProduct(
          widget.product.copyWith(title: _titleController.text));
      widget.onChanged?.call();
    });
    _priceController.addListener(() {
      final newPrice = DecimalInput.tryParse(_priceController.text);
      if (newPrice != null) {
        widget.replaceProduct(widget.product.copyWith(price: newPrice));
      }
      _validateDeposit();
    });
    _depositController.addListener(_validateDeposit);
    _metaSurchargeController.addListener(_onMetaSurchargeChanged);
    _surchargeCurrencyController.addListener(_onSurchargeCurrencyChanged);
    // Initialize the selected currency from the product model or default to the first available.
    selectedCurrency = widget.product.currencyCode ??
        (widget.availableCurrencies.isNotEmpty
            ? widget.availableCurrencies.first
            : '');
    widget.replaceProduct(
        widget.product.copyWith(currencyCode: selectedCurrency));
  }

  void _validateDeposit() {
    final depositText = _depositController.text.replaceAll(RegExp(r'\s+'), '');
    final deposit =
        depositText.isNotEmpty ? double.tryParse(depositText) : null;
    final price = DecimalInput.tryParse(_priceController.text) ?? 0;

    _refresh(() {
      if (deposit != null && deposit > 0 && deposit >= price) {
        _depositError = "< ${CommonStrings.price}";
      } else {
        _depositError = null;
      }
      // Keep the entered value on the model — backend validates on save and surfaces
      // a server-side error toast if the value is still invalid at submit time.
      final amount = (deposit != null && deposit > 0) ? deposit : null;
      if (widget.product.depositAmount != amount) {
        widget.replaceProduct(widget.product.withDepositAmount(amount));
      }
    });
  }

  void _onMetaSurchargeChanged() {
    final t = _metaSurchargeController.text.replaceAll(RegExp(r'\s+'), '');
    final parsed = t.isEmpty ? null : double.tryParse(t);
    // Allow negative amounts (slevy / discounts); only null/0 clears the field.
    widget.replaceProduct(widget.product.withMetaSurchargeAmount(
        (parsed != null && parsed != 0) ? parsed : null));
    widget.onChanged?.call();
  }

  void _onSurchargeCurrencyChanged() {
    final raw = _surchargeCurrencyController.text.trim().toUpperCase();
    final t = raw.length > 3 ? raw.substring(0, 3) : raw;
    widget.replaceProduct(
        widget.product.withMetaSurchargeCurrency(t.isEmpty ? null : t));
    widget.onChanged?.call();
  }

  @override
  void dispose() {
    _titleController.dispose();
    _priceController.dispose();
    _depositController.dispose();
    _metaSurchargeController.dispose();
    _surchargeCurrencyController.dispose();
    super.dispose();
  }

  // Builds a select box for the given currency value + onSelected callback.
  Widget _buildCurrencyBox(String value, ValueChanged<String> onSelected) {
    if (widget.availableCurrencies.length > 1) {
      return InkWell(
        onTap: () async {
          final result = await showDialog<String>(
            context: context,
            builder: (context) {
              return AppSimpleDialog(
                title: Text(CommonStrings.currency),
                children: widget.availableCurrencies.map((currency) {
                  return SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, currency),
                    child: Text(currency, style: const TextStyle(fontSize: 14)),
                  );
                }).toList(),
              );
            },
          );
          if (result != null) onSelected(result);
        },
        child: Container(
          decoration: BoxDecoration(
            border: Border.all(color: Colors.grey),
            borderRadius: BorderRadius.circular(4.0),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 2.0),
          child: Text(value, style: const TextStyle(fontSize: 14)),
        ),
      );
    } else {
      return Text(value, style: const TextStyle(fontSize: 14));
    }
  }

  Widget buildCurrencySelectBox() => _buildCurrencyBox(selectedCurrency, (v) {
        _refresh(() {
          selectedCurrency = v;
          widget.replaceProduct(
              widget.product.copyWith(currencyCode: selectedCurrency));
        });
      });

  /// Free-text ISO currency input for the meta surcharge.
  /// Unlike the product price currency, this isn't tied to bank-configured
  /// currencies — surcharge is informational only, so any 3-letter code is valid.
  Widget buildSurchargeCurrencyField() {
    return SizedBox(
      width: 64,
      child: TextField(
        controller: _surchargeCurrencyController,
        maxLength: 3,
        textCapitalization: TextCapitalization.characters,
        textAlign: TextAlign.center,
        decoration: const InputDecoration(
          hintText: 'EUR',
          counterText: '',
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 8.0, vertical: 6.0),
          border: OutlineInputBorder(),
        ),
        style: const TextStyle(fontSize: 14),
      ),
    );
  }

  Future<void> _editBuyerFields() async {
    final saved = await ProductBuyerFieldsEditor.show(context, widget.product);
    if (!mounted || saved == null) return;
    _refresh(() {
      widget.replaceProduct(widget.product.copyWith(
        buyerFields: saved.buyerFields,
        maxPerParticipant: saved.maxPerParticipant,
      ));
    });
  }

  @override
  Widget build(BuildContext context) {
    final hasDeposit = FeatureService.isFeatureEnabled(
      FeatureConstants.deposit,
    );
    final orderedCount = TicketEditorWidgets.formatOrderedCount(
      widget.product.orderedCount,
      widget.product.maximum,
    );
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _titleController,
          decoration: InputDecoration(
            labelText: CommonStrings.title,
            floatingLabelBehavior: FloatingLabelBehavior.always,
            border: const UnderlineInputBorder(),
            suffixIcon:
                !HtmlHelper.isHtmlEmptyOrNull(widget.product.description)
                    ? DescriptionTooltip(
                        description: widget.product.description!,
                        child: const Icon(Icons.description, size: 20),
                      )
                    : null,
          ),
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.stacked_bar_chart, size: 16),
            const SizedBox(width: 4),
            Flexible(
              child: SelectableText(
                '${OrdersStrings.gridOrdered}: $orderedCount',
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ProductBuyerFieldsSummary(product: widget.product),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: _editBuyerFields,
            icon: const Icon(Icons.edit_outlined, size: 16),
            label: Text('ProductBuyerFields.title'.tr()),
          ),
        ),
      ],
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Column(
          children: [
            Text(
              FormStrings.show,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Switch(
              value: !(widget.product.isHidden ?? false),
              onChanged: !widget.canHide ? null : (value) {
                _refresh(() => widget
                    .replaceProduct(widget.product.copyWith(isHidden: !value)));
              },
            ),
          ],
        ),
        PopupMenuButton<String>(
          onSelected: (value) {
            if (value == 'additional_settings') {
              final coordinator = HtmlEditingScope.maybeOf(context);
              showDialog(
                context: context,
                builder: (context) => ProductDetailEditorDialog(
                  readProduct: widget.readProduct,
                  replaceProduct: widget.replaceProduct,
                  coordinator: coordinator,
                ),
              ).then((_) {
                if (mounted) _refresh(() {});
              });
            }
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'additional_settings',
              child: Text(FormStrings.additionalSettings),
            ),
          ],
          icon: const Icon(Icons.more_vert),
        ),
        IconButton(
          tooltip: widget.canDelete && widget.product.canDelete
              ? CommonStrings.delete
              : FormStrings.deletionReason(widget.canDelete
                  ? widget.product.deleteBlockedReason : 'primary_product'),
          icon: const Icon(Icons.delete),
          onPressed: widget.canDelete && widget.product.canDelete ? widget.onDelete : null,
        ),
      ],
    );
    Widget amountField(
      TextEditingController controller,
      String label,
      Widget currency, {
      bool signed = false,
      String? error,
      List<TextInputFormatter>? inputFormatters,
    }) =>
        Padding(
          padding: EdgeInsets.zero,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  inputFormatters: inputFormatters,
                  keyboardType: TextInputType.numberWithOptions(
                    decimal: true,
                    signed: signed,
                  ),
                  decoration: InputDecoration(
                    labelText: label,
                    floatingLabelBehavior: FloatingLabelBehavior.always,
                    border: const UnderlineInputBorder(),
                    errorText: error,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              currency,
            ],
          ),
        );
    final price = amountField(
      _priceController,
      CommonStrings.price,
      buildCurrencySelectBox(),
      inputFormatters: [
        TextInputFormatter.withFunction(
          (oldValue, newValue) =>
              _priceInputPattern.hasMatch(newValue.text) ? newValue : oldValue,
        ),
      ],
    );
    final extra = !hasDeposit
        ? null
        : _isVirtualMode
            ? amountField(
                _metaSurchargeController,
                OrdersStrings.gridSurcharge,
                buildSurchargeCurrencyField(),
                signed: true,
              )
            : amountField(
                _depositController,
                OrdersStrings.gridDeposit,
                Text(selectedCurrency),
                error: _depositError,
              );

    return Opacity(
      opacity: (widget.product.isHidden ?? false) ? .5 : 1,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 480 ||
              MediaQuery.textScalerOf(context).scale(1) > 1.4;
          if (hasDeposit && constraints.maxWidth >= 720 && !compact) {
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: title),
              const SizedBox(width: 12),
              SizedBox(width: 152, child: price),
              const SizedBox(width: 12),
              SizedBox(width: 152, child: extra!),
              const SizedBox(width: 12),
              actions,
            ]);
          }
          if (!hasDeposit && !compact) {
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: title),
              const SizedBox(width: 16),
              SizedBox(width: 160, child: price),
              const SizedBox(width: 16),
              actions,
            ]);
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (compact) ...[
                title,
                const SizedBox(height: 8),
                Align(alignment: Alignment.centerRight, child: actions),
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: title),
                    const SizedBox(width: 16),
                    actions,
                  ],
                ),
              const SizedBox(height: 8),
              if (compact || extra == null) ...[
                price,
                if (extra != null) ...[const SizedBox(height: 8), extra],
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: price),
                    const SizedBox(width: 16),
                    Expanded(child: extra),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}
