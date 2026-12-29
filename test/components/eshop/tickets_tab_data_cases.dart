import 'dart:convert';
import 'dart:io';

import 'package:fstapp/components/blueprint/blueprint_object_model.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trina_grid/trina_grid.dart';
import 'package:fstapp/components/eshop/eshop_columns.dart';
import 'package:fstapp/components/eshop/order_grid_filters.dart';
import 'package:fstapp/components/eshop/db_orders.dart';
import 'package:fstapp/components/eshop/db_tickets.dart';
import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/eshop/models/ticket_model.dart';

import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  TicketModel ticket(int id, String state, {String? symbol}) => TicketModel(
        id: id,
        state: state,
        ticketSymbol: symbol,
        createdAt: DateTime.utc(2026, 10, 13, 10, id % 60),
        relatedProducts: [],
      );
  test(
      'ticket tab loads regular plus waiting and withdrawn tickets without product snapshots',
      () {
    final regular = ticket(1, 'paid', symbol: 'VALID1');
    final waiting = ticket(8836, 'waitlisted');
    final withdrawn = ticket(8837, 'storno');
    final orders = [
      OrderModel(id: 1, orderSymbol: 'REGULAR', relatedTickets: [
        regular
      ], data: {
        'tickets': [
          {
            'id': 1,
            'ticket_symbol': 'VALID1',
            'products': [
              {'price': 100}
            ]
          },
        ]
      }),
      OrderModel(
          id: 2,
          orderSymbol: 'WAITING',
          relatedTickets: [waiting],
          data: {'email': 'waiting@example.invalid'}),
      OrderModel(
          id: 3,
          orderSymbol: '9W6L1I6R4V',
          relatedTickets: [withdrawn],
          data: {'email': 'withdrawn@example.invalid'}),
    ];
    final rows = DbTickets.ticketsFromOrdersBundle(
        ReservationsBundle(orders: orders, forms: []));
    expect(rows.map((row) => row.id).toSet(), {1, 8836, 8837});
    expect(regular.totalPrice, 100);
    expect(waiting.totalPrice, isNull);
    expect(withdrawn.totalPrice, isNull);
    expect(withdrawn.ticketSymbol, isNull);
    expect(withdrawn.state, 'storno');
    final gridRows = rows
        .map((ticket) => TrinaRow(cells: {
              EshopColumnIds.TICKET_ID: TrinaCell(value: ticket.id),
              EshopColumnIds.TICKET_STATE: TrinaCell(value: ticket.state),
            }))
        .toList();
    expect(gridRows, hasLength(3),
        reason: 'All filter keeps every canonical ticket row');
    expect(
        gridRows
            .where(OrderGridFilters.ticketIsNonCancelled)
            .map((row) => row.cells[EshopColumnIds.TICKET_ID]!.value),
        [1]);
    expect(canDownloadTicket(waiting.state), isFalse);
    expect(canToggleTicketUsage(withdrawn.state), isFalse);
    expect(canDownloadTicket(regular.state), isTrue);
  });

  test('large ticket batch links sold prices and standing by ticket ID', () {
    final tickets = [for (var id = 1; id <= 1500; id++) ticket(id, 'paid')];
    final order = OrderModel(relatedTickets: tickets, data: {
      'tickets': [
        for (final item in tickets.reversed)
          {
            'id': item.id,
            'products': [
              {'price': item.id, 'is_standing': item.id!.isEven},
              {'price': 0.5},
            ],
          },
      ],
    });
    final rows = DbTickets.ticketsFromOrdersBundle(
        ReservationsBundle(orders: [order], forms: []));
    expect(rows, hasLength(1500));
    expect(rows.every((row) => row.totalPrice == row.id! + 0.5), isTrue);
    expect(rows.every((row) => row.isStanding == row.id!.isEven), isTrue);
  });

  testWidgets('ticket grid distinguishes standing, seated and unassigned places',
      (tester) async {
    final standing = ticket(10, 'paid');
    final seated = ticket(11, 'paid')
      ..relatedSpot = BlueprintObjectModel(title: 'Stůl 3I');
    final unassigned = ticket(12, 'paid');
    final rows = DbTickets.ticketsFromOrdersBundle(ReservationsBundle(
      orders: [
        OrderModel(
          relatedTickets: [standing, seated, unassigned],
          data: {
            'tickets': [
              {
                'id': 10,
                'products': [
                  {'title': 'Balkon', 'is_standing': true},
                ],
              },
              {
                'id': 11,
                'products': [
                  {'is_standing': false},
                ],
              },
              {
                'id': 12,
                'products': [
                  {'title': 'Stání'},
                ],
              },
            ],
          },
        ),
      ],
      forms: [],
    ));

    final catalog =
        jsonDecode(File('assets/translations/cs.json').readAsStringSync());
    await WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: catalog,
    ).pumpWidget(
      tester,
      MaterialApp(
        home: Builder(builder: (context) {
          final placesByTicket = {
            for (final row in rows)
              row.id: row
                  .toTrinaRow(context)
                  .cells[EshopColumnIds.TICKET_SPOT]!
                  .value,
          };
          expect(placesByTicket, {
            10: 'Místo na stání',
            11: 'Stůl 3I',
            12: '',
          });
          return const SizedBox();
        }),
      ),
    );
  });

  test('numeric ticket IDs isolate prices when symbols are null', () {
    final first = ticket(10, 'paid');
    final second = ticket(11, 'paid');
    final rows = DbTickets.ticketsFromOrdersBundle(ReservationsBundle(orders: [
      OrderModel(id: 1, orderSymbol: 'GROUP', relatedTickets: [
        first,
        second
      ], data: {
        'tickets': [
          {
            'id': 10,
            'ticket_symbol': null,
            'products': [
              {'price': 100}
            ]
          },
          {
            'id': 11,
            'ticket_symbol': null,
            'products': [
              {'price': 200}
            ]
          },
        ]
      }),
    ], forms: []));
    expect(rows, hasLength(2));
    expect(first.totalPrice, 100);
    expect(second.totalPrice, 200);
  });

  test('empty product snapshot preserves an explicitly zero-priced ticket', () {
    final free = ticket(12, 'paid', symbol: 'FREE');
    final rows = DbTickets.ticketsFromOrdersBundle(ReservationsBundle(orders: [
      OrderModel(id: 1, orderSymbol: 'FREEORDER', relatedTickets: [
        free
      ], data: {
        'tickets': [
          {'id': 12, 'ticket_symbol': 'FREE', 'products': []},
        ]
      }),
    ], forms: []));
    expect(rows.single.totalPrice, 0);
  });
}
