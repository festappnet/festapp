import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import '../../eshop/db_orders.dart';
import '../../eshop/payment_operation_strings.dart';
import '../../eshop/views/bank_transfer_instructions_view.dart';
import '../supabase_bank_accounts.dart';

class TicketResalePayoutsDialog extends StatefulWidget {
  const TicketResalePayoutsDialog({
    super.key,
    required this.accountId,
    required this.bank,
  });

  final int accountId;
  final SupabaseBankAccounts bank;

  static String text(String key) => 'TicketResalePayout.$key'.tr();
  static String get title => text('title');

  @override
  State<TicketResalePayoutsDialog> createState() =>
      _TicketResalePayoutsDialogState();
}

class _TicketResalePayoutsDialogState extends State<TicketResalePayoutsDialog> {
  late Future<List<List<Map<String, dynamic>>>> _entries;

  @override
  void initState() {
    super.initState();
    _entries = _load();
  }

  Future<List<List<Map<String, dynamic>>>> _load() => Future.wait([
    widget.bank.getTicketResalePayouts(widget.accountId),
    widget.bank.getTicketResaleFinanceReviews(widget.accountId),
  ]);

  void _refresh() {
    final entries = _load();
    setState(() {
      _entries = entries;
    });
  }

  void _showInstructions(String transferId) {
    Future<Map<String, dynamic>>? instructions;
    showDialog<void>(
      context: context,
      builder: (context) => AppAlertDialog(
        title: Text(TicketResalePayoutsDialog.title),
        scrollable: true,
        content: FutureBuilder(
          future: instructions ??= widget.bank
              .getTicketResalePayoutInstructions(widget.accountId, transferId),
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(
                child: SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              );
            }
            if (snapshot.hasError) {
              final error = snapshot.error;
              final code = error is PaymentInstructionsException
                  ? error.code
                  : null;
              return Text(
                code == 'TICKET_RESALE_PAYOUT_UNAVAILABLE'
                    ? TicketResalePayoutsDialog.text('qrUnavailable')
                    : PaymentOperationStrings.bankQrError(code),
              );
            }
            final data = snapshot.requireData;
            return BankTransferInstructionsView(
              instructions: data,
              heading: PaymentOperationStrings.text('bankQrReady'),
              amount: _formattedAmount(context, data),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    constraints: BoxConstraints(
      maxWidth: 560,
      maxHeight: MediaQuery.sizeOf(context).height * .8,
    ),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: FutureBuilder(
        future: _entries,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState == ConnectionState.waiting;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppDialogHeader(
                title: Text(TicketResalePayoutsDialog.title),
                actions: [
                  IconButton(
                    tooltip: CommonStrings.refresh,
                    onPressed: loading ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              Flexible(child: _payouts(snapshot, loading)),
            ],
          );
        },
      ),
    ),
  );

  Widget _payouts(
    AsyncSnapshot<List<List<Map<String, dynamic>>>> snapshot,
    bool loading,
  ) {
    if (loading) return const LinearProgressIndicator();
    if (snapshot.hasError) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(CommonStrings.unexpectedError),
          TextButton(onPressed: _refresh, child: Text(CommonStrings.retry)),
        ],
      );
    }
    final [payouts, reviews] = snapshot.requireData;
    if (payouts.isEmpty && reviews.isEmpty) {
      return Text(TicketResalePayoutsDialog.text('empty'));
    }
    return ListView.separated(
      shrinkWrap: true,
      itemCount: payouts.length + reviews.length,
      separatorBuilder: (_, _) => const Divider(),
      itemBuilder: (_, index) => index < payouts.length
          ? _Payout(payouts[index], onQr: _showInstructions)
          : _Review(reviews[index - payouts.length]),
    );
  }
}

String _formattedAmount(BuildContext context, Map<String, dynamic> entry) {
  final amount = num.tryParse('${entry['amount']}');
  final currency = entry['currency'] as String?;
  if (amount == null || currency == null) return '${entry['amount']} $currency';
  return NumberFormat.simpleCurrency(
    locale: context.locale.toString(),
    name: currency,
  ).format(amount);
}

class _Payout extends StatelessWidget {
  const _Payout(this.entry, {required this.onQr});

  final ValueChanged<String> onQr;

  final Map<String, dynamic> entry;

  @override
  Widget build(BuildContext context) {
    final text = TicketResalePayoutsDialog.text;
    final amount = _formattedAmount(context, entry);
    final copyAmount = '${entry['amount']} ${entry['currency']}';
    final reference = entry['reference'] as String;
    final name = entry['recipientName'] as String;
    final iban = entry['recipientIban'] as String;
    final status = switch (entry['status']) {
      'settled' => 'settled',
      'review' => 'review',
      _ => 'pending',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text(status), style: Theme.of(context).textTheme.titleMedium),
        SelectableText('${text('amount')}: $amount'),
        SelectableText('${text('recipient')}: $name\n$iban'),
        SelectableText('${text('reference')}: $reference'),
        if (entry['status'] == 'pending')
          TextButton.icon(
            onPressed: () => onQr(entry['transferId'] as String),
            icon: const Icon(Icons.qr_code),
            label: Text(PaymentOperationStrings.text('prepareBank')),
          ),
        if (status != 'settled')
          TextButton.icon(
            onPressed: () => Clipboard.setData(
              ClipboardData(text: '$name\n$iban\n$copyAmount\n$reference'),
            ),
            icon: const Icon(Icons.copy),
            label: Text(CommonStrings.copy),
          ),
      ],
    );
  }
}

class _Review extends StatelessWidget {
  const _Review(this.entry);

  final Map<String, dynamic> entry;

  @override
  Widget build(BuildContext context) {
    final text = TicketResalePayoutsDialog.text;
    final amount = _formattedAmount(context, entry);
    final reference = entry['reference'] ?? entry['paymentIntentId'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text('review'), style: Theme.of(context).textTheme.titleMedium),
        SelectableText('${text('amount')}: $amount'),
        if (reference != null)
          SelectableText('${text('reference')}: $reference'),
      ],
    );
  }
}
