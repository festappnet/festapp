import '../cancellation/cancellation_flow.dart';
import '../cancellation/cancellation_waitlist.dart';
import 'buyer_email_dialog.dart';
import '../../bank_accounts/views/bank_email_order_hint.dart';
import '../order_blueprint_cache.dart';

import 'package:flutter/services.dart';

import 'order_detail_split_pane.dart';
import '../order_detail_strings.dart';

import 'package:fstapp/components/navigation/retained_draft_guard.dart';

import 'dart:convert';

import '../order_detail_controller.dart';
import 'order_detail_view.dart';

import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';
import 'package:fstapp/components/forms/views/reservation_page.dart';
import 'package:fstapp/components/notification_center/notification_detail_target.dart';
import 'package:fstapp/components/navigation/route_visibility.dart';

import 'package:trina_grid/trina_grid.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';

import 'order_delete_dialog.dart';

import 'package:fstapp/components/bank_accounts/db_bank_accounts.dart';
import 'package:fstapp/services/app_logger.dart';

import 'order_state_column_width.dart';

import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action_confirmation.dart';


import '../../forms/waitlist_strings.dart';
import '../../forms/views/waitlist_offers_dialog.dart';

import 'package:fstapp/components/eshop/order_grid_filters.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/features/form_feature.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/eshop/models/tb_eshop.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/eshop/db_orders.dart';
import 'package:fstapp/components/eshop/db_tickets.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;

import '../eshop_columns.dart';
import '../orders_strings.dart';

// The class has been renamed from OrdersTab to OrdersContent
class OrdersContent extends StatefulWidget {
  const OrdersContent({super.key});

  @override
  _OrdersContentState createState() => _OrdersContentState();
}

bool canSaveOrderGridChanges({
  required bool canWriteOrders,
  required bool canDeleteOrders,
}) => canWriteOrders || canDeleteOrders;

/// Waiting registrations remain available for offers when the Active filter hides them.
List<OrderModel> waitingOrdersForOffers(
  SingleDataGridController grid,
  List<FormBundle> forms,
) => grid.rows
    .map(OrderGridFilters.order)
    .whereType<OrderModel>()
    .where(
      (order) =>
          order.isWaitlisted &&
          order.allows('offer') &&
          (order.waitlistSummary?.counts['waiting'] ?? 0) > 0 &&
          forms.any(
            (form) =>
                form.definition.id == order.formId &&
                form.definition.waitlistEnabled &&
                form.definition.capacity?.canSendOffers == true &&
                form.definition.capacity!.offerablePlaces > 0,
          ),
    )
    .toList();

List<OrderModel> checkedWaitingOrdersForOffers(
  SingleDataGridController grid,
  List<FormBundle> forms,
) {
  final eligible = waitingOrdersForOffers(grid, forms);
  final checked = grid.visibleCheckedRows.map(OrderGridFilters.order).toSet();
  return eligible.where(checked.contains).toList();
}

int availableWaitlistOffers(
  List<FormBundle> forms,
  Iterable<OrderModel> orders,
) {
  var total = 0;
  for (final form in forms) {
    final capacity = form.definition.capacity;
    if (!form.definition.waitlistEnabled || capacity?.canSendOffers != true) {
      continue;
    }
    final waiting = orders
        .where(
          (order) =>
              order.formId == form.definition.id &&
              order.isWaitlisted &&
              order.allows('offer'),
        )
        .fold<int>(
          0,
          (sum, order) => sum + (order.waitlistSummary?.counts['waiting'] ?? 0),
        );
    final available = capacity!.offerablePlaces;
    total += waiting < available ? waiting : available;
  }
  return total;
}

Widget waitlistOffersToolbarButton(
  BuildContext context,
  SingleDataGridController<OrderModel> grid, {
  required List<FormBundle> forms,
  required Future<void> Function() onRefresh,
  Widget Function(FormBundle, List<OrderModel>, Set<int>)? offerDialogBuilder,
}) {
  final count = availableWaitlistOffers(
    forms,
    grid.rows.map(OrderGridFilters.order).whereType<OrderModel>(),
  );
  if (!RightsService.canUpdateOrders() || count == 0) {
    return const SizedBox.shrink();
  }
  final action = createWaitlistOffersAction(
    context,
    forms: () => forms,
    controller: () => grid,
    onRefresh: onRefresh,
    offerDialogBuilder: offerDialogBuilder,
  );
  return Padding(
    padding: const EdgeInsetsDirectional.only(start: 8),
    child: ElevatedButton(
      onPressed: action.isEnabled!() ? () => action.action!(grid, null) : null,
      child: Text('${WaitlistStrings.send} ($count)'),
    ),
  );
}

/// The grid and widget tests use the same selection and canonical offer orchestration.
DataGridAction createWaitlistOffersAction(
  BuildContext context, {
  required List<FormBundle> Function() forms,
  required SingleDataGridController<OrderModel>? Function() controller,
  required Future<void> Function() onRefresh,
  Widget Function(FormBundle, List<OrderModel>, Set<int>)? offerDialogBuilder,
}) => DataGridAction(
  name: WaitlistStrings.send,
  requiresSelection: false,
  isEnabled: () {
    final grid = controller();
    return RightsService.canUpdateOrders() &&
        grid != null &&
        grid.isGridLoaded &&
        !grid.hasUnsavedChanges &&
        availableWaitlistOffers(
              forms(),
              waitingOrdersForOffers(grid, forms()),
            ) >
            0;
  },
  action: (SingleDataGridController grid, [_]) async {
    if (!RightsService.canUpdateOrders() || grid.hasUnsavedChanges) return;
    final checked = checkedWaitingOrdersForOffers(grid, forms());
    final selected = checked.isNotEmpty
        ? checked
        : waitingOrdersForOffers(grid, forms());
    if (selected.isEmpty) return;
    final eligible = forms()
        .where(
          (form) =>
              form.definition.waitlistEnabled &&
              form.definition.capacity?.canSendOffers == true &&
              selected.any((order) => order.formId == form.definition.id),
        )
        .toList();
    final chosen = eligible.length == 1
        ? eligible.first
        : await showDialog<FormBundle>(
            context: context,
            builder: (context) => AppSimpleDialog(
              title: Text(WaitlistStrings.settings),
              children: [
                for (final form in eligible)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, form),
                    child: Text(
                      form.definition.title ?? form.definition.link ?? '',
                    ),
                  ),
              ],
            ),
          );
    if (chosen == null || !context.mounted) return;
    final recipients = selected
        .where((order) => order.formId == chosen.definition.id)
        .toList();
    final selectedIds = recipients.map((order) => order.id!).toSet();
    await showDialog(
      context: context,
      builder: (_) =>
          offerDialogBuilder?.call(chosen, recipients, selectedIds) ??
          WaitlistOffersDialog(
            form: chosen,
            orders: recipients,
            selectedOrderIds: selectedIds,
          ),
    );
    await onRefresh();
  },
);

// The state class has been renamed accordingly
class _OrdersContentState extends State<OrdersContent> {
  String? occasionLink;
  SingleDataGridController<OrderModel>? controller;
  int? unitId;
  bool loadFailed = false;
  int _formCount = 0;
  int? _openedOrder;
  int? _occasionId;
  OrderDetailController? _detail;
  OrderDetailController? _deletedDetail;
  final _blueprints = OrderBlueprintCache();
  bool _syncingDetail = false;
  int? _focusedDetailOrder;
  String _lastTab = 'overview';
  bool _escapeClosing = false;
  KeyEventResult _handleDetailEscape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        !mounted ||
        _detail == null ||
        _escapeClosing ||
        !isVisibleRouteInstance(context))
      return KeyEventResult.ignored;
    if (!_detailRouteUncovered()) return KeyEventResult.ignored;
    _escapeClosing = true;
    _closeDetailFromEscape();
    return KeyEventResult.handled;
  }

  bool _detailRouteUncovered() {
    // Check every enclosing Navigator, not only the tab's nested route.
    // A root dialog can cover the page while its inner route stays current.
    var uncovered = ModalRoute.of(context)?.isCurrent != false;
    context.visitAncestorElements((element) {
      if (ModalRoute.of(element)?.isCurrent == false) uncovered = false;
      return uncovered;
    });
    return uncovered;
  }

  KeyEventResult _escapeOutsideDetail(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    // Like EditorDialogDismissal: outside controls must not swallow Escape
    // before the active panel sees it. Children retain their local shortcuts.
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused?.findAncestorWidgetOfExactType<OrderDetailView>() != null) {
      return KeyEventResult.ignored;
    }
    final grid = controller;
    if (grid?.isGridLoaded == true &&
        grid!.stateManager.gridFocusNode.hasFocus &&
        grid.stateManager.isEditing) {
      return KeyEventResult.ignored;
    }
    return _handleDetailEscape(event);
  }

  Future<void> _closeDetailFromEscape() async {
    try {
      await _navigateDetail(null);
    } finally {
      _escapeClosing = false;
    }
  }

  Future<bool> _allowDetailLeave() async {
    if (identical(_detail, _deletedDetail)) return true;
    if (_detail?.busy == true) return false;
    if (_detail?.dirty != true) return true;
    final discard =
        await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AppAlertDialog(
            title: Text(OrderDetailStrings.text('unsaved_changes')),
            content: Text(OrderDetailStrings.text('discard_contact_note')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(OrderDetailStrings.text('continue_editing')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(OrderDetailStrings.text('discard_changes')),
              ),
            ],
          ),
        ) ==
        true;
    if (discard) _detail?.discardDraft();
    return discard;
  }

  Future<void> _navigateDetail(
    int? id, {
    String? tab,
    int? ticket,
    String? message,
    bool replace = false,
  }) async {
    if (id != _openedOrder && !await _allowDetailLeave()) return;
    if (!mounted) return;
    if (id != null && tab != null) _lastTab = tab;
    final root = context.router.root;
    final uri = root.urlState.uri;
    final selectedTab = tab ?? (_detail != null ? _lastTab : 'overview');
    final query = Map<String, String>.from(uri.queryParameters)
      ..remove('orderId')
      ..remove('orderTab')
      ..remove('orderTicketId')
      ..remove('orderMessageId');
    if (id != null) {
      query['orderId'] = '$id';
      if (selectedTab != 'overview') query['orderTab'] = selectedTab;
      if (ticket != null) query['orderTicketId'] = '$ticket';
      if (message != null) query['orderMessageId'] = message;
    }
    if (replace) root.markUrlStateForReplace();
    await root.navigate(
      rootRouteForPath(root, uri.replace(queryParameters: query).toString()),
    );
    if (mounted) _syncDetailTarget();
  }

  void _focusInitialDetailRow(int? id) {
    final grid = controller;
    if (id == null || id == _focusedDetailOrder || grid?.isGridLoaded != true)
      return;
    final manager = grid!.stateManager;
    if (manager.gridFocusNode.context
            ?.findAncestorWidgetOfExactType<Offstage>()
            ?.offstage ==
        true)
      return;
    final rows = manager.refRows.filterOrOriginalList;
    final index = rows.indexWhere(
      (row) => OrderGridFilters.order(row)?.id == id,
    );
    if (index < 0)
      return; // A deep link does not silently discard table filters.
    _focusedDetailOrder = id;
    manager.setKeepFocus(true);
    manager.setCurrentCell(
      rows[index].cells[EshopColumnIds.ORDER_SYMBOL],
      index,
    );
    manager.moveScrollByRow(TrinaMoveDirection.down, index);
  }

  Future<void> _syncDetailTarget() async {
    if (_occasionId == null || _syncingDetail || !mounted) return;
    final query = context.router.root.urlState.uri.queryParameters;
    final id = int.tryParse(query['orderId'] ?? '');
    _lastTab =
        query['orderTab'] ??
        (query['orderMessageId'] != null ? 'emails' : 'overview');
    if (id == _openedOrder) {
      controller?.activeDetailRowId.value = id;
      _focusInitialDetailRow(id);
      if (mounted) setState(() {});
      return;
    }
    _syncingDetail = true;
    if (!await _allowDetailLeave()) {
      _syncingDetail = false;
      if (mounted)
        await _navigateDetail(_openedOrder, tab: _lastTab, replace: true);
      return;
    }
    if (!mounted) {
      _syncingDetail = false;
      return;
    }
    final latest = int.tryParse(
      context.router.root.urlState.uri.queryParameters['orderId'] ?? '',
    );
    if (latest != id) {
      _syncingDetail = false;
      _detailRouteChanged();
      return;
    }
    final previous = _detail;
    final returnToOrder = id == null ? _openedOrder : null;
    _detail = id == null
        ? null
        : OrderDetailController(
            orderId: id,
            occasionId: _occasionId!,
            blueprints: _blueprints,
          );
    _deletedDetail = null;
    _openedOrder = id;
    _focusedDetailOrder = null;
    controller?.activeDetailRowId.value = id;
    _focusInitialDetailRow(id);
    previous?.dispose();
    _syncingDetail = false;
    if (mounted) setState(() {});
    if (returnToOrder != null) {
      // The mobile table becomes focusable again after its detail overlay closes.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _openedOrder == null)
          _focusInitialDetailRow(returnToOrder);
      });
    }
    await _detail?.load();
  }

  StackRouter? _detailRouter;
  bool _routeSyncScheduled = false;
  void _detailRouteChanged() {
    if (_routeSyncScheduled || !mounted) return;
    _routeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _routeSyncScheduled = false;
      if (mounted && isVisibleRouteInstance(context)) _syncDetailTarget();
    });
  }

  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_escapeOutsideDetail);
    FocusManager.instance.addLateKeyEventHandler(_handleDetailEscape);
    DbBankAccounts.current.connectionChanges.addListener(
      _bankConnectionChanged,
    );
  }

  Future<void> _bankConnectionChanged() async {
    final grid = controller;
    final id = DbBankAccounts.current.connectionChanges.value.accountId;
    if (!mounted ||
        grid == null ||
        !grid.rows.any(
          (row) =>
              OrderGridFilters.order(row)?.paymentInfoModel?.bankAccount == id,
        ))
      return;
    try {
      await grid.reloadIfClean(
        canApply: () => mounted && identical(grid, controller),
      );
    } catch (error) {
      AppLogger.error('Could not refresh bank-linked orders: $error');
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_escapeOutsideDetail);
    FocusManager.instance.removeLateKeyEventHandler(_handleDetailEscape);
    _detailRouter?.removeListener(_detailRouteChanged);
    DbBankAccounts.current.connectionChanges.removeListener(
      _bankConnectionChanged,
    );
    _detail?.dispose();
    _blueprints.clear();
    super.dispose();
  }

  String? _selectedNotificationGroup;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final root = context.router.root;
    if (_detailRouter != root) {
      _detailRouter?.removeListener(_detailRouteChanged);
      _detailRouter = root;
      root.addListener(_detailRouteChanged);
    }
    final newOccasionLink = context.routeData.inheritedPathParams.getString(
      AppRouter.linkFormatted,
    );
    // Initialize only once when the link is available
    if (occasionLink == null) {
      occasionLink = newOccasionLink;
      _initializeController();
    } else {
      final group = context.routeData.queryParams.optString(
        'notificationGroup',
      );
      if (group != null && group != _selectedNotificationGroup)
        _initializeController();
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncDetailTarget());
    }
  }

  Future<void> _initializeController() async {
    if (mounted) setState(() => loadFailed = false);
    try {
      await _loadController();
    } catch (error) {
      debugPrint('Could not load orders for occasion: $error');
      if (mounted) setState(() => loadFailed = true);
    }
  }

  Future<void> _loadController() async {
    if (occasionLink == null) return;

    final generation = ++_loadGeneration;
    final groupTarget = context.routeData.queryParams.optString(
      'notificationGroup',
    );
    final group = groupTarget == null
        ? null
        : jsonDecode(groupTarget) as Map<String, dynamic>;
    // Resolve notification selection in the existing orders request.
    final occasion = RightsService.currentOccasion();
    if (occasion?.id == null ||
        RightsService.currentOccasionId() != occasion!.id) {
      throw StateError('Order context unavailable');
    }
    var bundle = await DbOrders.getOrdersTabData(
      occasionLink: occasionLink!,
      notificationGroup: group,
    );
    unitId = RightsService.currentUnit()?.id ?? occasion.unit;
    if (_occasionId != occasion.id) _blueprints.clear();
    _occasionId = occasion.id;

    if (!mounted || generation != _loadGeneration) return;

    var forms = bundle.forms;
    _formCount = forms.length;
    bool waitlistEnabled() =>
        forms.any((form) => form.definition.waitlistEnabled);
    void updateWaitlistColumn(SingleDataGridController<OrderModel> grid) {
      final column = grid.columns.firstWhere(
        (column) => column.field == EshopColumnIds.ORDER_WAITLIST,
      );
      if (grid.isGridLoaded) {
        grid.stateManager.hideColumn(column, !waitlistEnabled());
      } else {
        column.hide = !waitlistEnabled();
      }
    }

    void fitStateColumn(
      SingleDataGridController<OrderModel> grid,
      List<OrderModel> orders,
    ) {
      final column = grid.columns.firstWhere(
        (column) => column.field == EshopColumnIds.ORDER_STATE,
      );
      final requiredWidth = orderStateColumnWidth(context, orders);
      column.minWidth = requiredWidth;
      if (column.width >= requiredWidth) return;
      if (grid.isGridLoaded) {
        grid.stateManager.resizeColumn(column, requiredWidth - column.width);
      } else {
        column.width = requiredWidth;
      }
    }

    // Check if any field across all forms is a non-ticket 'note' field.
    final hasOrderNoteField = forms.any(
      (form) => (form.definition.relatedFields).any(
        (field) =>
            field.type == FormMetadata.fieldTypeNote &&
            (field.isTicketField ?? false) == false,
      ),
    );

    var formFeat =
        FeatureService.getFeatureDetails(FeatureConstants.form) as FormFeature?;

    // Start with the base list of columns
    List<String> columnIdentifiers = [
      EshopColumnIds.ORDER_ID,
      EshopColumnIds.ORDER_SEQUENCE,
      EshopColumnIds.ORDER_SYMBOL,
      EshopColumnIds.ORDER_DATA,
      EshopColumnIds.ORDER_EMAIL,
      if (!FeatureService.isFeatureEnabled(FeatureConstants.ticket))
        EshopColumnIds.TICKET_PRODUCTS,
      EshopColumnIds.ORDER_CREATED_AT,
      EshopColumnIds.ORDER_STATE,
      EshopColumnIds.ORDER_WAITLIST,
      if (RightsService.canUpdateOrders() &&
          FeatureService.isFeatureEnabled(FeatureConstants.contract))
        EshopColumnIds.ORDER_CONTRACT_DOWNLOAD,
      EshopColumnIds.ORDER_PRICE,
      EshopColumnIds.PAYMENT_INFO_PAID,
      EshopColumnIds.PAYMENT_INFO_RETURNED,
      EshopColumnIds.PAYMENT_INFO_VARIABLE_SYMBOL,
      if (hasOrderNoteField) EshopColumnIds.ORDER_DATA_NOTE,
      EshopColumnIds.ORDER_NOTE_HIDDEN,
      if (formFeat?.isEnabled == true && (formFeat?.reminderIsEnabled ?? false))
        EshopColumnIds.PAYMENT_INFO_REMINDER_SENT,
      EshopColumnIds.PAYMENT_INFO_DEADLINE,
      if (FeatureService.isFeatureEnabled(FeatureConstants.deposit))
        EshopColumnIds.PAYMENT_INFO_DEPOSIT_DEADLINE,
      EshopColumnIds.ORDER_EMAIL_DELIVERY,
    ];

    // Conditionally add the form column if there are multiple forms
    if (forms.length > 1) {
      final symbolIndex = columnIdentifiers.indexOf(
        EshopColumnIds.ORDER_SYMBOL,
      );
      columnIdentifiers.insert(symbolIndex + 1, EshopColumnIds.ORDER_FORM);
    }

    // Create the controller with the final column list
    List<OrderModel>? firstLoadOrders = bundle.orders;

    final sendOffersAction = DataGridAction(
      name: WaitlistStrings.send,
      requiresSelection: false,
      action: (SingleDataGridController singleDataGrid, [_]) async {
        final eligible = forms
            .where((f) => f.definition.waitlistEnabled)
            .toList();
        final chosen = eligible.length == 1
            ? eligible.first
            : await showDialog<dynamic>(
                context: context,
                builder: (context) => AppSimpleDialog(
                  title: Text(WaitlistStrings.settings),
                  children: [
                    for (final f in eligible)
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, f),
                        child: Text(
                          f.definition.title ?? f.definition.link ?? '',
                        ),
                      ),
                  ],
                ),
              );
        if (chosen == null || !mounted) return;
        await showDialog(
          context: context,
          builder: (_) =>
              WaitlistOffersDialog(form: chosen, orders: bundle.orders),
        );
        await refreshData();
      },
      isEnabled: RightsService.canUpdateOrders,
    );

    final newController = SingleDataGridController<OrderModel>(
      onRowActivate: (order) => _navigateDetail(order.id),
      prepareDeletion: (context, orders) async {
        final delete = await prepareOrderDeletion(context, orders);
        if (delete == null) return null;
        return (order) async {
          await delete(order);
          await _closeDeletedDetail(order.id!);
        };
      },
      columnHelp: {
        EshopColumnIds.PAYMENT_INFO_RETURNED: OrdersStrings.gridReturnedHelp,
      },
      context: context,
      additionalFilterEnabled: true,
      additionalRowPredicate: OrderGridFilters.orderIsActive,
      headerFilterBuilder: (context, grid) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BuyerEmailAction(occasionId: occasion.id!),
          OrderGridFilters.filterButton(
            context,
            grid,
            label: WaitlistStrings.text('active'),
          ),
          waitlistOffersToolbarButton(
            context,
            grid,
            forms: forms,
            onRefresh: refreshData,
          ),
        ],
      ),
      loadData: () async {
        if (firstLoadOrders != null) {
          final orders = firstLoadOrders;
          firstLoadOrders =
              null; // Clear it so subsequent reloads fetch fresh data
          return orders!;
        }
        final newBundle = await DbOrders.getOrdersTabData(
          occasionLink: occasionLink!,
        );
        bundle = newBundle;
        forms = newBundle.forms;
        _formCount = forms.length;
        final actions = controller?.headerChildren;
        actions?.removeWhere((action) => identical(action, sendOffersAction));
        if (RightsService.canUpdateOrders() &&
            forms.any((f) => f.definition.waitlistEnabled)) {
          actions?.insert(0, sendOffersAction);
        }
        return newBundle.orders;
      },
      fromPlutoJson: OrderModel.fromPlutoJson,
      firstColumnType:
          RightsService.hasCapability(AuthorizationCapabilities.ordersDelete)
          ? DataGridFirstColumn.deleteAndCheck
          : DataGridFirstColumn.check,
      idColumn: TbEshop.orders.id,
      actionsExtended: DataGridActionsController(
        areAllActionsEnabled: () => canSaveOrderGridChanges(
          canWriteOrders: RightsService.canUpdateOrders(),
          canDeleteOrders: RightsService.hasCapability(
            AuthorizationCapabilities.ordersDelete,
          ),
        ),
        canDeleteRow: OrderGridFilters.orderCanBeDeleted,
        isAddActionPossible: () => false,
      ),
      headerChildren: [
        if (RightsService.canUpdateOrders() &&
            forms.any((f) => f.definition.waitlistEnabled))
          sendOffersAction,
        DataGridAction(
          name: OrderItemStrings.cancelAction,
          requiresSelection: true,
          action: (SingleDataGridController singleDataGrid, [_]) =>
              cancelOrders(singleDataGrid as SingleDataGridController<OrderModel>),
          isEnabled: () =>
              RightsService.canUpdateOrders() &&
              (controller?.visibleCheckedRows.every(
                    (row) => OrderGridFilters.allows(row, 'cancel'),
                  ) ??
                  false),
        ),
        DataGridAction(
          name: OrderItemStrings.sendActionText,
          requiresSelection: true,
          action: (SingleDataGridController singleDataGrid, [_]) =>
              sendTicketsOrConfirmations(singleDataGrid),
          isEnabled: () =>
              RightsService.canUpdateOrders() &&
              (controller?.visibleCheckedRows.every(
                    (row) =>
                        OrderGridFilters.allows(row, 'send') ||
                        OrderGridFilters.allows(row, 'paid'),
                  ) ??
                  false),
        ),
      ],
      columns: EshopColumns.generateColumns(
        context,
        columnIdentifiers,
        data: {
          EshopColumnIds.ORDER_TRANSACTIONS: refreshData,
          EshopColumnIds.ORDER_STATE: refreshData,
          EshopColumnIds.PAYMENT_INFO_PAID: refreshData,
          "unitId": unitId,
          "occasionId": occasion.id,
          "showOrderSymbolCopy": false,
          "openOrderDetail": (int id, String? tab) =>
              _navigateDetail(id, tab: tab),
        },
      ),
    );

    for (final column in newController.columns) {
      if (column.field == EshopColumnIds.ORDER_DATA) {
        column.readOnly = true;
        column.enableEditingMode = false;
      }
    }
    updateWaitlistColumn(newController);
    fitStateColumn(newController, bundle.orders);
    if (mounted) {
      setState(() {
        controller = newController;
      });
      _selectedNotificationGroup = groupTarget;
      if (groupTarget != null) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _selectNotificationOrders(
            newController,
            bundle.notificationOrderIds,
            groupTarget,
            generation,
          ),
        );
      }
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // The query detail may arrive before Trina creates its manager. Rebuild
        // once it is ready so the detail observes real filtered rows, not an
        // empty startup list or the temporary readiness notifier.
        if (!await newController.whenLoaded ||
            !mounted ||
            generation != _loadGeneration ||
            !identical(controller, newController))
          return;
        setState(() {});
        await _syncDetailTarget();
      });
    }
  }

  void _revealNotificationOrders(
    SingleDataGridController<OrderModel> grid,
    Set<int> ids,
  ) {
    // Keep Active unless a selected order needs the broader view.
    final hasInactiveOrder = grid.stateManager.refRows.originalList.any(
      (row) =>
          ids.contains(OrderGridFilters.order(row)?.id) &&
          !OrderGridFilters.orderIsActive(row),
    );
    grid.stateManager.setFilterRows([]);
    grid.additionalFilterEnabled = !hasInactiveOrder;
    grid.applyRowFilter();
  }

  Future<void> _selectNotificationOrders(
    SingleDataGridController<OrderModel> grid,
    Set<int> ids,
    String target,
    int generation,
  ) async {
    bool owns() =>
        mounted &&
        generation == _loadGeneration &&
        identical(grid, controller) &&
        isVisibleRouteInstance(context) &&
        context.routeData.queryParams.optString('notificationGroup') == target;
    if (!await grid.whenLoaded) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !owns() || !grid.isGridLoaded) return;
    _revealNotificationOrders(grid, ids);
    final manager = grid.stateManager;
    manager.setSelectingMode(TrinaGridSelectingMode.row, notify: false);
    manager.clearCurrentSelecting(notify: false);
    final rows = manager.refRows.filterOrOriginalList;
    final index = rows.indexWhere(
      (row) => ids.contains(OrderGridFilters.order(row)?.id),
    );
    if (index >= 0) {
      manager.setCurrentCell(
        rows[index].cells[EshopColumnIds.ORDER_SYMBOL],
        index,
        notify: false,
      );
      for (var i = 0; i < rows.length; i++) {
        if (ids.contains(OrderGridFilters.order(rows[i])?.id)) {
          manager.toggleSelectingRow(i, notify: false);
        }
      }
      manager.moveScrollByRow(TrinaMoveDirection.down, index);
    }
    manager.notifyListeners();
    if (owns()) {
      _selectedNotificationGroup = null;
      await clearNotificationDetailTarget(context, 'notificationGroup', target);
    }
  }

  Future<void> refreshData() async {
    await controller?.reloadData();
  }

  @override
  Widget build(BuildContext context) {
    if (loadFailed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(CommonStrings.unexpectedError),
            TextButton(
              onPressed: _initializeController,
              child: Text(CommonStrings.retry),
            ),
          ],
        ),
      );
    }
    if (controller == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final grid = SingleTableDataGrid<OrderModel>(
      controller!,
      onEscape: () {
        if (_detail != null) _navigateDetail(null);
      },
      key: ObjectKey(controller),
      emptyMessage: OrdersStrings.noOrders,
    );
    final active = _detail;
    final query = context.router.root.urlState.uri.queryParameters;
    return NavigationDraftBoundary(
      isDirty: () =>
          !identical(_detail, _deletedDetail) &&
          (_detail?.dirty == true || _detail?.busy == true),
      confirm: _allowDetailLeave,
      child: OrderDetailSplitPane(
        table: Column(
          children: [
            if (unitId != null &&
                RightsService.hasCapability(
                  AuthorizationCapabilities.bankAccountsUnitManage,
                ) &&
                RightsService.hasCapability(
                  AuthorizationCapabilities.unitAdministrationRead,
                ))
              BankEmailOrderHint(
                key: ValueKey((unitId, RightsService.currentUser()?.id)),
                unitId: unitId!,
              ),
            Expanded(child: grid),
          ],
        ),
        detail: active == null
            ? null
            : ListenableBuilder(
                listenable: controller!.isGridLoaded
                    ? controller!.stateManager
                    : controller!.refreshKeyNotifier,
                builder: (context, _) {
                  final rows = controller!.isGridLoaded
                      ? controller!.stateManager.refRows.filterOrOriginalList
                      : <TrinaRow>[];
                  final ids = rows
                      .map((r) => OrderGridFilters.order(r)?.id)
                      .whereType<int>()
                      .toList();
                  final index = ids.indexOf(_openedOrder ?? -1);
                  return OrderDetailView(
                    key: ObjectKey(active),
                    controller: active,
                    formCount: _formCount,
                    tab:
                        query['orderTab'] ??
                        (query['orderMessageId'] != null
                            ? 'emails'
                            : 'overview'),
                    messageId: query['orderMessageId'],
                    ticketId: int.tryParse(query['orderTicketId'] ?? ''),
                    outsideFilter: controller!.isGridLoaded && index < 0,
                    onReveal: () {
                      _revealNotificationOrders(controller!, {active.orderId});
                      final rows =
                          controller!.stateManager.refRows.filterOrOriginalList;
                      final i = rows.indexWhere(
                        (r) => OrderGridFilters.order(r)?.id == active.orderId,
                      );
                      if (i >= 0) {
                        controller!.stateManager.setCurrentCell(
                          rows[i].cells[EshopColumnIds.ORDER_SYMBOL],
                          i,
                        );
                        controller!.stateManager.moveScrollByRow(
                          TrinaMoveDirection.down,
                          i,
                        );
                      }
                      setState(() {});
                    },
                    onTab: (tab) => _navigateDetail(
                      active.orderId,
                      tab: tab,
                      replace: true,
                    ),
                    onOpenPlan: (blueprintId, nodeIds) async {
                      if (!await _allowDetailLeave() ||
                          !mounted ||
                          occasionLink == null)
                        return;
                      final uri = Uri(
                        pathSegments: [
                          '',
                          occasionLink!,
                          ReservationsPage.ROUTE,
                          NavigationPaths.blueprint,
                        ],
                        queryParameters: {
                          'blueprintId': '$blueprintId',
                          if (nodeIds.length == 1)
                            'blueprintNodeId': nodeIds.single
                          else if (nodeIds.isNotEmpty)
                            'blueprintNodeIds': (nodeIds.toList()..sort()).join(
                              ',',
                            ),
                        },
                      );
                      await pushRootPath(context.router.root, uri.toString());
                    },
                    onTicket: (id) => _navigateDetail(
                      active.orderId,
                      tab: 'tickets',
                      ticket: id,
                      replace: true,
                    ),
                    onPrevious: index > 0
                        ? () => _navigateDetail(
                            ids[index - 1],
                            tab: _lastTab,
                            replace: true,
                          )
                        : null,
                    onNext: index >= 0 && index < ids.length - 1
                        ? () => _navigateDetail(
                            ids[index + 1],
                            tab: _lastTab,
                            replace: true,
                          )
                        : null,
                    // Pointer dismissal belongs to this visible detail. Only
                    // keyboard dismissal needs to check enclosing Navigators:
                    // a root dialog may leave keyboard focus in the detail.
                    onClose: () => _navigateDetail(null, replace: true),
                    onEscape: () async {
                      if (_detailRouteUncovered()) {
                        await _navigateDetail(null, replace: true);
                      }
                    },
                    onCancelled: (id) =>
                        _refreshCancelledOrders(controller!, {id}),
                    onChanged: () async {
                      await controller?.reloadIfClean();
                      if (mounted) setState(() {});
                    },
                  );
                },
              ),
      ),
    );
  }

  Future<void> _closeDeletedDetail(int orderId) async {
    if (!mounted || _detail?.orderId != orderId) return;
    // The confirmed deletion invalidates drafts for this detail instance.
    _deletedDetail = _detail;
    final query = context.router.root.urlState.uri.queryParameters;
    if (isVisibleRouteInstance(context) &&
        query['orderId'] == '$orderId') {
      await _navigateDetail(null, replace: true);
    }
  }

  Future<void> _refreshCancelledOrders(
    SingleDataGridController<OrderModel> grid,
    Set<int> ids, {
    CancellationWaitlist? waitlist,
  }) async {
    bool ownsGrid() =>
        mounted && identical(controller, grid) && grid.isGridLoaded;
    if (!ownsGrid()) return;
    final refreshed = await grid.reloadIfClean(canApply: ownsGrid);
    // Restore focus after grid reload has restored the old scroll position.
    await WidgetsBinding.instance.endOfFrame;
    if (!ownsGrid()) return;
    final manager = grid.stateManager;
    bool matches(TrinaRow row) {
      final order = OrderGridFilters.order(row);
      return order?.state == OrderModel.stornoState && ids.contains(order?.id);
    }
    if (manager.refRows.originalList.any(matches)) {
      if (grid.additionalFilterEnabled) grid.toggleAdditionalFilter(false);
      final rows = manager.refRows.filterOrOriginalList;
      final index = rows.indexWhere(matches);
      if (index >= 0) {
        manager.setCurrentCell(
          rows[index].cells[EshopColumnIds.ORDER_SYMBOL],
          index,
        );
        manager.moveScrollByRow(TrinaMoveDirection.down, index);
      }
      setState(() {});
    }
    if (waitlist == null || !waitlist.hasCandidates) return;
    final link = occasionLink;
    Iterable<OrderModel>? orders;
    if (refreshed) {
      orders = grid.rows.map(OrderGridFilters.order).whereType<OrderModel>();
    } else if (mounted && link != null) {
      final bundle = await ExceptionHandler.guard(
        context,
        futureFunction: () => DbOrders.getAllOrdersBundle(occasionLink: link),
      );
      orders = bundle?.orders;
    }
    if (!mounted || !ownsGrid() || orders == null) return;
    if (await waitlist.afterOrders(
          context,
          orders.where((order) => ids.contains(order.id)),
        ) &&
        ownsGrid()) {
      await grid.reloadIfClean(canApply: ownsGrid);
      if (ownsGrid()) setState(() {});
    }
  }

  bool _reviewingCancellation = false;

  Future<void> cancelOrders(SingleDataGridController<OrderModel> singleDataGrid) async {
    if (_reviewingCancellation) return;
    _reviewingCancellation = true;
    try {
      await _reviewSelectedOrders(singleDataGrid);
    } finally {
      _reviewingCancellation = false;
    }
  }

  Future<void> _reviewSelectedOrders(SingleDataGridController<OrderModel> singleDataGrid) async {
    final selected = _getChecked(singleDataGrid);
    if (selected.isEmpty || selected.any((o) => !o.allows('cancel'))) {
      return;
    }

    final flow = CancellationFlow();
    final waitlist = CancellationWaitlist.orders(selected);
    if (selected.length == 1) {
      final order = selected.single;
      final id = order.id!;
      final changed = await ExceptionHandler.guard(
        context,
        futureFunction: () => flow.reviewOrder(
          context,
          id,
          label: order.orderSymbol,
          items: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(order.orderSymbol ?? '#$id'),
            ),
          ],
          canContinue: () => mounted && _getChecked(singleDataGrid).any(
            (current) => current.id == id && current.allows('cancel'),
          ),
          cancelWithoutPolicy: () async {
            await DbOrders.stornoOrder(id);
            return true;
          },
        ),
      );
      if (changed == true && mounted) {
        await _refreshCancelledOrders(singleDataGrid, {id}, waitlist: waitlist);
      }
      return;
    }

    final settings = await ExceptionHandler.guard(context, futureFunction: () async {
      final settings = await Future.wait(selected.map((order) => flow.load(order.id!)));
      return {for (var index = 0; index < selected.length; index++) selected[index].id!: settings[index]};
    });
    if (!mounted || settings == null) return;
    final changedIds = <int>{};
    final withoutPolicy = <OrderModel>[];
    for (final order in selected) {
      if (!_getChecked(singleDataGrid).any((visible) => visible.id == order.id)) continue;
      final policy = settings[order.id]!;
      if (policy['configured'] == true) {
        if (await flow.open(context, order.id!, policy, label: order.orderSymbol)) {
          changedIds.add(order.id!);
        }
        if (!mounted) return;
      } else {
        withoutPolicy.add(order);
      }
    }
    if (withoutPolicy.isNotEmpty &&
        await flow.reviewWithoutPolicy(
          context,
          fullOrder: true,
          items: [
            for (final order in withoutPolicy)
              ListTile(contentPadding: EdgeInsets.zero, title: Text(order.orderSymbol ?? '#${order.id}')),
          ],
        ) &&
        mounted) {
      final checkedIds = _getChecked(singleDataGrid).map((order) => order.id).toSet();
      final futures = [
        for (final order in withoutPolicy)
          if (checkedIds.contains(order.id))
            () async {
              await DbOrders.stornoOrder(order.id!);
              changedIds.add(order.id!);
            },
      ];
      if (futures.isNotEmpty) {
        await DialogHelper.showProgressDialogAsync(
          context, OrdersStrings.processing, futures.length, futures: futures,
        );
      }
    }
    if (changedIds.isNotEmpty && mounted) {
      await _refreshCancelledOrders(singleDataGrid, changedIds, waitlist: waitlist);
    }
  }

  Future<void> sendTicketsOrConfirmations(
    SingleDataGridController singleDataGrid,
  ) async {
    if (occasionLink == null) return;
    var selected = _getChecked(singleDataGrid);
    if (selected.isEmpty) {
      return;
    }

    List<OrderModel> selectedFull = [];

    var ordersBundle = await DbOrders.getAllOrdersBundle(
      occasionLink: occasionLink!,
    );
    if (!mounted) return;
    final currentIds = _getChecked(singleDataGrid).map((o) => o.id).toSet();
    for (var s in selected) {
      if (!currentIds.contains(s.id)) continue;
      var o = ordersBundle.orders.firstWhere((o) => o.id == s.id);
      if (!(o.allows('send') || o.allows('paid'))) return;
      selectedFull.add(o);
    }
    if (selectedFull.isEmpty) return;
    var stateChange = selectedFull
        .where((s) => s.state == OrderModel.orderedState)
        .toList();
    // First Send after marking paid uses this payment generation, not a resend.
    final newlyPaidIds = stateChange.map((order) => order.id).toSet();
    if (stateChange.isNotEmpty) {
      var confirm = await DataGridActionConfirmation.show<OrderModel>(
        context: context,
        title: OrdersStrings.changeStateToPaid,
        message: OrdersStrings.changeStateToPaidConfirmation,
        items: stateChange,
        itemsLabel: OrdersStrings.ordersTab,
        confirmButtonText: OrdersStrings.changeStateToPaid,
      );
      if (!mounted || !confirm) return;

      final visibleIds = _getChecked(singleDataGrid).map((o) => o.id).toSet();
      var futures = stateChange.where((o) => visibleIds.contains(o.id)).map((
        s,
      ) {
        return () async {
          await DbOrders.updateOrderAndTicketsToPaid(s.id!);
        };
      }).toList();
      if (futures.isEmpty) return;
      final success = await DialogHelper.showProgressDialogAsync(
        context,
        OrdersStrings.processing,
        futures.length,
        futures: futures,
        isBasic: true,
      );
      if (!success) {
        if (mounted) await refreshData();
        return;
      }
    }

    if (!mounted) return;
    final checkedIds = _getChecked(singleDataGrid).map((o) => o.id).toSet();
    final sending = selectedFull
        .where((o) => checkedIds.contains(o.id))
        .toList();
    var confirm = await DataGridActionConfirmation.show<OrderModel>(
      context: context,
      title: OrderItemStrings.sendActionText,
      message: OrderItemStrings.sendActionConfirmationText,
      items: sending,
      itemsLabel: OrdersStrings.ordersTab,
      confirmButtonText: OrderItemStrings.sendActionText,
    );

    if (confirm && mounted) {
      final visibleIds = _getChecked(singleDataGrid).map((o) => o.id).toSet();
      final locale = Localizations.localeOf(context).toString();
      var queued = 0;
      final futures = sending
          .where((order) => visibleIds.contains(order.id))
          .map((order) {
            return () async {
              try {
                final response = await DbTickets.sendTicketsToEmail(
                  orderId: order.id!,
                  email: order.data!["email"],
                  firstDelivery: newlyPaidIds.contains(order.id),
                );
                if (response.status == 202) queued++;
              } on FunctionException catch (error) {
                final details = error.details;
                if (error.status == 429 &&
                    details is Map &&
                    details['errorCode'] == 'ABUSE_LIMIT_EXCEEDED') {
                  throw AppError(
                    code: 429,
                    message: OrdersStrings.ticketEmailLimit(details, locale),
                    rawJson: '',
                  );
                }
                if (error.status == 409 &&
                    details is Map &&
                    details['error'] == 'ticket_delivery_unknown') {
                  throw AppError(
                    code: 409,
                    message: OrdersStrings.ticketEmailUnknown,
                    rawJson: '',
                  );
                }
                rethrow;
              }
            };
          })
          .toList();

      await DialogHelper.showProgressDialogAsync(
        context,
        OrdersStrings.processing,
        futures.length,
        futures: futures,
        completionMessage: () => queued > 0
            ? OrdersStrings.ticketEmailsQueued(queued)
            : CommonStrings.processingCompleted,
      );
    }
    if (mounted) await refreshData();
  }

  List<OrderModel> _getChecked(SingleDataGridController singleDataGrid) {
    return List<OrderModel>.from(
      singleDataGrid.visibleCheckedRows.map(
        (row) =>
            OrderGridFilters.order(row) ??
            OrderModel.fromPlutoJson(row.toJson()),
      ),
    );
  }
}
