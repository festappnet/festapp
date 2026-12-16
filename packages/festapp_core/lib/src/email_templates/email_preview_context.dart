import 'package:festapp_core/formatting.dart';

import '../payments/configuration.dart';

/// Display-only inputs. These never create an order or enter template storage.
class EmailPreviewProduct {
  final String title, typeTitle, currency;
  final double price;
  const EmailPreviewProduct({
    required this.title,
    required this.typeTitle,
    required this.price,
    this.currency = 'CZK',
  });
}

/// Configured payment destination used only as a display example.
class EmailPreviewPaymentAccount {
  final String accountNumber, iban;
  final List<String> currencies;
  const EmailPreviewPaymentAccount({
    required this.accountNumber,
    required this.iban,
    required this.currencies,
  });
}

class EmailPreviewContext {
  final String? occasionTitle, deadline, communicationTone, paymentMethod;
  final EmailPreviewPaymentAccount? paymentAccount;
  final bool? ticketsEnabled;
  final bool? blueprintEnabled;
  final bool cancellationAvailable, inlinePaymentQr;
  bool get singleApplication =>
      ticketsEnabled == false && blueprintEnabled != true;
  final List<EmailPreviewProduct> products;
  const EmailPreviewContext({
    this.occasionTitle,
    this.communicationTone,
    this.deadline,
    this.ticketsEnabled,
    this.blueprintEnabled,
    this.cancellationAvailable = false,
    this.inlinePaymentQr = true,
    this.paymentMethod,
    this.paymentAccount,
    this.products = const [],
  });

  static String? samplePaymentMethod(FormPaymentConfiguration payments) {
    if (payments.cashEnabled) return 'cash';
    if (payments.bankEnabled) return 'bank';
    return payments.connections.keys.firstOrNull;
  }

  EmailPreviewContext withPaymentAccount(EmailPreviewPaymentAccount? account) =>
      EmailPreviewContext(
        occasionTitle: occasionTitle,
        communicationTone: communicationTone,
        deadline: deadline,
        ticketsEnabled: ticketsEnabled,
        blueprintEnabled: blueprintEnabled,
        cancellationAvailable: cancellationAvailable,
        inlinePaymentQr: inlinePaymentQr,
        paymentMethod: paymentMethod,
        products: products,
        paymentAccount: account ?? paymentAccount,
      );

  Map<String, String> bindings({required bool zero, String locale = 'cs'}) {
    final paymentBindings = {
      if (paymentAccount != null)
        'preview_account_number': paymentAccount!.accountNumber,
      if (paymentAccount != null) 'preview_iban': paymentAccount!.iban,
    };
    if (products.isEmpty)
      return {
        ...paymentBindings,
        if (occasionTitle != null) 'preview_occasion': occasionTitle!,
        if (deadline != null) 'preview_deadline': deadline!,
      };
    final first = products.first;
    final second = !singleApplication && products.length > 1
        ? products[1]
        : first;
    final total = zero
        ? 0.0
        : first.price + (singleApplication ? 0 : second.price);
    // Explicitly fictional deposit/history examples, never payment computation.
    final deposit = (total * .375 * 100).roundToDouble() / 100;
    final historyPriceStep =
        second.currency == 'CZK' && second.price >= 100 ? 50 : 1;
    final previousSecond = zero
        ? 0.0
        : (second.price * (5 / 7) / historyPriceStep).roundToDouble() *
              historyPriceStep;
    String money(double value) => formatDisplayCurrency(
      value,
      simple: true,
      locale: 'cs_CZ',
      name: first.currency,
      decimalDigits: value == value.roundToDouble() ? 0 : 2,
    );
    return {
      ...paymentBindings,
      if (occasionTitle != null) 'preview_occasion': occasionTitle!,
      if (deadline != null) 'preview_deadline': deadline!,
      'preview_product_0_title': first.title,
      'preview_product_0_type': first.typeTitle,
      'preview_product_1_title': second.title,
      'preview_product_1_type': second.typeTitle,
      'preview_price_0': money(zero ? 0 : first.price),
      'preview_price_1': money(zero ? 0 : second.price),
      'preview_total': money(total),
      'preview_settlement_total':
          '${formatDisplayNumber(total, locale: locale)} ${first.currency}',
      'preview_total_number': total.toString(),
      'preview_deposit_number': deposit.toString(),
      'preview_deposit': money(deposit),
      'preview_remaining': money(total - deposit),
      'preview_previous_price': money(previousSecond),
      'preview_reference_total': money(
        zero ? 0 : (singleApplication ? 0 : first.price) + previousSecond,
      ),
      'preview_zero': money(0),
      'preview_zero_explanation': '0 ${first.currency}',
      'preview_currency': first.currency,
    };
  }
}
