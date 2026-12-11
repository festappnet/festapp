import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/form_feature.dart';
import '../form_payment_timing.dart';
import '../form_strings.dart';
import '../payment_method_strings.dart';

class ImmediatePaymentReminderNotice extends StatelessWidget {
  const ImmediatePaymentReminderNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Semantics(
        liveRegion: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.tertiaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              FormStrings.immediatePaymentReminder,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colors.onTertiaryContainer),
            ),
          ),
        ),
      ),
    );
  }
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
      if (snapshot.hasError) {
        return TextButton(
          onPressed: () => setState(() => _forms = widget.loadForms()),
          child: Text(FormStrings.retryPaymentTiming),
        );
      }
      final forms = snapshot.data;
      if (forms == null) return const LinearProgressIndicator();
      if (forms.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          Text(
            FormStrings.formsTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          for (final form in forms)
            _row(form, FormPaymentTiming.saved(form, widget.defaults)),
        ],
      );
    },
  );

  Widget _row(FormDefinition form, FormPaymentTiming timing) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(
          form.title?.trim().isNotEmpty == true ? form.title! : form.link!,
        ),
        subtitle: Text(_summary(timing)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => widget.openForm(form.link!),
      ),
      if (timing.reminderIsImmediate) const ImmediatePaymentReminderNotice(),
    ],
  );
}
