import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'cancellation_api.dart';
import 'cancellation_dialog.dart';

/// Existing callers retain the legacy confirmation when a booking has no
/// published policy. Configured bookings use the shared financial preview.
class CancellationFlow {
  CancellationFlow() : api = CancellationApi(Supabase.instance.client);

  final CancellationApi api;

  Future<CancellationData> load(int order) => api.context(order);

  Future<bool> open(
    BuildContext context,
    int order,
    CancellationData settings, {
    List<int>? tickets,
    String? label,
  }) => CancellationDialog.open(
    context,
    api: api,
    order: order,
    capabilities: settings,
    ticketIds: tickets,
    orderLabel: label,
  );
}
