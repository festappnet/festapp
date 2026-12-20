import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';

import '../../forms/views/waitlist_offers_dialog.dart';
import '../../forms/waitlist_commands.dart';
import '../../forms/waitlist_strings.dart';
import '../models/order_admin_detail.dart';
import '../models/order_model.dart';
import '../models/ticket_model.dart';

typedef _Place = ({int form, int ticket, bool cancelled});

Iterable<_Place> _orderPlaces(
  OrderModel order,
  Iterable<TicketModel> tickets,
) sync* {
  final form = order.formId;
  if (form == null || order.form?.definition.waitlistEnabled == false) return;
  for (final ticket in tickets) {
    final id = ticket.id;
    if (id == null || ticket.state == OrderModel.waitlistedState) continue;
    yield (
      form: form,
      ticket: id,
      cancelled: _isCancelled(order, ticket.state),
    );
  }
}

bool _isCancelled(OrderModel order, String? ticketState) =>
    order.state == OrderModel.stornoState ||
    ticketState == OrderModel.stornoState;

/// Tracks the occupied places touched by an organizer's cancellation.
class CancellationWaitlist {
  CancellationWaitlist._(Iterable<_Place> places)
    : _occupied = {
        for (final place in places)
          if (!place.cancelled) (place.form, place.ticket),
      };

  factory CancellationWaitlist.orders(Iterable<OrderModel> orders) =>
      CancellationWaitlist._(_placesInOrders(orders));

  factory CancellationWaitlist.tickets(Iterable<TicketModel> tickets) =>
      CancellationWaitlist._(_placesInTickets(tickets));

  factory CancellationWaitlist.detail(
    OrderAdminDetail? detail, {
    List<int>? ticketIds,
  }) => CancellationWaitlist._(
    _placesInDetail(
      detail,
    ).where((place) => ticketIds == null || ticketIds.contains(place.ticket)),
  );

  final Set<(int, int)> _occupied;
  bool get hasCandidates => _occupied.isNotEmpty;

  static Iterable<_Place> _placesInOrders(Iterable<OrderModel> orders) =>
      orders.expand((order) => _orderPlaces(order, order.relatedTickets ?? []));

  static Iterable<_Place> _placesInTickets(Iterable<TicketModel> tickets) =>
      tickets.expand((ticket) {
        final order = ticket.relatedOrder;
        return order == null ? const <_Place>[] : _orderPlaces(order, [ticket]);
      });

  static Iterable<_Place> _placesInDetail(OrderAdminDetail? detail) sync* {
    final order = detail?.model;
    final form = order?.formId;
    if (detail == null || order == null || form == null) return;
    for (final ticket in detail.tickets) {
      final id = ticket['id'];
      final state = ticket['state'] as String?;
      if (id is! int || state == OrderModel.waitlistedState) continue;
      yield (form: form, ticket: id, cancelled: _isCancelled(order, state));
    }
  }

  Future<bool> afterOrders(BuildContext context, Iterable<OrderModel> orders) =>
      _offer(context, _placesInOrders(orders));

  Future<bool> afterTickets(
    BuildContext context,
    Iterable<TicketModel> tickets,
  ) => _offer(context, _placesInTickets(tickets));

  Future<bool> afterDetail(BuildContext context, OrderAdminDetail? detail) =>
      _offer(context, _placesInDetail(detail));

  Future<bool> _offer(BuildContext context, Iterable<_Place> after) async {
    if (_occupied.isEmpty) return false;
    final released = <int, int>{};
    final counted = <(int, int)>{};
    for (final place in after) {
      final id = (place.form, place.ticket);
      if (place.cancelled && _occupied.contains(id) && counted.add(id)) {
        released.update(place.form, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    if (released.isEmpty || !context.mounted) return false;

    final commands = WaitlistCommands();
    var sent = false;
    for (final entry in released.entries) {
      if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) break;
      Map<String, dynamic> proposal;
      try {
        proposal = await commands.proposal(entry.key);
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(SnackBar(content: Text(WaitlistStrings.stale)));
        }
        continue;
      }
      if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) break;
      if (proposal['code'] != 200 ||
          proposal['capacity'] is! Map ||
          proposal['recipients'] is! List) {
        continue;
      }
      final capacity = FormCapacityModel.fromJson(
        Map<String, dynamic>.from(proposal['capacity'] as Map),
      );
      if (!capacity.enabled ||
          !capacity.canSendOffers ||
          capacity.waitingPeople == 0 ||
          capacity.offerablePlaces <= 0 ||
          !(proposal['recipients'] as List).any(
            (row) => (row['count'] as int) > 0,
          )) {
        continue;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => WaitlistOffersDialog.afterCancellation(
          formId: entry.key,
          releasedPlaces: entry.value,
          proposal: proposal,
        ),
      );
      if (confirmed == true) sent = true;
    }
    return sent;
  }
}
