import 'cancellation/cancellation_flow.dart';
import 'cancellation/cancellation_waitlist.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'ticket_cancellation_updates.dart';

import 'package:fstapp/components/ticket_layout/ticket_layout_strings.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';

import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:fstapp/components/eshop/order_grid_filters.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/occasion_settings/occasion_feature_navigation.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:fstapp/components/eshop/models/ticket_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/eshop/db_tickets.dart';
import 'package:fstapp/components/eshop/ticket_commands.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/components/eshop/ticket_code_helper.dart';
import 'package:fstapp/services/platform_helper.dart'; // Import PlatformHelper

import 'eshop_columns.dart';
import 'orders_strings.dart';

class TicketsTab extends StatefulWidget {
  const TicketsTab({super.key});

  @override
  State<TicketsTab> createState() => _TicketsTabState();
}

class _TicketsTabState extends State<TicketsTab> {
  SingleDataGridController<TicketModel>? _controller;
  String? occasionLink;
  bool _isLoading = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newOccasionLink = context.routeData.inheritedPathParams.getString(
      AppRouter.linkFormatted,
    );
    // Initialize only once when the link is available
    if (occasionLink == null) {
      occasionLink = newOccasionLink;
      _initializeController();
    }
  }

  Future<void> _initializeController() async {
    if (occasionLink == null) {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
      return;
    }

    final List<String> columnIdentifiers = [
      EshopColumnIds.TICKET_ID,
      EshopColumnIds.ORDER_SEQUENCE,
      EshopColumnIds.ORDER_SYMBOL,
      EshopColumnIds.ORDER_DATA,
      EshopColumnIds.TICKET_SYMBOL,
      if (FeatureService.isTicketPregenerationEnabled()) ...[
        EshopColumnIds.TICKET_ORIGIN,
        EshopColumnIds.TICKET_BATCH,
        EshopColumnIds.TICKET_SALE_STATE,
      ],
      EshopColumnIds.TICKET_CREATED_AT,
      EshopColumnIds.TICKET_STATE,
      if (PlatformHelper.isWeb &&
          FeatureService.isFeatureEnabled(FeatureConstants.ticket))
        EshopColumnIds.TICKET_DOWNLOAD,
      if (FeatureService.isFeatureEnabled(FeatureConstants.ticket))
        EshopColumnIds.TICKET_CONFIRM,
      EshopColumnIds.TICKET_TOTAL_PRICE,
      if (FeatureService.isFeatureEnabled(FeatureConstants.blueprint))
        EshopColumnIds.TICKET_SPOT,
      EshopColumnIds.TICKET_PRODUCTS_EXTENDED,
      EshopColumnIds.TICKET_PRODUCTS_EDIT,
      if (FeatureService.isFeatureEnabled(FeatureConstants.ticket))
        EshopColumnIds.TICKET_LAST_CHANGE,
      EshopColumnIds.TICKET_NOTE,
      EshopColumnIds.TICKET_NOTE_HIDDEN,
    ];

    final newController = SingleDataGridController<TicketModel>(
      context: context,
      additionalFilterEnabled: true,
      additionalRowPredicate: OrderGridFilters.ticketIsNonCancelled,
      headerFilterBuilder: (context, controller) =>
          OrderGridFilters.filterButton(
            context,
            controller,
            label: OrderItemStrings.validTickets,
          ),
      loadData: () => DbTickets.getAllTickets(occasionLink!),
      fromPlutoJson: TicketModel.fromPlutoJson,
      firstColumnType: DataGridFirstColumn.check,
      idColumn: EshopColumnIds.TICKET_ID,
      actionsExtended: DataGridActionsController(
        areAllActionsEnabled: RightsService.canUpdateOrders,
        isAddActionPossible: () => false,
      ),
      headerChildren: [
        DataGridAction(
          name: OrderItemStrings.cancelAction,
          requiresSelection: true,
          action: (SingleDataGridController singleDataGrid, [_]) =>
              _stornoTickets(singleDataGrid),
          isEnabled: () =>
              RightsService.canUpdateOrders() &&
              (_controller?.visibleCheckedRows.every(
                    OrderGridFilters.ticketIsNonCancelled,
                  ) ??
                  false),
        ),
        if (FeatureService.isFeatureEnabled(FeatureConstants.ticket))
          DataGridAction(
            name: OrderItemStrings.scanActionText,
            afterRowCount: true,
            requiresSelection: false,
            action: (SingleDataGridController singleDataGrid, [_]) =>
                _scanTickets(singleDataGrid),
            isEnabled: RightsService.canUpdateOrders,
          ),
        if (FeatureService.isFeatureEnabled(FeatureConstants.ticket) &&
            RightsService.hasCapability(
              AuthorizationCapabilities.navigationOccasionSettings,
            ))
          DataGridAction(
            name: TicketLayoutStrings.settings,
            afterRowCount: true,
            requiresSelection: false,
            isEnabled: () => RightsService.hasCapability(
              AuthorizationCapabilities.navigationOccasionSettings,
            ),
            action: (_, [_]) =>
                openOccasionFeatureSettings(context, FeatureConstants.ticket),
          ),
      ],
      columns: EshopColumns.generateColumns(
        context,
        columnIdentifiers,
        data: {
          EshopColumnIds.TICKET_PRODUCTS_EXTENDED:
              EshopColumns.productCategories,
          EshopColumnIds.TICKET_PRODUCTS_EDIT: refreshData,
          EshopColumnIds.TICKET_CONFIRM: refreshData,
          EshopColumnIds.TICKET_DOWNLOAD: null,
        },
      ),
      exportOptions: ExportOptions(fileName: "$occasionLink-tickets"),
    );

    if (mounted) {
      setState(() {
        _controller = newController;
        _isLoading = false;
      });
    }
  }

  Future<void> refreshData() async {
    await _controller?.reloadData();
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    // If loading is finished but the controller is still null,
    // it means initialization failed or there was no data context.
    if (_controller == null) {
      return Center(child: Text(OrdersStrings.noDataToDisplay));
    }

    return SingleTableDataGrid<TicketModel>(_controller!);
  }

  Future<void> _scanTickets(SingleDataGridController singleDataGrid) async {
    await TicketCodeHelper.showScanTicketCode(
      context,
      OrderItemStrings.scanActionText,
      occasionLink!,
    );
    refreshData();
  }

  bool _reviewingCancellation = false;

  Future<void> _stornoTickets(SingleDataGridController singleDataGrid) async {
    if (_reviewingCancellation) return;
    final selected = _getCheckedTickets(singleDataGrid);
    if (selected.isEmpty) return;
    final grid = _controller;
    if (grid == null || !identical(singleDataGrid, grid)) return;
    final waitlist = CancellationWaitlist.tickets(
      grid.visibleCheckedRows
          .map((row) => row.cells[EshopColumnIds.TICKET_MODEL_REFERENCE]?.value)
          .whereType<TicketModel>(),
    );
    _reviewingCancellation = true;
    try {
      final changed = await _reviewSelectedTickets(grid, selected);
      if (!changed || !mounted || !identical(_controller, grid)) return;
      await refreshData();
      if (!mounted || !identical(_controller, grid)) return;
      if (await waitlist.afterTickets(
            context,
            grid.rows
                .map((row) => row.cells[EshopColumnIds.TICKET_MODEL_REFERENCE]?.value)
                .whereType<TicketModel>(),
          ) &&
          mounted && identical(_controller, grid)) {
        await refreshData();
      }
    } finally {
      _reviewingCancellation = false;
    }
  }

  Future<bool> _reviewSelectedTickets(
    SingleDataGridController<TicketModel> singleDataGrid,
    List<TicketModel> selectedTickets,
  ) async {
    final flow = CancellationFlow();
    final byOrder = <int, List<TicketModel>>{};
    for (final ticket in selectedTickets) {
      final order = ticket.relatedOrder?.id;
      if (order != null) (byOrder[order] ??= []).add(ticket);
    }
    if (byOrder.length == 1 && byOrder.values.single.length == selectedTickets.length) {
      final order = byOrder.entries.single;
      final ids = order.value.map((ticket) => ticket.id!).toList();
      final changed = await ExceptionHandler.guard(
        context,
        futureFunction: () => flow.reviewOrder(
          context,
          order.key,
          label: order.value.first.relatedOrder?.orderSymbol,
          tickets: ids,
          items: _ticketReviewItems(order.value),
          canContinue: () {
            if (!mounted) return false;
            final current = _getCheckedTickets(singleDataGrid)
                .map((ticket) => ticket.id).toSet();
            return current.containsAll(ids);
          },
          cancelWithoutPolicy: () async {
            final outcome = await DbTickets.stornoTickets(ids);
            if (mounted) await showTicketCancellationUpdates(context, outcome);
            return true;
          },
        ),
      );
      return changed == true;
    }
    final settings = await ExceptionHandler.guard(context, futureFunction: () async {
      final entries = await Future.wait(byOrder.keys.map((id) async => MapEntry(id, await flow.load(id))));
      return Map.fromEntries(entries);
    });
    if (!mounted || settings == null) return false;
    final processed = <int>{};
    var changed = false;
    for (final entry in byOrder.entries) {
      final policy = settings[entry.key]!;
      if (policy['configured'] != true) continue;
      final ids = entry.value.map((ticket) => ticket.id!).toList();
      processed.addAll(ids);
      if (await flow.open(context, entry.key, policy, tickets: ids, label: entry.value.first.relatedOrder?.orderSymbol)) changed = true;
      if (!mounted) return changed;
    }
    selectedTickets = selectedTickets.where((ticket) => !processed.contains(ticket.id)).toList();
    if (selectedTickets.isEmpty) return changed;

    final confirm = await flow.reviewWithoutPolicy(
      context,
      fullOrder: false,
      items: _ticketReviewItems(selectedTickets),
    );

    if (confirm && mounted) {
      final checkedIds = _getCheckedTickets(singleDataGrid)
          .map((ticket) => ticket.id)
          .toSet();
      final confirmedIds = selectedTickets
          .where((ticket) => checkedIds.contains(ticket.id))
          .map((ticket) => ticket.id!)
          .toList();
      if (confirmedIds.isEmpty) return changed;
      TicketCancellationOutcome? outcome;
      final success = await DialogHelper.showProgressDialogAsync(
        context,
        OrdersStrings.processing,
        1,
        futures: [
          () async {
            outcome = await DbTickets.stornoTickets(confirmedIds);
          },
        ],
      );
      if (success && mounted && outcome != null) {
        await showTicketCancellationUpdates(context, outcome!);
        changed = true;
      }
    }
    return changed;
  }

  List<Widget> _ticketReviewItems(List<TicketModel> tickets) => [
    for (final ticket in tickets)
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(ticket.ticketSymbol ?? '#${ticket.id}'),
        subtitle: ticket.relatedOrder?.orderSymbol == null
            ? null
            : Text(ticket.relatedOrder!.orderSymbol!),
      ),
  ];

  List<TicketModel> _getCheckedTickets(
    SingleDataGridController singleDataGrid,
  ) {
    return List<TicketModel>.from(
      singleDataGrid.visibleCheckedRows
          .where(OrderGridFilters.ticketIsNonCancelled)
          .map((row) => TicketModel.fromPlutoJson(row.toJson())),
    );
  }
}
