import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';
import 'package:material_ui/material_ui.dart';

class ProductBuyerFieldsSummary extends StatelessWidget {
  const ProductBuyerFieldsSummary({
    super.key,
    required this.product,
    this.onEdit,
  });

  final ProductModel product;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondaryColor = theme.colorScheme.onSurfaceVariant;
    final quantityAllowed = product.allowsQuantity ??
        product.productTypeString != ProductModel.spotType;
    final limit = quantityAllowed ? product.maxPerParticipant ?? 1 : 1;
    final fields = product.buyerFields ?? const <ProductBuyerField>[];
    if (limit == 1 && fields.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (onEdit != null) const SizedBox(height: 8),
        if (limit != 1)
          Text(
            "${'ProductBuyerFields.purchaseLimit'.tr()}: $limit",
            style: theme.textTheme.bodySmall?.copyWith(color: secondaryColor),
          ),
        for (final field in fields)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    text: field.label,
                    children: [
                      if (field.required)
                        TextSpan(
                          text: " · ${'ProductBuyerFields.required'.tr()}",
                          style: TextStyle(color: secondaryColor),
                        ),
                    ],
                  ),
                  style: theme.textTheme.bodyMedium,
                ),
                if (field.options.isNotEmpty)
                  Text(
                    field.options.map((option) => option.label).join(', '),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: secondaryColor,
                    ),
                  ),
              ],
            ),
          ),
        if (onEdit != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: onEdit,
              icon: const Icon(Icons.edit_outlined, size: 16),
              label: Text('ProductBuyerFields.title'.tr()),
            ),
          ),
      ],
    );
  }
}
