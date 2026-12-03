import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../_shared/common_strings.dart';
import '../../_shared/copy_button.dart';
import '../payment_operation_strings.dart';

class BankTransferInstructionsView extends StatelessWidget {
  const BankTransferInstructionsView({
    super.key,
    required this.instructions,
    required this.amount,
    this.heading,
  });

  final Map<String, dynamic> instructions;
  final String amount;
  final String? heading;

  @override
  Widget build(BuildContext context) {
    final payload = instructions['payload'];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (heading != null) Text(heading!),
        if (payload is String && payload.isNotEmpty)
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: ColoredBox(
                color: Colors.white,
                child: SizedBox.square(
                  dimension: 220,
                  child: QrImageView(data: payload),
                ),
              ),
            ),
          ),
        for (final key in [
          'sourceAccount',
          'recipientName',
          'recipientIban',
          'reference',
        ])
          if (instructions[key] != null)
            BankTransferFact(
              PaymentOperationStrings.text(key),
              instructions[key],
            ),
        BankTransferFact(CommonStrings.amount, amount),
      ],
    );
  }
}

class BankTransferFact extends StatelessWidget {
  const BankTransferFact(this.label, this.value, {super.key});

  final String label;
  final Object? value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(child: Text(label)),
        const SizedBox(width: 12),
        Flexible(child: SelectableText('$value')),
        CopyButton(value: '$value'),
      ],
    ),
  );
}
