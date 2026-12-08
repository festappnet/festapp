import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/eshop.dart';
import 'package:material_ui/material_ui.dart';

class ProductBuyerFieldsSummary extends StatelessWidget {
  const ProductBuyerFieldsSummary({super.key, required this.product});

  final ProductModel product;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondaryColor = theme.colorScheme.onSurfaceVariant;
    final quantityAllowed = product.allowsQuantity ??
        product.productTypeString != ProductModel.spotType;
    final limit = quantityAllowed ? product.maxPerParticipant ?? 1 : 1;
    final fields = product.buyerFields ?? const <ProductBuyerField>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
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
      ],
    );
  }
}
