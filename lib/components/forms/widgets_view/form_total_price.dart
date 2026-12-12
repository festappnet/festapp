import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/services/utilities_all.dart';

/// The displayed quote follows the same currency precision as the review.
/// Temporary card unavailability does not change configured price precision.
class FormTotalPrice extends StatelessWidget {
  const FormTotalPrice({
    super.key,
    required this.amount,
    this.currencyCode,
    this.payments,
    this.discounted = false,
    this.fractional = false,
    this.style,
  });
  final double amount;
  final bool discounted;
  final bool fractional;
  final String? currencyCode;
  final Map<String, dynamic>? payments;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final formattedPrice = Utilities.formatPrice(
      context,
      amount,
      currencyCode: currencyCode,
      decimalDigits:
          (fractional || discounted || FormPaymentOptions.fromJson(payments).cardConfigured)
          ? null
          : 0,
    );
    return Text(formattedPrice, style: style);
  }
}
