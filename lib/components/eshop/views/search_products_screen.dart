import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/widgets_view/product_buyer_inputs.dart';
import 'package:fstapp/widgets/standard_dialog.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/eshop/db_eshop.dart';
import 'package:fstapp/components/eshop/orders_strings.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/components/_shared/common_strings.dart';

// Custom categories can have a null type. Their scoped catalog ID distinguishes
// them from legacy picker responses that omitted classification entirely.
bool isTicketAddon(ProductModel product) =>
    product.id != null &&
    (product.productTypeId != null || product.productTypeString != null) &&
    product.productTypeString != ProductModel.spotType;

typedef TicketProductAddition = ({
  ProductModel product,
  int quantity,
  Map<String, Object> answers,
});

class SearchProductsScreen extends StatefulWidget {
  final int ticketId;
  final List<ProductModel> alreadySelected;
  final Set<int> pendingProductIds;
  final Future<List<ProductModel>?> Function(int)? loadProducts;
  const SearchProductsScreen({
    super.key,
    required this.ticketId,
    required this.alreadySelected,
    this.loadProducts,
    this.pendingProductIds = const {},
  });

  @override
  _SearchProductsScreenState createState() => _SearchProductsScreenState();
}

class _SearchProductsScreenState extends State<SearchProductsScreen> {
  List<ProductModel> _all = [], _filt = [];
  final Set<int> _sel = {};
  bool _loading = true;
  bool _confirming = false;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final list =
        await (widget.loadProducts ?? DbEshop.getProductsForTicketAllAvailable)(
          widget.ticketId,
        ) ??
        [];
    if (!mounted) return;
    _all = list
        .where(
          (p) =>
              isTicketAddon(p) &&
              !widget.pendingProductIds.contains(p.id) &&
              _remaining(p) > 0,
        )
        .toList();
    _filt = _all;
    setState(() => _loading = false);
  }

  void _search(String q) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      final normalizedQuery = Utilities.removeDiacritics(q.toLowerCase());
      setState(() {
        _filt = _all.where((p) {
          final normalizedTitle = Utilities.removeDiacritics(
            p.title?.toLowerCase() ?? "",
          );
          final normalizedType = Utilities.removeDiacritics(
            p.productTypeTitleString?.toLowerCase() ?? "",
          );
          final inPrice =
              p.price?.toString().contains(normalizedQuery) ?? false; // Price conversion is tricky for diacritics, keeping original logic here.

          return normalizedTitle.contains(normalizedQuery) ||
              normalizedType.contains(normalizedQuery) ||
              inPrice;
        }).toList();
      });
    });
  }

  void _toggle(int id) {
    setState(() {
      if (_sel.contains(id)) {
        _sel.remove(id);
      } else {
        _sel.add(id);
      }
    });
  }

  int _remaining(ProductModel product) =>
      (product.maxPerParticipant ?? 1) -
      widget.alreadySelected.where((item) => item.id == product.id).length;

  List<ProductBuyerField> _fields(ProductModel product) =>
      product.buyerFields ?? const [];

  String _scope(ProductModel product) => 'addon:${product.id}';

  Future<void> _confirm() async {
    final picked = _all.where((p) => _sel.contains(p.id)).toList();
    if (picked.isEmpty || _confirming) return;
    if (!picked.any((p) => _remaining(p) > 1 || _fields(p).isNotEmpty)) {
      Navigator.of(context).pop(<TicketProductAddition>[
        for (final product in picked)
          (product: product, quantity: 1, answers: {}),
      ]);
      return;
    }

    setState(() => _confirming = true);
    final form = GlobalKey<FormBuilderState>();
    final additions = await showDialog<List<TicketProductAddition>>(
      context: context,
      builder: (context) => StandardDialog(
        title: Text(CommonStrings.products),
        content: SingleChildScrollView(
          child: FormBuilder(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final product in picked) ...[
                  Text(product.title ?? ''),
                  ProductBuyerInputs(
                    scope: _scope(product),
                    fields: _fields(product),
                    quantityLimit: _remaining(product),
                  ),
                  const SizedBox(height: 12),
                ],
                FilledButton(
                  onPressed: () {
                    if (form.currentState?.validate() != true) return;
                    Navigator.of(context).pop(<TicketProductAddition>[
                      for (final product in picked)
                        (
                          product: product,
                          quantity: ProductBuyerInputs.readQuantity(
                            form.currentState,
                            _scope(product),
                          ),
                          answers: ProductBuyerInputs.readAnswers(
                            form.currentState,
                            _scope(product),
                            _fields(product),
                          ),
                        ),
                    ]);
                  },
                  child: Text(CommonStrings.confirm),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (additions != null) Navigator.of(context).pop(additions);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(CommonStrings.products),
        actions: [
          TextButton(
            onPressed: _sel.isEmpty || _confirming ? null : _confirm,
            child: Text(
              CommonStrings.confirm,
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              decoration: InputDecoration(
                labelText: CommonStrings.search,
                hintText: OrdersStrings.searchProductsHint,
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onChanged: _search,
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _filt.isEmpty
                ? Center(child: Text(OrdersStrings.noProductsFound))
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _filt.length,
                    separatorBuilder: (_, __) => const Divider(height: 0),
                    itemBuilder: (_, i) {
                      final p = _filt[i];
                      return CheckboxListTile(
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _sel.contains(p.id),
                        onChanged: (_) => _toggle(p.id!),
                        title: Text(p.title ?? ""),
                        subtitle: Text(p.productTypeTitleString ?? ""),
                        secondary: Text(
                          Utilities.formatPrice(
                            context,
                            p.price ?? 0,
                            decimalDigits: 2,
                          ),
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
