import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'cancellation_api.dart';
import 'cancellation_dialog.dart';

/// The same cancellation review is available from order, ticket and seat views.
class CancellationFlow {
  CancellationFlow() : api = CancellationApi(Supabase.instance.client);

  final CancellationApi api;

  Future<CancellationData> load(int order) => api.context(order);

  Future<bool> reviewWithoutPolicy(
    BuildContext context, {
    required bool fullOrder,
    required List<Widget> items,
  }) => CancellationDialog.reviewWithoutPolicy(
    context,
    fullOrder: fullOrder,
    items: items,
  );

  Future<bool> reviewOrder(
    BuildContext context,
    int order, {
    required List<Widget> items,
    required Future<bool> Function() cancelWithoutPolicy,
    required bool Function() canContinue,
    List<int>? tickets,
    String? label,
  }) => CancellationDialog.reviewOrder(
    context,
    api: api,
    order: order,
    items: items,
    cancelWithoutPolicy: cancelWithoutPolicy,
    canContinue: canContinue,
    ticketIds: tickets,
    orderLabel: label,
  );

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
