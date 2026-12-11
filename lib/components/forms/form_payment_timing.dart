import 'package:festapp_core/forms.dart';
import 'package:festapp_core/payments.dart';

import '../features/form_feature.dart';

class FormPaymentTiming {
  static const secondsPerDay = 86400;
  static const defaultDeadline = 7 * secondsPerDay;

  final int? deadlineSeconds;
  final int? reminderSeconds;
  final bool deadlineInherited;
  final bool reminderLeadInherited;
  final bool bankPayment;
  final bool remindersEnabled;

  const FormPaymentTiming({
    required this.deadlineSeconds,
    required this.reminderSeconds,
    required this.deadlineInherited,
    required this.reminderLeadInherited,
    required this.bankPayment,
    required this.remindersEnabled,
  });

  factory FormPaymentTiming.resolve({
    required FormFeature occasion,
    required String deadlineMode,
    required int? deadlineOverride,
    required bool bankPayment,
    required bool? reminderEnabledOverride,
    required int? reminderLeadOverride,
    bool validReminderLead = true,
  }) {
    final inheritsDeadline = deadlineMode == 'inherit';
    final noDeadline =
        deadlineMode == 'none' ||
        (inheritsDeadline && occasion.paymentDeadlineMode == 'none');
    return FormPaymentTiming(
      deadlineSeconds: noDeadline
          ? null
          : inheritsDeadline
          ? occasion.deadlineDurationSeconds ?? defaultDeadline
          : deadlineOverride,
      reminderSeconds: validReminderLead
          ? reminderLeadOverride ??
                occasion.reminderIntervalSeconds ??
                secondsPerDay
          : null,
      deadlineInherited: inheritsDeadline,
      reminderLeadInherited: reminderLeadOverride == null,
      bankPayment: bankPayment,
      remindersEnabled:
          occasion.isEnabled &&
          (reminderEnabledOverride ?? occasion.reminderIsEnabled ?? true),
    );
  }

  factory FormPaymentTiming.saved(FormDefinition form, FormFeature occasion) {
    final data = form.data;
    final payments = FormPaymentConfiguration.fromJson(
      data?['payments'] as Map?,
    );
    return FormPaymentTiming.resolve(
      occasion: occasion,
      deadlineMode: deadlineModeOf(form),
      deadlineOverride: form.deadlineDurationSeconds,
      bankPayment: payments.bankEnabled && !payments.cashEnabled,
      reminderEnabledOverride:
          data?[FormDefinition.metaIsReminderEnabled] as bool?,
      reminderLeadOverride:
          (data?[FormDefinition.metaReminderIntervalSeconds] as num?)?.toInt(),
    );
  }

  static String deadlineModeOf(FormDefinition form) =>
      (form.data?['payment_deadline'] as Map?)?['mode'] as String? ??
      (form.deadlineDurationSeconds == null ? 'inherit' : 'custom');

  bool get reminderIsImmediate {
    final deadline = deadlineSeconds;
    final lead = reminderSeconds;
    return bankPayment &&
        remindersEnabled &&
        deadline != null &&
        deadline >= 0 &&
        lead != null &&
        lead >= deadline;
  }
}
