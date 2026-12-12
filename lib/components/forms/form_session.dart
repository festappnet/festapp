import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/blueprint/blueprint_layout_contract.dart';
import 'package:fstapp/components/forms/models/holder_models/field_holder.dart';
import 'package:festapp_core/forms.dart';
import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/blueprint/blueprint_seat.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/components/forms/models/holder_models/form_ticket_model.dart';
import 'package:fstapp/components/forms/widgets_view/form_helper.dart';
import 'package:fstapp/components/forms/widgets_view/option_field_helper.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/ticket_holder.dart';

class FormSession extends ChangeNotifier {
  final FormBundle form;
  final FormHolder formHolder;
  final GlobalKey<FormBuilderState> formKey;

  double totalPrice = 0.0;
  double contribution = 0;
  int totalTickets = 0;
  int totalProducts = 0;
  String? currencyCode;

  /// Visual-only meta-surcharge totals grouped by currency code. Never affect totalPrice.
  /// Empty when DepositFeature is off.
  Map<String, double> metaSurchargeSums = {};

  // Snapshot for restoring state if selection is cancelled
  List<FormTicketModel>? _ticketSnapshot;

  FormSession({
    required this.form,
    required this.formHolder,
    required this.formKey,
  });

  // Getter for UI components that need the list of currently selected seats
  List<BlueprintSeat> get currentSeats {
    final ticketHolder = formHolder.getTicket();
    if (ticketHolder == null) return [];
    return ticketHolder.tickets
        .where((t) => t.seat != null)
        .map((t) => t.seat!)
        .toList();
  }

  void startSeatSelection() {
    final ticketHolder = formHolder.getTicket();
    if (ticketHolder != null) {
      // Create a shallow copy of the list.
      // Note: FormTicketModel objects themselves are mutable, but we are primarily concerned
      // with the list composition here. If deep copy is needed, we'd need to implement it.
      // For now, assuming replacing the list reference in TicketHolder on restore is sufficient
      // Seat visual state is restored by the package controller if needed.
      // actually TicketHolder.updateTickets replaces the list.
      _ticketSnapshot = List.from(ticketHolder.tickets);
    }
  }

  void updateSeats(List<BlueprintSeat> seats) {
    final ticketHolder = formHolder.getTicket();
    if (ticketHolder != null) {
      ticketHolder.updateTickets(seats);
      recalculateTotals();
    }
  }

  int areaQuantity(String nodeId) =>
      formHolder
          .getTicket()
          ?.tickets
          .where((ticket) => ticket.blueprintAreaNodeId == nodeId)
          .length ??
      0;

  void setAreaQuantity(BlueprintAreaBinding binding, int quantity,
      {required int available, required ProductModel? product}) {
    final holder = formHolder.getTicket();
    if (holder == null || quantity < 0 || quantity > available)
      throw StateError('area_quantity_unavailable');
    if (quantity == 0) {
      holder.tickets = holder.tickets
          .where((ticket) => ticket.blueprintAreaNodeId != binding.nodeId)
          .toList();
      recalculateTotals();
      return;
    }
    if (product == null || product.id != binding.productId ||
        product.isHidden == true || !product.isAvailable || product.price == null) {
      throw StateError('area_product_unavailable');
    }
    final option = FormOptionProductModel(product.id.toString(), product.title ?? '',
        price: product.price!, currencyCode: product.currencyCode,
        maximum: product.maximum, orderedCount: product.orderedCount,
        isDynamicallyAvailable: product.isDynamicallyAvailable, data: product.data,
        buyerFields: product.buyerFields ?? const []);
    final existingField = [...holder.fields.whereType<OptionsFieldProductHolder>(),
      ...holder.offeredProductFields].firstWhereOrNull((field) => field.options.any(
        (entry) => entry.id.toString() == product.id.toString()));
    final field = existingField ?? OptionsFieldProductHolder(
        fieldType: FormMetadata.fieldTypeProductType,
        productOptions: [option], selectionType: OptionsFieldProductSelectionType.selectOne,
        id: -binding.productId, title: product.title ?? '', isRequired: false);
    final other = holder.tickets
        .where((ticket) => ticket.blueprintAreaNodeId != binding.nodeId)
        .toList();
    final existing = holder.tickets
        .where((ticket) => ticket.blueprintAreaNodeId == binding.nodeId)
        .toList();
    if (other.length + quantity > holder.maxTickets)
      throw StateError('max_tickets_reached');
    holder.tickets = [
      ...other,
      for (var index = 0; index < quantity; index++)
        index < existing.length
            ? existing[index]
            : FormTicketModel(
                ticketValues: [
                  for (final field in holder.fields)
                    if (field.fieldType != FormMetadata.fieldTypeSpot &&
                        field.id != existingField?.id)
                      field,
                  OptionsFieldProductHolder(
                      fieldType: field.fieldType,
                      value: option,
                      productOptions: field.options
                          .whereType<FormOptionProductModel>()
                          .toList(),
                      selectionType: field.selectionType,
                      id: field.id,
                      title: field.title ?? '',
                      isRequired: field.isRequired,
                      description: field.description),
                ],
                ticketKey: GlobalKey<FormBuilderState>(),
                blueprintAreaNodeId: binding.nodeId,
                productDefaults: {field.id: option})
    ];
    recalculateTotals();
  }

  void confirmSeatSelection() {
    _ticketSnapshot = null;
    recalculateTotals();
  }

  void cancelSeatSelection() {
    final ticketHolder = formHolder.getTicket();
    if (ticketHolder != null && _ticketSnapshot != null) {
      ticketHolder.tickets = _ticketSnapshot!;
      _ticketSnapshot = null;
      recalculateTotals();
    }
  }

  void recalculateTotals() {
    String? currencyC;
    totalPrice = 0.0;
    totalTickets = 0;
    totalProducts = 0;

    final bool depositOn =
        FeatureService.isFeatureEnabled(FeatureConstants.deposit);
    final Map<String, double> metaSums = {};
    void addMeta(FormOptionProductModel p, [int quantity = 1]) {
      if (!depositOn) return;
      final amount = p.metaSurchargeAmount;
      if (amount == null || amount == 0) return;
      // Surcharge doesn't share the product price currency by default.
      final curr = p.metaSurchargeCurrency ??
          OptionFieldHelper.defaultMetaSurchargeCurrency;
      metaSums.update(curr, (v) => v + amount * quantity, ifAbsent: () => amount * quantity);
    }

    for (var field in formHolder.fields) {
      if (field.fieldType == FormMetadata.fieldTypeProductType) {
        var selectedOption = field.getValue(formHolder.controller!.globalKey);
        if (selectedOption is FormOptionProductModel) {
          totalPrice += selectedOption.price;
          currencyC ??= selectedOption.currencyCode;
          addMeta(selectedOption);
        }
      }

      if (field is TicketHolder) {
        totalTickets = field.tickets.length;

        for (var s in field.tickets) {
          if (s.seat != null) {
            totalProducts++; // Should specific seats count as products? Original code did this.
            totalPrice += s.seat!.seat!.product!.price!;
            currencyC ??= s.seat!.seat!.product!.currencyCode;
          }
        }

        var tickets = FormHelper.getFieldData(formKey, field) ?? [];

        for (var ticketData in tickets) {
          for (var ticketField in ticketData[FormMetadata.metaFields]) {
            for (var fValue in ticketField.values) {
              if (fValue is FormOptionProductModel) {
                final quantity = ticketField['quantity'] as int? ?? 1;
                totalProducts += quantity;
                totalPrice += fValue.price * quantity;
                currencyC ??= fValue.currencyCode;
                addMeta(fValue, quantity);
              } else if (fValue is Iterable) {
                var products = List<FormOptionProductModel>.from(fValue);
                totalProducts += products.length;
                totalPrice +=
                    products.fold(0, (sum, product) => sum + product.price);
                currencyC ??= products.firstOrNull?.currencyCode;
                for (final p in products) {
                  addMeta(p);
                }
              }
            }
          }
        }
      }
    }
    final contributionField = formHolder.fields.firstWhereOrNull(
      (field) => field.fieldType == FormMetadata.fieldTypeContribution,
    );
    final controller = formHolder.controller!;
    final nextCurrency = currencyC ?? controller.currencyCode ?? 'CZK';
    final changedCurrency =
        controller.currencyCode != null && controller.currencyCode != nextCurrency;
    currencyCode = nextCurrency;
    controller.currencyCode = nextCurrency;
    controller.itemsSubtotal = totalPrice;
    var amount = contributionField?.getValue(formKey) as double? ?? 0;
    if (contributionField != null) {
      final options = ContributionOptions(
        contributionField.contributionSettings,
        (totalPrice * 100).round(),
        nextCurrency,
      );
      final input = formKey.currentState?.fields[contributionField.id.toString()];
      if (controller.usesContributionDefault(contributionField)) {
        controller.syncContributionDefault(contributionField, options);
        amount = contributionField.getValue(formKey) as double? ?? 0;
      } else if ((changedCurrency && input?.value != null) ||
          (!options.settings.allowCustom &&
              !options.accepts((amount * 100).round()))) {
        amount = 0;
        input?.didChange('');
      }
    }
    contribution = nextCurrency == 'CZK' && amount != amount.truncateToDouble()
        ? 0
        : amount;
    totalPrice += contribution;
    metaSurchargeSums = metaSums;

    notifyListeners();
  }
}
