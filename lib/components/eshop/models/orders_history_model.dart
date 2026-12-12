import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:collection/collection.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:fstapp/components/eshop/models/order_data_ticket_model.dart';
import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/eshop/models/tb_eshop.dart';
import 'package:fstapp/components/single_data_grid/pluto_abstract.dart';
import 'package:fstapp/components/users/user_info_model.dart';
import 'package:fstapp/components/eshop/db_orders.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/theme_config.dart';
import 'package:trina_grid/trina_grid.dart';

import '../orders_strings.dart';
import '../../forms/form_strings.dart';
import '../../forms/waitlist_strings.dart';
import '../../forms/widgets_view/product_buyer_inputs.dart';
import 'order_data_product_model.dart';

// Helper class to bundle a product with its ticket context
class _ProductWithTicketContext {
  final OrderDataProductModel product;
  final String ticketSymbol;
  _ProductWithTicketContext(
      {required this.product, required this.ticketSymbol});
}

// Helper class to hold the result of the diffing logic
class _OrderChanges {
  final List<_ProductWithTicketContext> added;
  final List<_ProductWithTicketContext> removed;
  final List<Map<String, _ProductWithTicketContext>> changed;
  _OrderChanges(
      {required this.added, required this.removed, required this.changed});
}

class OrderHistoryModel extends ITrinaRowModel {
  @override
  int? id;
  DateTime? createdAt;
  double? price;
  String? state;
  Map<String, dynamic>? data;
  int? orderId;
  String? orderSymbol;
  int? orderSequence;
  String? currencyCode;
  String? createdById;
  UserInfoModel? createdBy;

  OrderModel? orderModel;
  bool get isPersisted => id != null && id! > 0;
  OrderHistoryModel? previousHistoryRecord;
  List<OrderDataTicketModel>? dataTickets;

  // A consistent placeholder for when a price value is not available.
  static const String _noPricePlaceholder = '---';

  // Missing labels in old snapshots are unknown metadata, not seat changes.
  static bool _hasSeatChange(
          OrderDataProductModel from, OrderDataProductModel to) =>
      (from.spotTitle?.isNotEmpty ?? false) &&
      (to.spotTitle?.isNotEmpty ?? false) &&
      from.spotTitle != to.spotTitle;

  OrderHistoryModel({
    this.id,
    this.createdAt,
    this.price,
    this.state,
    this.data,
    this.orderId,
    this.orderSymbol,
    this.orderSequence,
    this.currencyCode,
    this.createdById,
    this.createdBy,
    this.orderModel,
    this.previousHistoryRecord,
    this.dataTickets,
  });

  factory OrderHistoryModel.fromJson(Map<String, dynamic> json) {
    List<OrderDataTicketModel>? parsedDataTickets;
    final historyData = json[TbEshop.orders_history.data];
    if (historyData is Map<String, dynamic> && historyData['tickets'] is List) {
      parsedDataTickets = (historyData['tickets'] as List)
          .map((t) => OrderDataTicketModel.fromJson(t as Map<String, dynamic>))
          .toList();
    }
    return OrderHistoryModel(
      id: json[TbEshop.orders_history.id],
      createdAt: json[TbEshop.orders_history.created_at] != null
          ? DateTime.parse(json[TbEshop.orders_history.created_at])
          : null,
      createdById: json[TbEshop.orders_history.created_by],
      price: json[TbEshop.orders_history.price] != null
          ? double.tryParse(json[TbEshop.orders_history.price].toString())
          : null,
      state: json[TbEshop.orders_history.state],
      data: historyData,
      orderId: json[TbEshop.orders_history.order],
      orderSymbol: json[TbEshop.orders.order_symbol] as String?,
      orderSequence: (json[TbEshop.orders.order_sequence] as num?)?.toInt(),
      currencyCode: json[TbEshop.orders_history.currency_code],
      dataTickets: parsedDataTickets,
    );
  }

  /// Creates an OrderHistoryModel from a TrinaGrid/PlutoGrid row.
  ///
  /// Since history records are immutable from the UI, this method simply retrieves
  /// the original, complete model object that was stored in the row's reference column.
  /// This avoids the complexity and potential errors of parsing formatted display strings.
  static OrderHistoryModel fromPlutoJson(Map<String, dynamic> json) {
    // The entire model is stored in a dedicated column to preserve the original data.
    // This is the most reliable way to get the model from a grid row.
    final model =
        json[EshopColumnIds.HISTORY_MODEL_REFERENCE] as OrderHistoryModel;

    // Because OrderHistoryModel is treated as immutable in the grid (update is disabled),
    // we simply return the original model reference. If fields were updatable,
    // their new values from the json map would be applied to the model here.
    return model;
  }

  factory OrderHistoryModel.fromOrderModel(OrderModel order) {
    return OrderHistoryModel(
      id: -1,
      createdAt: order.updatedAt,
      price: order.price,
      state: order.state,
      data: order.data,
      orderId: order.id,
      orderSymbol: order.orderSymbol,
      orderSequence: order.orderSequence,
      currencyCode: order.currencyCode,
      createdById: null,
      createdBy: null,
      orderModel: order,
      dataTickets: order.dataTickets,
    );
  }

  static bool _sameProduct(_ProductWithTicketContext a, _ProductWithTicketContext b) =>
      a.product.orderItemId != null && b.product.orderItemId != null
          ? a.product.orderItemId == b.product.orderItemId
          : a.ticketSymbol == b.ticketSymbol && a.product.id == b.product.id;

  static bool _sameAnswer(SoldProductAnswer? before, SoldProductAnswer? after) =>
      before?.id == after?.id && before?.label == after?.label &&
      before?.displayValue == after?.displayValue &&
      const DeepCollectionEquality().equals(before?.value, after?.value);

  static bool _answersChanged(OrderDataProductModel from, OrderDataProductModel to) =>
      from.buyerAnswers.length != to.buyerAnswers.length ||
      from.buyerAnswers.indexed.any((entry) => !_sameAnswer(entry.$2, to.buyerAnswers[entry.$1]));

  /// Performs the diffing logic and returns a structured result.
  _OrderChanges _calculateChanges() {
    final allCurrentProducts = dataTickets
            ?.expand((t) => t.products.map((p) => _ProductWithTicketContext(
                product: p, ticketSymbol: t.ticketSymbol ?? '')))
            .toList() ??
        [];

    if (previousHistoryRecord == null) {
      return _OrderChanges(added: allCurrentProducts, removed: [], changed: []);
    }

    final allReferenceProducts = previousHistoryRecord!.dataTickets
            ?.expand((t) => t.products.map((p) => _ProductWithTicketContext(
                product: p, ticketSymbol: t.ticketSymbol ?? '')))
            .toList() ??
        [];

    final added = <_ProductWithTicketContext>[];
    final removed = <_ProductWithTicketContext>[];
    final changed = <Map<String, _ProductWithTicketContext>>[];

    final currentProdsMutable = [...allCurrentProducts];
    final referenceProdsMutable = [...allReferenceProducts];

    // First pass: Find and remove identical products (same id and price).
    // `null == null` evaluates to true, so this correctly handles products without a price.
    for (int i = currentProdsMutable.length - 1; i >= 0; i--) {
      final currentP = currentProdsMutable[i];
      final matchIndex = referenceProdsMutable.indexWhere((refP) =>
          _sameProduct(refP, currentP) &&
          !_answersChanged(refP.product, currentP.product) &&
          refP.product.price == currentP.product.price &&
          !_hasSeatChange(refP.product, currentP.product));
      if (matchIndex > -1) {
        currentProdsMutable.removeAt(i);
        referenceProdsMutable.removeAt(matchIndex);
      }
    }

    // Second pass: From the remaining items, find products with the same ID but different prices
    for (int i = currentProdsMutable.length - 1; i >= 0; i--) {
      final currentP = currentProdsMutable[i];
      final matchIndex = referenceProdsMutable
          .indexWhere((refP) => _sameProduct(refP, currentP));
      if (matchIndex > -1) {
        changed
            .add({'from': referenceProdsMutable[matchIndex], 'to': currentP});
        currentProdsMutable.removeAt(i);
        referenceProdsMutable.removeAt(matchIndex);
      }
    }

    // Final pass: Any remaining items are purely added or removed
    added.addAll(currentProdsMutable);
    removed.addAll(referenceProdsMutable);

    return _OrderChanges(added: added, removed: removed, changed: changed);
  }

  /// **MODIFIED METHOD**
  /// Generates a single-line string summary of all changes for the data grid.
  /// Handles products with null prices.
  /// Historical events use their immutable payload, never the current order summary.
  String? get waitlistActionSummary {
    final label = switch (data?['action']) {
      'offer_sent' => WaitlistStrings.text('historyOfferSent'),
      'waitlist_register' => OrderModel.stateToLocale(OrderModel.waitlistedState),
      _ => _waitlistEventState == null
          ? null
          : OrderModel.stateToLocale(_waitlistEventState),
    };
    if (label == null) return null;
    final parts = [label];
    final count = data?['count'] ??
        (data?['ticketIds'] is List
            ? (data!['ticketIds'] as List).length
            : null);
    if (count is num && count > 1)
      parts.add('${WaitlistStrings.count}: $count');
    final expiry = DateTime.tryParse(data?['expiresAt']?.toString() ?? '');
    if (expiry != null) {
      parts.add(
          '${WaitlistStrings.expiresAt}: ${DateFormat.yMd().add_jm().format(expiry.toOccasionTime())}');
    }
    return parts.join(' · ');
  }

  String? _contributionChange(BuildContext context) {
    final previous = previousHistoryRecord;
    final before = previous?.data?['contribution'];
    final after = data?['contribution'];
    if (before is! Map && after is! Map) return null;
    // An event without an order snapshot is not a removal.
    if (after is! Map && dataTickets == null) return null;
    if (before is! Map && previous != null && previous.dataTickets == null) {
      return null;
    }
    double amount(dynamic value) => value is Map
        ? double.tryParse(value['amount'].toString()) ?? 0
        : 0;
    final oldAmount = amount(before);
    final newAmount = amount(after);
    if (oldAmount == newAmount) return null;
    final snapshot = after is Map ? after : before as Map;
    final title = snapshot['title']?.toString().trim() ?? '';
    final label = title.isEmpty ? FormStrings.contribution : title;
    String money(double value) => Utilities.formatPrice(context, value,
        currencyCode: snapshot['currency']?.toString() ?? currencyCode,
        decimalDigits: OrderModel.decimalDigitsForAmount(value));
    if (previous == null) return '+ $label (${money(newAmount)})';
    return '$label: ${money(oldAmount)} → ${money(newAmount)}';
  }

  String _generateChangesSummaryString(BuildContext context) {
    if (waitlistActionSummary != null && data?['action'] != 'waitlist_accept') {
      return waitlistActionSummary!;
    }
    final changes = _calculateChanges();
    final changeStrings = <String>[
      if (waitlistActionSummary != null) waitlistActionSummary!,
    ];

    // Helper to format an optional price into a display string.
    String formatOptionalPrice(double? price, String? currencyCode) {
      if (price == null) return ''; // Return empty string if price is null
      final priceString = Utilities.formatPrice(context, price,
          currencyCode: currencyCode,
          decimalDigits: OrderModel.decimalDigitsForAmount(price));
      return ' ($priceString)';
    }

    // Format added products
    for (var p in changes.added) {
      final product = p.product;
      final priceDisplay =
          formatOptionalPrice(product.price, product.currencyCode);
      changeStrings.add("+ ${product.title}$priceDisplay");
    }

    // Format removed products
    for (var p in changes.removed) {
      final product = p.product;
      final priceDisplay =
          formatOptionalPrice(product.price, product.currencyCode);
      changeStrings.add("− ${product.title}$priceDisplay");
    }

    // Format changed products
    for (var c in changes.changed) {
      final fromP = c['from']!.product;
      final toP = c['to']!.product;
      final oldPrice = fromP.price != null
          ? Utilities.formatPrice(context, fromP.price!,
              currencyCode: fromP.currencyCode)
          : _noPricePlaceholder;
      final newPrice = toP.price != null
          ? Utilities.formatPrice(context, toP.price!,
              currencyCode: toP.currencyCode)
          : _noPricePlaceholder;
      if (_hasSeatChange(fromP, toP)) {
        changeStrings
            .add("~ ${toP.title}: ${fromP.spotTitle} → ${toP.spotTitle}");
      } else if (_answersChanged(fromP, toP) && fromP.price == toP.price) {
        changeStrings.add('${toP.title} · ${productBuyerText('detailsChanged')}');
      } else {
        changeStrings.add("~ ${toP.title}: $oldPrice → $newPrice");
      }
    }

    if (_contributionChange(context) case final change?) changeStrings.add(change);
    if (changeStrings.isEmpty) {
      return OrdersStrings.noProductChanges;
    }

    return changeStrings.join(' | ');
  }

  /// **MODIFIED METHOD**
  /// Generates a single-line, horizontally scrollable widget for the data grid column.
  /// Handles products with null prices.
  Widget generateSingleLineSummaryWidget(BuildContext context) {
    if (waitlistActionSummary != null && data?['action'] != 'waitlist_accept') {
      return Text(waitlistActionSummary!);
    }
    final changes = _calculateChanges();
    final defaultStyle = DefaultTextStyle.of(context).style;
    final changeSpans = <TextSpan>[
      if (waitlistActionSummary != null) TextSpan(text: waitlistActionSummary!),
    ];

    // Helper to format an optional price into a display string.
    String formatOptionalPrice(double? price, String? currencyCode) {
      if (price == null) return ''; // Return empty string if price is null
      final priceString = Utilities.formatPrice(context, price,
          currencyCode: currencyCode,
          decimalDigits: OrderModel.decimalDigitsForAmount(price));
      return ' ($priceString)';
    }

    for (var p in changes.added) {
      final product = p.product;
      final priceDisplay =
          formatOptionalPrice(product.price, product.currencyCode);
      changeSpans.add(TextSpan(
          text: "+ ${product.title}$priceDisplay",
          style: TextStyle(
              color: ThemeConfig.greenColor(context),
              fontWeight: FontWeight.bold)));
    }
    for (var p in changes.removed) {
      final product = p.product;
      final priceDisplay =
          formatOptionalPrice(product.price, product.currencyCode);
      changeSpans.add(TextSpan(
          text: "− ${product.title}$priceDisplay",
          style: TextStyle(
              color: ThemeConfig.redColor(context),
              fontWeight: FontWeight.bold)));
    }
    for (var c in changes.changed) {
      final fromP = c['from']!.product;
      final toP = c['to']!.product;
      final oldPrice = fromP.price != null
          ? Utilities.formatPrice(context, fromP.price!,
              currencyCode: fromP.currencyCode)
          : _noPricePlaceholder;
      final newPrice = toP.price != null
          ? Utilities.formatPrice(context, toP.price!,
              currencyCode: toP.currencyCode)
          : _noPricePlaceholder;
      if (_hasSeatChange(fromP, toP)) {
        changeSpans.add(TextSpan(
            text: "~ ${toP.title}: ${fromP.spotTitle} → ${toP.spotTitle}",
            style: TextStyle(
                color: Colors.orange.shade700, fontWeight: FontWeight.bold)));
      } else if (_answersChanged(fromP, toP) && fromP.price == toP.price) {
        changeSpans.add(TextSpan(text: '${toP.title} · ${productBuyerText('detailsChanged')}'));
      } else {
        changeSpans.add(TextSpan(
            text: "~ ${toP.title}: $oldPrice → $newPrice",
            style: TextStyle(
                color: Colors.orange.shade700, fontWeight: FontWeight.bold)));
      }
    }

    if (_contributionChange(context) case final change?) {
      changeSpans.add(TextSpan(text: change));
    }
    if (changeSpans.isEmpty) {
      return Text(OrdersStrings.noProductChanges,
          style: TextStyle(color: defaultStyle.color?.withOpacity(0.6)));
    }

    final List<InlineSpan> changesWithSeparators = [];
    for (int i = 0; i < changeSpans.length; i++) {
      changesWithSeparators.add(changeSpans[i]);
      if (i < changeSpans.length - 1) {
        changesWithSeparators.add(const TextSpan(text: ' | '));
      }
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: RichText(
          text: TextSpan(style: defaultStyle, children: changesWithSeparators)),
    );
  }

  /// **MODIFIED METHOD**
  /// Generates a multi-line, sectioned widget for the history dialog.
  /// Handles products with null prices.
  Widget generateMultiLineSummaryWidget(BuildContext context) {
    if (waitlistActionSummary != null && data?['action'] != 'waitlist_accept') {
      return Text(waitlistActionSummary!);
    }
    final changes = _calculateChanges();
    final theme = Theme.of(context);

    final contribution = _contributionChange(context);
    if (contribution == null &&
        changes.added.isEmpty &&
        changes.removed.isEmpty &&
        changes.changed.isEmpty) {
      return Text(waitlistActionSummary ?? OrdersStrings.noProductChanges,
          style: TextStyle(
              color: theme.textTheme.bodySmall?.color,
              fontStyle: FontStyle.italic));
    }

    // Group changes by ticket symbol
    final addedByTicket = groupBy(changes.added, (p) => p.ticketSymbol);
    final removedByTicket = groupBy(changes.removed, (p) => p.ticketSymbol);
    final changedByTicket =
        groupBy(changes.changed, (c) => c['to']!.ticketSymbol);

    // Get all unique ticket symbols that have changes
    final allTicketSymbols = {
      ...addedByTicket.keys,
      ...removedByTicket.keys,
      ...changedByTicket.keys
    }.toList();

    final List<Widget> ticketWidgets = [
      if (waitlistActionSummary != null) Text(waitlistActionSummary!),
    ];
    for (final ticketSymbol in allTicketSymbols) {
      final addedItems = addedByTicket[ticketSymbol] ?? [];
      final removedItems = removedByTicket[ticketSymbol] ?? [];
      final changedItems = changedByTicket[ticketSymbol] ?? [];

      final ticketNote = dataTickets
          ?.firstWhereOrNull((t) => t.ticketSymbol == ticketSymbol)
          ?.note;

      final List<Widget> changeRows = [];
      for (var p in addedItems) {
        final product = p.product;
        final priceString = product.price != null
            ? Utilities.formatPrice(context, product.price!,
                currencyCode: product.currencyCode)
            : null;
        changeRows.add(_buildProductRow("+ ${product.title}", priceString,
            ThemeConfig.greenColor(context)));
      }
      for (var p in removedItems) {
        final product = p.product;
        final priceString = product.price != null
            ? Utilities.formatPrice(context, product.price!,
                currencyCode: product.currencyCode)
            : null;
        changeRows.add(_buildProductRow(
            "− ${product.title}", priceString, ThemeConfig.redColor(context)));
      }
      for (var c in changedItems) {
        final toProduct = c['to']!.product;
        final fromProduct = c['from']!.product;
        if (!_answersChanged(fromProduct, toProduct) ||
            fromProduct.price != toProduct.price || _hasSeatChange(fromProduct, toProduct)) {
          changeRows.add(_buildChangeRow(context, toProduct.toString(), fromProduct, toProduct));
        }
        if (_answersChanged(fromProduct, toProduct)) {
          final before = {for (final answer in fromProduct.buyerAnswers) answer.id: answer};
          final after = {for (final answer in toProduct.buyerAnswers) answer.id: answer};
          for (final id in {...before.keys, ...after.keys}) {
            if (_sameAnswer(before[id], after[id])) continue;
            final label = after[id]?.label ?? before[id]!.label;
            changeRows.add(_buildProductRow(
              '${toProduct.title} · $label: ${before[id]?.displayValue ?? '-'} → ${after[id]?.displayValue ?? '-'}',
              null,
              Theme.of(context).colorScheme.onSurface,
            ));
          }
        }
      }

      // Only add section if there are actual changes for this ticket
      if (changeRows.isNotEmpty) {
        ticketWidgets.add(_buildTicketChangeSection(
            context, ticketSymbol, ticketNote, changeRows));
      }
    }

    if (contribution != null) ticketWidgets.add(Text(contribution));
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start, children: ticketWidgets);
  }

  // Private helpers for generateMultiLineSummaryWidget

  Widget _buildTicketChangeSection(BuildContext context, String ticketSymbol,
      String? note, List<Widget> rows) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "${OrderItemStrings.itemSingular} $ticketSymbol",
            style: theme.textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.bold),
          ),
          if (note != null && note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4.0, bottom: 4.0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.notes_rounded,
                      size: 14, color: theme.textTheme.bodySmall?.color),
                  const SizedBox(width: 6),
                  Expanded(child: Text(note, style: theme.textTheme.bodySmall)),
                ],
              ),
            ),
          const SizedBox(height: 4),
          ...rows,
        ],
      ),
    );
  }

  /// **MODIFIED HELPER**
  /// Builds a row for a product, now accepting a nullable price.
  Widget _buildProductRow(String title, String? price, Color color) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.0, horizontal: 8.0),
      child: Row(children: [
        Expanded(child: Text(title, style: TextStyle(color: color))),
        if (price !=
            null) // Only display the price Text widget if price is not null
          Text(price,
              style: TextStyle(color: color, fontWeight: FontWeight.w500)),
      ]),
    );
  }

  /// **MODIFIED HELPER**
  /// Builds a row for a product whose price or spot has changed. Handles null prices.
  Widget _buildChangeRow(BuildContext context, String title,
      OrderDataProductModel from, OrderDataProductModel to) {
    if (_hasSeatChange(from, to)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2.0, horizontal: 8.0),
        child: Row(children: [
          Expanded(child: Text("~ $title")),
          Row(children: [
            Text(
              from.spotTitle ?? '-',
              style: TextStyle(
                decoration: TextDecoration.lineThrough,
                color: Theme.of(context).textTheme.bodySmall?.color,
              ),
            ),
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4.0),
                child: Icon(Icons.arrow_forward,
                    size: 16, color: Colors.orange.shade700)),
            Text(
              to.spotTitle ?? '-',
              style: TextStyle(
                  fontWeight: FontWeight.bold, color: Colors.orange.shade700),
            ),
          ]),
        ]),
      );
    }

    final oldPriceText = from.price != null
        ? Utilities.formatPrice(context, from.price!,
            currencyCode: from.currencyCode)
        : _noPricePlaceholder;
    final newPriceText = to.price != null
        ? Utilities.formatPrice(context, to.price!,
            currencyCode: to.currencyCode)
        : _noPricePlaceholder;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.0, horizontal: 8.0),
      child: Row(children: [
        Expanded(child: Text("~ $title")),
        Row(children: [
          Text(
            oldPriceText,
            style: TextStyle(
              // Only apply line-through if there was an actual price before.
              decoration: from.price != null
                  ? TextDecoration.lineThrough
                  : TextDecoration.none,
              color: Theme.of(context).textTheme.bodySmall?.color,
            ),
          ),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4.0),
              child: Icon(Icons.arrow_forward,
                  size: 16, color: Colors.orange.shade700)),
          Text(
            newPriceText,
            style: TextStyle(
                fontWeight: FontWeight.bold, color: Colors.orange.shade700),
          ),
        ]),
      ]),
    );
  }

  String? get _waitlistEventState => const {
        'offer_sent': OrderModel.offeredState,
        'waitlist_withdraw': OrderModel.withdrawnState,
        'waitlist_decline': OrderModel.offerDeclinedState,
        'waitlist_cancel': OrderModel.offerCancelledState,
        'waitlist_accept': OrderModel.admittedState,
      }[data?['action']];

  String? get waitlistHistoryState {
    final lifecycle = _waitlistEventState;
    if (lifecycle == null) return null;
    final affected = data?['ticketIds'] is List
        ? (data!['ticketIds'] as List).length
        : data?['count'];
    final label = OrderModel.stateToLocale(lifecycle);
    // The count describes the affected tickets, not the whole order lifecycle.
    final target =
        affected is num && affected > 0 ? '$label ($affected)' : label;
    final targetKey = lifecycle == OrderModel.admittedState &&
            const {
              OrderModel.orderedState,
              OrderModel.paidState,
              OrderModel.sentState,
              OrderModel.usedState,
            }.contains(state)
        ? state!
        : lifecycle;
    return '${OrderModel.formatState(OrderModel.waitlistedState)} → $targetKey;$target';
  }

  @override
  TrinaRow toTrinaRow(BuildContext context) {
    String priceText;
    if (previousHistoryRecord != null &&
        price != previousHistoryRecord!.price) {
      final oldPrice = Utilities.formatPrice(
          context, previousHistoryRecord!.price ?? 0,
          currencyCode: previousHistoryRecord!.currencyCode,
          decimalDigits: OrderModel.decimalDigitsForAmount(
              previousHistoryRecord!.price));
      final newPrice = Utilities.formatPrice(context, price ?? 0,
          currencyCode: currencyCode,
          decimalDigits: OrderModel.decimalDigitsForAmount(price));
      priceText = "$oldPrice → $newPrice";
    } else {
      priceText = price != null
          ? Utilities.formatPrice(context, price!,
              currencyCode: currencyCode,
              decimalDigits: OrderModel.decimalDigitsForAmount(price))
          : "";
    }

    String stateCellFormat;
    if (waitlistHistoryState case final String waitlistState) {
      stateCellFormat = waitlistState;
    } else if (previousHistoryRecord != null &&
        state != previousHistoryRecord!.state) {
      final fromStateKey = previousHistoryRecord!.state ?? "";
      final toStateKey = state ?? "";
      stateCellFormat =
          "${OrderModel.formatState(fromStateKey)} → ${OrderModel.formatState(toStateKey)}";
    } else {
      final stateKey = state ?? OrderModel.orderedState;
      stateCellFormat = OrderModel.formatState(stateKey);
    }

    return TrinaRow(
      cells: {
        EshopColumnIds.HISTORY_ID: TrinaCell(value: id ?? 0),
        EshopColumnIds.ORDER_SEQUENCE: TrinaCell(
          value: orderSequence ?? orderModel?.orderSequence,
        ),
        EshopColumnIds.HISTORY_ORDER_SYMBOL:
            TrinaCell(value: orderSymbol ?? orderModel?.orderSymbol ?? ""),
        EshopColumnIds.ORDER_DATA:
            TrinaCell(value: orderModel?.toCustomerData() ?? ""),
        EshopColumnIds.ORDER_EMAIL: TrinaCell(
            value: orderModel?.data?[TbEshop.orders.data_email] ?? ""),
        EshopColumnIds.HISTORY_CHANGED_AT: TrinaCell(
            value: createdAt != null
                ? DateFormat('yyyy-MM-dd HH:mm')
                    .format(createdAt!.toOccasionTime())
                : ""),
        EshopColumnIds.HISTORY_CHANGED_BY: TrinaCell(
            value: createdBy?.toFullNameString() ?? OrdersStrings.systemUser),
        EshopColumnIds.HISTORY_STATE: TrinaCell(value: stateCellFormat),
        EshopColumnIds.HISTORY_PRICE: TrinaCell(value: priceText),
        EshopColumnIds.HISTORY_CHANGES_SUMMARY:
            TrinaCell(value: _generateChangesSummaryString(context)),
        EshopColumnIds.ORDER_FORM:
            TrinaCell(value: orderModel?.form?.definition.toString() ?? ""),
        EshopColumnIds.HISTORY_MODEL_REFERENCE: TrinaCell(value: this),
      },
    );
  }

  @override
  Future<void> deleteMethod(BuildContext context) async {
    if (!isPersisted) {
      throw StateError('The current-state projection is not a history record.');
    }
    await DbOrders.deleteOrderHistory(id!);
  }

  @override
  Future<void> updateMethod(BuildContext context) async =>
      throw UnimplementedError();

  @override
  String toBasicString() => OrdersStrings.toBasicString(
      id ?? 0, orderSymbol ?? orderModel?.orderSymbol ?? "");
}
