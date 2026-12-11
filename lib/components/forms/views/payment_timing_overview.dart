import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/widgets/warning_panel.dart';

import '../../features/form_feature.dart';
import '../form_payment_timing.dart';
import '../form_strings.dart';
import '../payment_method_strings.dart';

class ImmediatePaymentReminderNotice extends StatelessWidget {
  const ImmediatePaymentReminderNotice({super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Semantics(
      liveRegion: true,
      child: WarningPanel(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.warning_amber_rounded,
              size: 20,
              color: Theme.of(context).brightness == Brightness.dark
                  ? Colors.amber.shade200
                  : Colors.brown.shade800,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(FormStrings.immediatePaymentReminder)),
          ],
        ),
      ),
    ),
  );
}

class PaymentTimingOverview extends StatefulWidget {
  const PaymentTimingOverview({
    super.key,
    required this.defaults,
    required this.validDefaults,
    required this.loadForms,
    required this.openForm,
  });

  final FormFeature defaults;
  final bool validDefaults;
  final Future<List<FormDefinition>> Function() loadForms;
  final ValueChanged<String> openForm;

  @override
  State<PaymentTimingOverview> createState() => _PaymentTimingOverviewState();
}

class _PaymentTimingOverviewState extends State<PaymentTimingOverview> {
  late Future<List<FormDefinition>> _forms = widget.loadForms();

  String _summary(FormPaymentTiming timing) {
    final deadline = timing.deadlineSeconds;
    final lead = timing.reminderSeconds;
    if (!timing.bankPayment) return FormStrings.noBankPaymentTiming;
    final deadlineText = deadline == null
        ? PaymentMethodStrings.text('deadlineNone')
        : timing.deadlineInherited
        ? FormStrings.inheritedPaymentDeadline(
            deadline / FormPaymentTiming.secondsPerDay,
          )
        : FormStrings.customPaymentDeadline(
            deadline / FormPaymentTiming.secondsPerDay,
          );
    final reminderText =
        !timing.remindersEnabled || deadline == null || lead == null
        ? FormStrings.reminderSummaryOff
        : FormStrings.paymentReminderTiming(
            lead / FormPaymentTiming.secondsPerDay,
            inherited: timing.reminderLeadInherited,
          );
    return '$deadlineText · $reminderText';
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<FormDefinition>>(
    future: _forms,
    builder: (context, snapshot) {
      final forms = snapshot.data;
      if (forms?.isEmpty == true) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            FormStrings.formsTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 4),
          if (snapshot.hasError)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => setState(() => _forms = widget.loadForms()),
                child: Text(FormStrings.retryPaymentTiming),
              ),
            )
          else if (forms == null)
            const LinearProgressIndicator()
          else
            for (final form in forms) _row(form),
          const SizedBox(height: 16),
          const Divider(height: 1),
          const SizedBox(height: 16),
        ],
      );
    },
  );

  Widget _row(FormDefinition form) {
    final timing = widget.validDefaults
        ? FormPaymentTiming.saved(form, widget.defaults)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(
            form.title?.trim().isNotEmpty == true ? form.title! : form.link!,
          ),
          subtitle: timing == null ? null : Text(_summary(timing)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => widget.openForm(form.link!),
        ),
        if (timing?.reminderIsImmediate == true)
          const ImmediatePaymentReminderNotice(),
      ],
    );
  }
}
