import '../cancellation/cancellation_flow.dart';
import '../cancellation/cancellation_waitlist.dart';
import '../cancellation/cancellation_history.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'buyer_email_dialog.dart';
import 'customer_order_requests.dart';

import 'package:festapp_core/payments.dart';
import 'package:flutter/services.dart';
import 'package:easy_localization/easy_localization.dart';

import '../order_detail_strings.dart';
import '../orders_strings.dart';

import 'package:fstapp/components/email_delivery/email_delivery_status_help.dart';

import 'package:material_ui/material_ui.dart';
import 'package:file_saver/file_saver.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/services/launch_url_service.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:festapp_core/forms.dart';

import '../../_shared/async_download_button.dart';
import '../../_shared/common_strings.dart';
import '../../single_data_grid/data_grid_strings.dart';
import '../../single_data_grid/single_data_grid_header.dart';
import '../../email_delivery/email_delivery_history.dart';
import '../../email_delivery/order_email_issue.dart';
import '../../blueprint/seating_strings.dart';
import '../../forms/waitlist_commands.dart';
import '../../forms/waitlist_strings.dart';
import '../../forms/widgets_view/form_helper.dart';
import '../../forms/widgets_view/card_payment_status.dart';
import '../../features/feature_service.dart';
import '../../features/feature_constants.dart';
import '../models/order_admin_detail.dart';
import '../models/order_model.dart';
import '../order_detail_controller.dart';
import '../db_orders.dart';
import '../db_tickets.dart';
import 'order_email_repair_dialog.dart';
import 'order_history_dialog.dart';
import 'order_agreement_download_button.dart';
import 'transactions_dialog.dart';
import 'products_dialog.dart';
import 'order_product_buyer_answers_dialog.dart';
import '../models/order_data_product_model.dart';
import '../../forms/widgets_view/product_buyer_inputs.dart';
import 'order_admission_dialog.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;
import 'waitlist_order_detail.dart';
import 'order_places_view.dart';
import 'inline_order_field.dart';
import 'order_payment_summary.dart';
import 'order_customer_payment_details.dart';
import 'order_contribution_dialog.dart';


import 'order_detail_answers.dart';

class _CloseOrderDetailIntent extends Intent {
  const _CloseOrderDetailIntent();
}

const orderDetailTabs = [
  'overview',
  'tickets',
  'payments',
  'emails',
  'history',
];
List<String> get orderDetailTabLabels => [
  OrderDetailStrings.text('prehled'),
  OrderDetailStrings.text(
    FeatureService.usesTicketTerminology()
        ? 'vstupenky_a_mista'
        : 'applications_places',
  ),
  OrderDetailStrings.text('platby'),
  OrderDetailStrings.text('emaily'),
  OrderDetailStrings.text('historie'),
];

class OrderDetailView extends StatefulWidget {
  OrderDetailView({
    super.key,
    required this.controller,
    required this.tab,
    required this.onTab,
    required this.onClose,
    this.onEscape,
    required this.onChanged,
    this.onCancelled,
    this.onPrevious,
    this.onNext,
    this.outsideFilter = false,
    this.formCount = 1,
    this.messageId,
    this.ticketId,
    this.onTicket,
    this.onReveal,
    this.onOpenPlan,
  });
  final OrderDetailController controller;
  final String tab;
  final ValueChanged<String> onTab;
  final Future<void> Function() onClose;
  final Future<void> Function()? onEscape;
  final bool outsideFilter;
  final int formCount;
  final Future<void> Function() onChanged;
  final Future<void> Function(int)? onCancelled;
  final VoidCallback? onPrevious, onNext;
  final String? messageId;
  final int? ticketId;
  final ValueChanged<int?>? onTicket;
  final VoidCallback? onReveal;
  final void Function(int blueprintId, Set<String> nodeIds)? onOpenPlan;
  @override
  State<OrderDetailView> createState() => _OrderDetailViewState();
}

class _OrderDetailViewState extends State<OrderDetailView>
    with SingleTickerProviderStateMixin {
  final _visited = <int>{};
  late final TabController _tabController;

  int get _tabIndex {
    final index = orderDetailTabs.indexOf(widget.tab);
    return index < 0 ? 0 : index;
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: orderDetailTabs.length,
      vsync: this,
      initialIndex: _tabIndex,
    );
  }

  @override
  void didUpdateWidget(covariant OrderDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_tabController.index != _tabIndex) _tabController.index = _tabIndex;
  }

  bool _savingDrafts = false;
  bool _reviewingCancellation = false;
  String? _draftSaveError;
  int _revision = 0;
  final _placesKey = GlobalKey();
  final _ticketControllers = <int, ExpansibleController>{};
  final _ticketKeys = <int, GlobalKey>{};
  Set<int> _areaTickets = {};
  Set<int> _selectedTickets = {};
  @override
  void dispose() {
    _tabController.dispose();
    for (final controller in _ticketControllers.values) controller.dispose();
    super.dispose();
  }

  void _selectMapTickets(Set<int> ids) {
    if (ids.isEmpty) return;
    setState(() {
      _selectedTickets = Set.of(ids);
      _areaTickets = ids.length > 1 ? Set.of(ids) : {};
    });
    // Selection must not move the surrounding scroll view or its parent tabs.
  }

  bool _ticketSelected(int id) =>
      _selectedTickets.contains(id) ||
      (_selectedTickets.isEmpty && widget.ticketId == id);

  Widget _ticketPresentation(Map<String, dynamic> ticket, Widget child) {
    final theme = Theme.of(context);
    final selected = _ticketSelected(ticket['id'] as int);
    return Semantics(
      key: ValueKey('ticket-selection-${ticket['id']}'),
      selected: selected,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.colorScheme.primary.withValues(alpha: .045)
                : null,
            border: Border(
              bottom: BorderSide(
                color: selected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.outlineVariant,
              ),
            ),
          ),
          child: Material(
            color: Colors.transparent,
            child: Theme(
              data: theme.copyWith(
                hoverColor: theme.colorScheme.primary.withValues(alpha: .035),
                focusColor: theme.colorScheme.primary.withValues(alpha: .08),
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  OrderDetailController get c => widget.controller;
  OrderAdminDetail get d => c.detail!;
  Future<void> _refresh({bool afterCancellation = false}) async {
    final detail = c;
    final ok = await detail.load();
    if (!mounted || !identical(c, detail)) return;
    setState(() => _revision++);
    try {
      final onCancelled = widget.onCancelled;
      if (afterCancellation &&
          detail.detail?.model.state == OrderModel.stornoState &&
          onCancelled != null) {
        await onCancelled(detail.orderId);
      } else {
        await widget.onChanged();
      }
    } catch (_) {
      /* persisted command remains confirmed */
    }
    if (!ok) throw StateError('Confirmed operation; refresh unavailable');
  }

  Future<void> _refreshAfterCancellation({CancellationWaitlist? waitlist}) async {
    final detail = c;
    final affected = waitlist ?? CancellationWaitlist.detail(detail.detail);
    await _refresh(afterCancellation: true);
    if (!mounted || !identical(c, detail) || !detail.validContext) return;
    if (await affected.afterDetail(context, detail.detail) &&
        mounted && identical(c, detail)) {
      await ExceptionHandler.guardVoid(context, futureFunction: widget.onChanged);
    }
  }

  String money(dynamic value) => value == null
      ? OrderDetailStrings.text('nezname')
      : Utilities.formatPrice(
          context,
          num.parse(value.toString()).toDouble(),
          currencyCode: d.order['currency_code'] ?? 'CZK',
          decimalDigits: null,
        );
  Widget section(String title, Widget child) => Padding(
    padding: EdgeInsets.only(bottom: 24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        SizedBox(height: 10),
        child,
      ],
    ),
  );
  bool _visibleOrderPhone(FormFieldDefinition field) =>
      field.type == FormMetadata.fieldTypePhone &&
      field.isTicketField != true &&
      field.isHidden != true;

  String get _contactEmailLabel {
    final field = d.fields
        .where(
          (f) =>
              f.type == FormMetadata.fieldTypeEmail &&
              f.isTicketField != true &&
              f.isHidden != true,
        )
        .firstOrNull;
    final title = field?.title?.trim();
    return title != null && title.isNotEmpty && title.toLowerCase() != 'null'
        ? title
        : FormHelper.fieldTypeToLocale(FormMetadata.fieldTypeEmail);
  }

  String get _customerName =>
      [d.order['data']?['name'], d.order['data']?['surname']]
          .whereType<String>()
          .map((part) => part.trim())
          .where((part) => part.isNotEmpty)
          .join(' ');

  bool _remainingAnswer(FormFieldDefinition field) =>
      !_visibleOrderPhone(field) &&
      !(field.type == FormMetadata.fieldTypeEmail && field.isHidden != true);

  Widget _contact({bool recovery = false}) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_customerName.isNotEmpty) ...[
          SelectableText(
            _customerName,
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 12),
        ],
        if (!recovery)
          InlineOrderField(
            key: ValueKey(('contact-email', c.orderId)),
            label: _contactEmailLabel,
            value: d.order['data']?['email']?.toString() ?? '',
            displayValue:
                d.order['data']?['email']?.toString().isNotEmpty == true
                ? d.order['data']['email'].toString()
                : OrderDetailStrings.text('udaj_nebyl_uveden'),
            controller: c,
            textController: c.email,
            keyboardType: TextInputType.emailAddress,
            canEdit: () =>
                c.detail != null &&
                c.validContext &&
                !c.stale &&
                d.canWrite &&
                d.model.allows('edit'),
          ),
        if (!recovery && d.fields.any(_visibleOrderPhone))
          KeyedSubtree(
            key: const ValueKey('contact-phone-summary'),
            child: _answersView(includeField: _visibleOrderPhone),
          ),
        if (recovery)
          OrderEmailContactEditor(
            orderId: c.orderId,
            occasionId: c.occasionId,
            controller: c.contact,
            onChanged: widget.onChanged,
            canWrite: !c.stale && d.canWrite && d.model.allows('edit'),
            sourceMessageId: widget.messageId,
            showSaveOnlyAction: false,
          ),
      ],
    ),
  );
  Widget _financial() => OrderPaymentSummary(
    payment: d.payment,
    total: d.order['price'],
    currencyCode: d.order['currency_code'] ?? 'CZK',
    isCard: paymentConnectors.containsHosted(d.order['payment_method']),
    onOverdueTap: () => widget.onTab('payments'),
  );
  bool get _usesTicketTerminology => FeatureService.usesTicketTerminology();

  bool get _issuesTickets =>
      _usesTicketTerminology &&
      d.fields
              .where((f) => f.type == FormMetadata.fieldTypeTicket)
              .firstOrNull
              ?.isHidden !=
          true;

  bool get _singleApplication {
    final container = d.fields
        .where((f) => f.type == FormMetadata.fieldTypeTicket)
        .firstOrNull;
    final maximum =
        int.tryParse('${container?.data?[FormMetadata.maxTickets] ?? 1}') ?? 1;
    return !_usesTicketTerminology && maximum == 1 && d.tickets.length == 1;
  }

  bool _canEditProducts(Map<String, dynamic> ticket) =>
      !c.stale &&
      !c.busy &&
      d.canWrite &&
      d.model.allows('edit') &&
      ticket['batch'] == null &&
      ticket['state'] != 'used' &&
      ticket['state'] != 'storno' &&
      ticket['state'] != 'waitlisted' &&
      ticket['admission']?['reason'] != 'ADMISSION_DATA_AMBIGUOUS' &&
      !d.places.any(
        (p) => p['ticketId'] == ticket['id'] && p['problem'] != null,
      );

  Widget _editProductsButton(Map<String, dynamic> ticket) => TextButton.icon(
    icon: const Icon(Icons.edit_outlined, size: 18),
    label: Text(OrderDetailStrings.text('edit_products')),
    onPressed: () => ExceptionHandler.guard(
      context,
      futureFunction: () async {
        await showDialog<void>(
          context: context,
          builder: (_) => ProductsDialog(ticketId: ticket['id'] as int),
        );
        await _refresh();
      },
    ),
  );

  bool _canChangeAdmission(Map<String, dynamic>? ticket) =>
      !c.stale && !c.busy && !c.dirty && c.validContext && d.canWrite &&
      (ticket == null ? d.order['canAddAdmission'] == true : ticket['canMoveAdmission'] == true);

  Widget _admissionButton([Map<String, dynamic>? ticket]) {
    final key = ticket == null
        ? (_usesTicketTerminology ? 'add_ticket' : 'add_application')
        : (d.plans.isNotEmpty || d.places.any((p) => p['blueprintId'] != null) || d.json['form']?['blueprint'] != null
            ? 'move_admission' : 'change_admission_type');
    final title = OrderDetailStrings.text(key);
    return TextButton.icon(
      icon: Icon(ticket == null ? Icons.add : Icons.swap_horiz_outlined),
      label: Text(title),
      onPressed: () => ExceptionHandler.guardVoid(context, futureFunction: () async {
        final changed = await showDialog<bool>(
          context: context, barrierDismissible: false,
          builder: (_) => OrderAdmissionDialog(
            orderId: c.orderId, ticketId: ticket?['id'] as int?,
            ticketTerminology: _usesTicketTerminology, title: title,
            currency: d.order['currency_code'] ?? 'CZK',
            money: money, canWrite: () => mounted && _canChangeAdmission(ticket),
            rpc: (name, params) => Supabase.instance.client.rpc(name, params: params),
          ),
        );
        if (changed == true && mounted) await _refresh();
      }),
    );
  }

  String get _contentsCount {
    final entries = OrderDetailStrings.count(
      _usesTicketTerminology ? 'tickets_count' : 'applications_count',
      d.tickets.length,
    );
    // Capacity admissions do not imply an assigned seat on a floor plan.
    final hasSeatPlan =
        d.plans.isNotEmpty ||
        d.places.any((place) => place['blueprintId'] != null);
    if (!hasSeatPlan) return entries;
    final seats = d.places
        .where((place) => place['active'] == true && place['standing'] != true)
        .map((place) => '${place['blueprintId']}:${place['spotId']}')
        .toSet()
        .length;
    return '$entries · ${OrderDetailStrings.count('places_count', seats)}';
  }

  String? _waitlistEntryStatus(Map<String, dynamic> ticket) {
    if (ticket['state'] == 'waitlisted') {
      final lifecycle = ticket['waitlistLifecycle'] as String? ??
          _sharedWaitlistLifecycle();
      return switch (lifecycle) {
        OrderModel.offeredState => WaitlistStrings.text('awaitingOfferAcceptance'),
        OrderModel.offerDeclinedState ||
        OrderModel.offerExpiredState ||
        OrderModel.offerCancelledState => OrderModel.stateToLocale(lifecycle),
        'waiting' => OrderDetailStrings.text('ceka_na_misto'),
        _ => OrderDetailStrings.text('waitlist_status_unavailable'),
      };
    }
    if (d.model.isWaitlisted &&
        ticket['state'] == 'storno' &&
        ticket['ticket_symbol'] == null) {
      return OrderModel.stateToLocale(OrderModel.withdrawnState);
    }
    return null;
  }

  // Older backends only provide counts. An outcome covering every entry
  // can be displayed safely without guessing which entry it belongs to.
  String? _sharedWaitlistLifecycle() {
    final counts = d.model.waitlistSummary?.counts;
    if (counts == null) return null;
    for (final entry in counts.entries) {
      if (entry.value == d.tickets.length) return entry.key;
    }
    return null;
  }

  String _entryTitle(Map<String, dynamic> ticket) {
    final label = OrderDetailStrings.text(
      _usesTicketTerminology ? 'ticket' : 'application',
    );
    return ticket['ticket_symbol']?.toString() ?? '$label ${ticket['id']}';
  }

  Widget _waitlistEntryTile(Map<String, dynamic> ticket, String status) =>
      _ticketPresentation(
        ticket,
        ListTile(
          leading: Icon(
            _usesTicketTerminology
                ? Icons.confirmation_number_outlined
                : Icons.person_outline,
          ),
          title: Text(
            _entryTitle(ticket),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          subtitle: Text(status),
        ),
      );

  Widget? _waitlistEntryTileWithoutNotes(Map<String, dynamic> ticket) {
    final status = _waitlistEntryStatus(ticket);
    if (status == null || ticket['note'] != null || ticket['note_hidden'] != null) {
      return null;
    }
    return _waitlistEntryTile(ticket, status);
  }

  String? _admissionMessage(Map<String, dynamic> ticket) {
    if (_waitlistEntryStatus(ticket) != null) return null;
    final admission = ticket['admission'];
    final multiple = admission?['registrationCombination'] != true &&
        (admission?['spotCount'] as int? ?? 0) > 1;
    final reason = admission?['reason'] as String?;
    // In the worklist projection PRODUCT_MISMATCH means missing plan
    // coverage. A rejected seat assignment has its own command response.
    if (!multiple && reason == 'PRODUCT_MISMATCH') {
      return SeatingStrings.text('productCoverageMissing');
    }
    return reason == null && !multiple ? null :
        OrderDetailStrings.admissionReason(reason ?? 'ADMISSION_DATA_AMBIGUOUS', multiple: multiple);
  }

  Widget _orderedProduct(Map<String, dynamic> ticket, Map<String, dynamic> snapshot) {
    final product = OrderDataProductModel.fromJson(snapshot);
    final ticketId = ticket['id'] as int;
    final edit = c.busy || c.stale
        ? null
        : d.productBuyerEdit(ticketId, product.orderItemId);
    final price = Text(money(snapshot['price']));
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text(product.title ?? ''),
      subtitle: product.buyerAnswers.isEmpty
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final answer in product.buyerAnswers)
                  Text('${answer.label}: ${answer.displayValue}'),
              ],
            ),
      trailing: edit == null
          ? price
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                price,
                IconButton(
                  tooltip: productBuyerText('editAnswers'),
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => OrderProductBuyerAnswersDialog(
                      controller: c,
                      ticketId: ticketId,
                      edit: edit,
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _orderedProducts(Map<String, dynamic> ticket) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (_admissionMessage(ticket) case final message?) Text(message),
      for (final place in d.places.where((p) => p['ticketId'] == ticket['id'] &&
          p['problem'] == 'ADMISSION_DATA_AMBIGUOUS'))
        Text(OrderDetailStrings.recordedPlace(
            [place['groupTitle'],place['title']].whereType<String>().join(' · '))),
      if (detailRows(ticket['snapshot']?['products']).isEmpty)
        Text(OrderDetailStrings.text('products_missing')),
      for (final product in detailRows(ticket['snapshot']?['products']))
        _orderedProduct(ticket, product),
      if (_canEditProducts(ticket)) _editProductsButton(ticket),
      if (_canChangeAdmission(ticket)) _admissionButton(ticket),
    ],
  );

  Widget _contributionRow(Map contribution, {Widget? action}) {
    final theme = Theme.of(context);
    final title = contribution['title']?.toString().trim() ?? '';
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.only(top: 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant)),
      ),
      child: Row(
        children: [
          Icon(Icons.favorite_outline, color: theme.colorScheme.primary, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(title.isEmpty ? FormStrings.contribution : title),
                Text(money(contribution['amount']), style: theme.textTheme.titleSmall),
              ],
            ),
          ),
          if (action != null) action,
        ],
      ),
    );
  }

  Future<void> _editContribution() async {
    final edit = d.contributionEdit;
    if (edit == null || c.stale || c.busy || c.dirty || !c.validContext) return;
    final changed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => OrderContributionDialog(controller: c, edit: edit),
    );
    if (changed == true && mounted) await widget.onChanged();
  }

  Widget _contents() => Padding(
    padding: const EdgeInsets.only(bottom: 24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              OrderDetailStrings.text('contents'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(_contentsCount, style: Theme.of(context).textTheme.bodySmall),
            if (_canChangeAdmission(null)) _admissionButton(),
          ],
        ),
        const SizedBox(height: 10),
        if (d.tickets.isEmpty) Text(OrderDetailStrings.text('contents_empty')),
        for (final ticket in d.tickets)
          if (_waitlistEntryStatus(ticket) case final status?)
            if (_singleApplication)
              Text(status)
            else
              _waitlistEntryTile(ticket, status)
          else if (_singleApplication)
            _orderedProducts(ticket)
          else
            _ticketPresentation(
              ticket,
              ExpansionTile(
                key: PageStorageKey((
                  'overview-ticket',
                  c.orderId,
                  ticket['id'],
                )),
                shape: const Border(),
                collapsedShape: const Border(),
                initiallyExpanded: ticket['id'] == d.tickets.first['id'],
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(left: 16, bottom: 8),
                leading: Icon(
                  _usesTicketTerminology
                      ? Icons.confirmation_number_outlined
                      : Icons.assignment_outlined,
                ),
                title: Text(
                  _entryTitle(ticket),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                children: [_orderedProducts(ticket)],
              ),
            ),
        if (d.model.data?['contribution'] case final Map contribution
            when d.model.state != OrderModel.stornoState)
          _contributionRow(
            contribution,
            action: d.contributionEdit != null
                ? IconButton(
                    tooltip: OrderDetailStrings.text('edit_contribution'),
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: c.stale || c.busy || c.dirty || !c.validContext
                        ? null
                        : _editContribution,
                  )
                : null,
          ),
      ],
    ),
  );

  OrderDetailAnswers _answersView({bool Function(FormFieldDefinition)? includeField}) =>
      OrderDetailAnswers(
        detail: d,
        includeField: includeField ?? _remainingAnswer,
        controller: c,
        canEdit: () => c.canEditResponses,
      );

  Future<void> _saveAllDrafts() async {
    if (c.busy || c.stale || _savingDrafts) return;
    final pendingCount = c.dirtyDraftCount;
    setState(() {
      _savingDrafts = true;
      _draftSaveError = null;
    });
    try {
      await c.saveDrafts();
      if (mounted) setState(() => _revision++);
      try {
        await widget.onChanged();
      } catch (_) {}
    } catch (error) {
      if (mounted)
        setState(() {
          final message = error is StateError
              ? error.message.toString()
              : OrderDetailStrings.text('responses_unavailable');
          _revision++;
          _draftSaveError = c.dirtyDraftCount == 0 && pendingCount > 0
              ? OrderDetailStrings.text('changes_saved_refresh_failed')
              : pendingCount > c.dirtyDraftCount
              ? '${OrderDetailStrings.text('changes_partially_saved')} $message'
              : message;
        });
      // Confirmed fields are already clean; remaining drafts keep their input.
      try {
        await widget.onChanged();
      } catch (_) {}
    } finally {
      if (mounted) setState(() => _savingDrafts = false);
    }
  }

  Widget _draftActions() => Material(
    color: Theme.of(context).colorScheme.surfaceContainerLow,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              FilledButton.icon(
                onPressed:
                    c.busy || c.stale || _savingDrafts || c.dirtyDraftCount == 0
                    ? null
                    : _saveAllDrafts,
                icon: _savingDrafts
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined, size: 18),
                label: Text(CommonStrings.saveChanges),
              ),
              TextButton(
                onPressed: c.busy || _savingDrafts
                    ? null
                    : () {
                        c.discardDraft();
                        setState(() => _draftSaveError = null);
                      },
                child: Text(DataGridStrings.discardChanges),
              ),
            ],
          ),
          if (_draftSaveError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _draftSaveError!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    ),
  );

  Widget _overview() {
    final issues = OrderEmailIssue.fromSummary(d.emailSummary);
    final answers = _answersView();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _financial(),
        CustomerOrderRequests(
          requests: (d.json['customerRequests'] as List? ?? const [])
              .map((r) => Map<String, dynamic>.from(r as Map))
              .toList(),
          canWrite: d.canWrite,
          onChanged: _refreshAfterCancellation,
        ),
        for (final issue in issues.take(2))
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.mark_email_unread_outlined),
            title: Text(issue.description),
            onTap: () => widget.onTab('emails'),
          ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.formCount > 1)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Text(
                    '${OrderDetailStrings.text('source_form')}: ${d.json['form']?['title'] ?? OrderDetailStrings.text('form_field')} · #${d.json['form']?['id'] ?? d.order['form_id'] ?? '-'}',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
              _contact(),
              if (d.model.toCustomerNote().trim().isNotEmpty)
                section(
                  OrderDetailStrings.text('poznamka_zakaznika'),
                  SelectableText(d.model.toCustomerNote()),
                ),
              InlineOrderField(
                key: ValueKey(('hidden-note', c.orderId)),
                label: 'OrderGridColumns.hiddenNote'.tr(),
                alwaysEditable: true,
                value: d.order['note_hidden']?.toString() ?? '',
                displayValue:
                    d.order['note_hidden']?.toString().isNotEmpty == true
                    ? d.order['note_hidden'].toString()
                    : OrderDetailStrings.text('bez_poznamky'),
                controller: c,
                multiline: true,
                canEdit: () =>
                    c.detail != null &&
                    c.validContext &&
                    !c.stale &&
                    d.canWrite &&
                    d.model.allows('note'),
                onSave: (value) async {
                  if (!c.validContext ||
                      c.stale ||
                      !d.canWrite ||
                      !d.model.allows('note'))
                    throw StateError(
                      OrderDetailStrings.text('responses_unavailable'),
                    );
                  await DbOrders.updateOrderNoteHidden(c.orderId, value);
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 28),
        _contents(),
        if (answers.hasFields)
          ExpansionTile(
            key: PageStorageKey(('order-answers', c.orderId)),
            shape: const Border(),
            collapsedShape: const Border(),
            initiallyExpanded: true,
            tilePadding: EdgeInsets.zero,
            title: Text(OrderDetailStrings.text('udaje_z_formulare')),
            children: [
              KeyedSubtree(
                key: const PageStorageKey('answers-content'),
                child: answers,
              ),
            ],
          ),
      ],
    );
  }

  Widget _tickets() => LayoutBuilder(
    builder: (context, constraints) {
      final sideBySide = constraints.maxWidth >= 1000;
      final map = OrderPlacesView(
        key: _placesKey,
        controller: c,
        ticketId: _selectedTickets.length == 1
            ? _selectedTickets.single
            : widget.ticketId,
        onTicket: widget.onTicket,
        onMapTickets: _selectMapTickets,
        onOpenPlan: widget.onOpenPlan,
      );
      return Flex(
        direction: sideBySide ? Axis.horizontal : Axis.vertical,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sideBySide)
            Expanded(child: map)
          else
            SizedBox(width: constraints.maxWidth, child: map),
          if (sideBySide)
            const SizedBox(width: 24)
          else
            const SizedBox(height: 20),
          if (sideBySide)
            Expanded(child: _ticketList())
          else
            SizedBox(width: constraints.maxWidth, child: _ticketList()),
        ],
      );
    },
  );

  Widget _ticketList() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        OrderDetailStrings.count(
          _usesTicketTerminology ? 'tickets_count' : 'applications_count',
          d.tickets.length,
        ),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      if (_areaTickets.isNotEmpty ||
          _selectedTickets.isNotEmpty ||
          widget.ticketId != null)
        TextButton(
          onPressed: () {
            setState(() {
              _areaTickets = {};
              _selectedTickets = {};
            });
            widget.onTicket?.call(null);
          },
          child: Text(OrderDetailStrings.text('all_entries')),
        ),
      for (final ticket in d.tickets.where(
        (t) => _areaTickets.isEmpty || _areaTickets.contains(t['id']),
      ))
        KeyedSubtree(
          key: PageStorageKey(('order-ticket', c.orderId, ticket['id'])),
          child: _waitlistEntryTileWithoutNotes(ticket) ?? _ticketPresentation(
            ticket,
            ExpansionTile(
              key: _ticketKeys.putIfAbsent(
                ticket['id'] as int,
                () => GlobalKey(),
              ),
              controller: _ticketControllers.putIfAbsent(
                ticket['id'] as int,
                () => ExpansibleController(),
              ),
              initiallyExpanded:
                  _singleApplication || _ticketSelected(ticket['id'] as int),
              onExpansionChanged: (expanded) {
                final id = ticket['id'] as int;
                if (expanded && !_selectedTickets.contains(id)) {
                  setState(() => _selectedTickets = {id});
                  widget.onTicket?.call(id);
                }
              },
              backgroundColor: Colors.transparent,
              collapsedBackgroundColor: Colors.transparent,
              shape: const Border(),
              collapsedShape: const Border(),
              childrenPadding: const EdgeInsets.fromLTRB(12, 4, 12, 18),
              tilePadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 4,
              ),
              leading: Icon(
                _usesTicketTerminology
                    ? Icons.confirmation_number_outlined
                    : Icons.person_outline,
                color: _ticketSelected(ticket['id'] as int)
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).colorScheme.onSurfaceVariant,
                semanticLabel: _ticketSelected(ticket['id'] as int)
                    ? OrderDetailStrings.text('selected_entry')
                    : null,
              ),
              title: Text(
                _entryTitle(ticket),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              subtitle: Text(
                [
                  _waitlistEntryStatus(ticket) ??
                      OrderDetailStrings.text(switch (ticket['state']) {
                        'used' => 'pouzita',
                        'storno' => 'zrusena',
                        _ =>
                          _usesTicketTerminology
                              ? 'dosud_nepouzita'
                              : 'application_active',
                      }),
                  if (ticket['batch'] != null)
                    OrderDetailStrings.text('tistena_davka'),
                  _admissionMessage(ticket),
                ].whereType<String>().join(' · '),
              ),
              children: [
                Column(
                  key: const PageStorageKey('ticket-content'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final product in detailRows(
                      ticket['snapshot']?['products'],
                    ))
                      _orderedProduct(ticket, product),
                    if (_waitlistEntryStatus(ticket) == null &&
                        (_issuesTickets || d.plans.isNotEmpty) &&
                        !d.places.any(
                          (p) =>
                              p['ticketId'] == ticket['id'] &&
                              (p['active'] == true || p['problem'] != null),
                        ))
                      Text(OrderDetailStrings.text('place_none')),
                    if (ticket['note'] != null)
                      SelectableText('${ticket['note']}'),
                    if (ticket['note_hidden'] != null)
                      SelectableText(
                        '${OrderDetailStrings.text('interni_poznamka')}: ${ticket['note_hidden']}',
                      ),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (_issuesTickets &&
                            const [
                              'paid',
                              'sent',
                              'used',
                            ].contains(ticket['state']) &&
                            ticket['batch'] == null)
                          AsyncDownloadButton(
                            key: ValueKey(('ticket-pdf', ticket['id'])),
                            label: OrderDetailStrings.text('stahnout_pdf'),
                            loadingLabel: OrdersStrings.generatingPdf,
                            onDownload: () async {
                              final bytes = await DbTickets.downloadTicketPdf(
                                ticket['id'] as int,
                              );
                              if (bytes == null)
                                throw StateError('PDF unavailable');
                              await FileSaver.instance.saveFile(
                                name: 'vstupenka-${ticket['ticket_symbol']}',
                                bytes: bytes,
                                fileExtension: 'pdf',
                                mimeType: MimeType.pdf,
                              );
                            },
                          ),
                        if (d.canWrite &&
                            d.model.allows('cancel') &&
                            ticket['state'] != 'used' &&
                            ticket['state'] != 'storno' &&
                            ticket['batch'] == null)
                          TextButton(
                            onPressed: () => ExceptionHandler.guard(
                              context,
                              futureFunction: () => _reviewCancellation(
                                tickets: [ticket['id'] as int],
                                items: [
                                  ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: Text(ticket['ticket_symbol']?.toString() ?? '#${ticket['id']}'),
                                  ),
                                ],
                                cancelWithoutPolicy: () async {
                                  await DbTickets.stornoTickets([ticket['id'] as int]);
                                },
                              ),
                            ),
                            child: Text(
                              OrderDetailStrings.text(
                                _usesTicketTerminology
                                    ? 'cancel_ticket'
                                    : 'cancel_application',
                              ),
                            ),
                          ),
                        if (_canEditProducts(ticket))
                          _editProductsButton(ticket),
                        if (_canChangeAdmission(ticket)) _admissionButton(ticket),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
    ],
  );
  Widget _payments() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      OrderPaymentOverdueNotice(
        showDetails: d.bankPaymentDetails.isEmpty,
        payment: d.payment,
        currencyCode: d.order['currency_code'] ?? 'CZK',
        isCard: paymentConnectors.containsHosted(d.order['payment_method']),
      ),
      if (paymentConnectors.containsHosted(d.order['payment_method']))
        CardPaymentStatus(payment: d.payment, onRefresh: () => c.load()),
      if (d.payment['status'] == 'unknown')
        Text(OrderDetailStrings.text('platebni_stav_nelze_spolehlive_urcit')),
      OrderCustomerPaymentDetails(
        details: d.bankPaymentDetails,
        payment: d.payment,
        currencyCode: d.order['currency_code'] ?? 'CZK',
      ),
      OrderPaymentsContent(
        showPaymentReference: d.bankPaymentDetails['reference'] == null,
        key: ValueKey('payments-$_revision'),
        orderId: c.orderId,
        orderSymbol: d.model.orderSymbol,
        unitId: RightsService.currentUnit()?.id,
        onChanged: _refresh,
      ),
    ],
  );
  Widget _emails() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      BuyerEmailAction(occasionId: c.occasionId),
      _contact(recovery: true),
      EmailDeliveryHistory(
        key: ValueKey('email-$_revision'),
        occasionId: c.occasionId,
        orderId: c.orderId,
        messageId: widget.messageId,
        embedded: true,
        compact: true,
      ),
      SizedBox(height: 16),
      Text(
        OrderDetailStrings.text(
          'doruceni_postovnimu_serveru_neoveruje_totoznost_ani_precteni_otevreni_a_kliknuti_mohou_vzniknout_automaticky',
        ),
      ),
      Row(
        children: [
          EmailDeliveryStatusHelp(
            label: OrderDetailStrings.text('vyznam_stavu_a_diagnostiky'),
            message: OrderDetailStrings.text('email_status_help'),
            note: OrderDetailStrings.text(
              'doruceni_postovnimu_serveru_neoveruje_totoznost_ani_precteni_otevreni_a_kliknuti_mohou_vzniknout_automaticky',
            ),
          ),
          Flexible(
            child: Text(
              OrderDetailStrings.text('vyznam_stavu_a_diagnostiky'),
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
        ],
      ),
    ],
  );
  Future<void> _more(String action) async {
    if (action == 'overview') {
      await LaunchUrlService.openExternalUrlFrom(
        () => WaitlistCommands().adminOverviewUrl(c.orderId),
      );
      return;
    }
    if (action == 'waitlist') {
      await showDialog<void>(
        context: context,
        builder: (_) =>
            WaitlistOrderDetail(order: d.model, onChanged: _refresh),
      );
      return;
    }
    final order = c.orderId;
    await _reviewCancellation(
      items: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(d.model.orderSymbol ?? '#$order'),
        ),
      ],
      cancelWithoutPolicy: () => DbOrders.stornoOrder(order),
    );
  }

  Future<void> _reviewCancellation({
    required List<Widget> items,
    required Future<void> Function() cancelWithoutPolicy,
    List<int>? tickets,
  }) async {
    final detail = c;
    bool available() {
      if (!mounted || !identical(c, detail) || !detail.validContext ||
          detail.busy || detail.stale) return false;
      final order = detail.detail;
      return order != null && order.canWrite && order.model.allows('cancel');
    }

    if (_reviewingCancellation || !available()) return;
    final waitlist = CancellationWaitlist.detail(detail.detail, ticketIds: tickets);
    _reviewingCancellation = true;
    try {
      final changed = await CancellationFlow().reviewOrder(
        context,
        detail.orderId,
        label: detail.detail?.model.orderSymbol,
        tickets: tickets,
        items: items,
        canContinue: available,
        cancelWithoutPolicy: () async {
          detail.setBusy(true);
          try {
            await cancelWithoutPolicy();
            return true;
          } finally {
            detail.setBusy(false);
          }
        },
      );
      if (changed && mounted && identical(c, detail)) {
        await _refreshAfterCancellation(waitlist: waitlist);
      }
    } finally {
      _reviewingCancellation = false;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      if (c.loading) return Center(child: CircularProgressIndicator());
      if (c.detail == null)
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                c.error ?? OrderDetailStrings.text('objednavka_neni_dostupna'),
              ),
              TextButton(
                onPressed: () => c.load(),
                child: Text(OrderDetailStrings.text('obnovit')),
              ),
              TextButton(
                onPressed: widget.onClose,
                child: Text(OrderDetailStrings.text('zpet_na_objednavky')),
              ),
            ],
          ),
        );
      var index = orderDetailTabs.indexOf(widget.tab);
      if (index < 0) index = 0;
      _visited.add(index);
      return Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
              _CloseOrderDetailIntent(),
        },
        child: Actions(
          actions: {
            _CloseOrderDetailIntent: CallbackAction<_CloseOrderDetailIntent>(
              onInvoke: (_) =>
                  c.busy ? null : (widget.onEscape ?? widget.onClose)(),
            ),
          },
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            child: SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 8, 8),
                    child: LayoutBuilder(
                      builder: (context, headerConstraints) {
                        final color = Color.alphaBlend(
                          OrderModel.singleDataGridStateToColor(
                            d.model.displayState ?? '',
                          ),
                          SingleDataGridHeader.defaultTrinaGridConfiguration(
                            context,
                            Localizations.localeOf(context).languageCode,
                          ).style.gridBackgroundColor,
                        );
                        // Use whichever of black and white has higher contrast.
                        final labelColor = color.computeLuminance() > 0.179
                            ? Colors.black
                            : Colors.white;
                        final navigation = Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                              tooltip: OrderDetailStrings.text(
                                'predchozi_objednavka',
                              ),
                              onPressed: c.busy ? null : widget.onPrevious,
                              icon: const Icon(Icons.chevron_left),
                            ),
                            IconButton(
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                              tooltip: OrderDetailStrings.text(
                                'dalsi_objednavka',
                              ),
                              onPressed: c.busy ? null : widget.onNext,
                              icon: const Icon(Icons.chevron_right),
                            ),
                          ],
                        );
                        final showAgreement =
                            c.validContext &&
                            d.canWrite &&
                            FeatureService.isFeatureEnabled(
                              FeatureConstants.contract,
                            );
                        final moreActions = PopupMenuButton<String>(
                          tooltip: OrderDetailStrings.text('dalsi_akce'),
                          enabled: !c.busy,
                          onSelected: _more,
                          itemBuilder: (_) => [
                            if (d.model.isWaitlisted)
                              PopupMenuItem(
                                value: 'waitlist',
                                child: Text(
                                  OrderDetailStrings.text(
                                    'sprava_cekaci_listiny',
                                  ),
                                ),
                              ),
                          ],
                        );
                        final customerOverview = IconButton(
                          constraints: const BoxConstraints(
                            minWidth: 44,
                            minHeight: 44,
                          ),
                          tooltip: OrderDetailStrings.text(
                            'zakaznicky_prehled',
                          ),
                          onPressed: c.busy
                              ? null
                              : () => ExceptionHandler.guard(
                                  context,
                                  futureFunction: () => _more('overview'),
                                ),
                          padding: EdgeInsets.zero,
                          alignment: Alignment.center,
                          icon: const Icon(Icons.open_in_new, size: 16),
                        );
                        final orderLinks = [
                          customerOverview,
                          if (showAgreement)
                            OrderAgreementDownloadButton(
                              key: ValueKey(c.orderId),
                              orderId: c.orderId,
                              orderSymbol: d.model.orderSymbol,
                              enabled: !c.busy && !c.stale,
                            ),
                        ];
                        final closeAction = IconButton(
                          constraints: const BoxConstraints(
                            minWidth: 44,
                            minHeight: 44,
                          ),
                          tooltip: OrderDetailStrings.text(
                            'zpet_na_objednavky',
                          ),
                          onPressed: c.busy ? null : widget.onClose,
                          icon: const Icon(Icons.close),
                        );
                        final titleStyle = Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(fontWeight: FontWeight.bold);
                        final compact = headerConstraints.maxWidth < 520;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (compact) ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      OrderDetailStrings.text('order'),
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium,
                                    ),
                                  ),
                                  navigation,
                                  closeAction,
                                ],
                              ),
                              Row(
                                children: [
                                  Flexible(
                                    child: SelectableText(
                                      d.model.orderSymbol ?? '${c.orderId}',
                                      style: titleStyle,
                                    ),
                                  ),
                                  ...orderLinks,
                                ],
                              ),
                            ] else
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Flexible(
                                          child: SelectableText(
                                            '${OrderDetailStrings.text('order')} ${d.model.orderSymbol ?? c.orderId}',
                                            style: titleStyle,
                                          ),
                                        ),
                                        ...orderLinks,
                                      ],
                                    ),
                                  ),
                                  navigation,
                                  closeAction,
                                ],
                              ),
                            const SizedBox(height: 4),
                            SizedBox(
                              width: double.infinity,
                              child: Wrap(
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 12,
                                runSpacing: 4,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: color,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      d.model.stateLabel,
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelLarge
                                          ?.copyWith(color: labelColor),
                                    ),
                                  ),
                                  if ((d.canWrite &&
                                          d.model.allows('cancel')) ||
                                      d.model.isWaitlisted)
                                    Wrap(
                                      alignment: WrapAlignment.end,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      spacing: 4,
                                      runSpacing: 4,
                                      children: [
                                        if (d.canWrite &&
                                            d.model.allows('cancel'))
                                          TextButton.icon(
                                            icon: const Icon(
                                              Icons.cancel_outlined,
                                              size: 18,
                                            ),
                                            label: Text(
                                              OrderDetailStrings.text(
                                                'zrusit_objednavku',
                                              ),
                                            ),
                                            style: TextButton.styleFrom(
                                              foregroundColor: Theme.of(context)
                                                  .colorScheme
                                                  .error,
                                            ),
                                            onPressed: c.busy || c.stale
                                                ? null
                                                : () => ExceptionHandler.guard(
                                                    context,
                                                    futureFunction: () =>
                                                        _more('cancel'),
                                                  ),
                                          ),
                                        if (d.model.isWaitlisted) moreActions,
                                      ],
                                    ),
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  if (widget.outsideFilter)
                    Padding(
                      padding: EdgeInsets.all(8),
                      child: Text(
                        OrderDetailStrings.text(
                          'tato_objednavka_neodpovida_aktualnim_filtrum',
                        ),
                      ),
                    ),
                  if (widget.outsideFilter && widget.onReveal != null)
                    TextButton(
                      onPressed: widget.onReveal,
                      child: Text(OrderDetailStrings.text('reveal_row')),
                    ),
                  if (c.stale)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            c.error ??
                                OrderDetailStrings.text(
                                  'udaje_nejsou_aktualni',
                                ),
                          ),
                        ),
                        TextButton(
                          onPressed: () => c.load(),
                          child: Text(OrderDetailStrings.text('obnovit')),
                        ),
                      ],
                    ),
                  TabBar(
                    controller: _tabController,
                    isScrollable: true,
                    tabAlignment: TabAlignment.start,
                    onTap: (i) => widget.onTab(orderDetailTabs[i]),
                    tabs: [
                      for (var i = 0; i < orderDetailTabs.length; i++)
                        Tab(
                          text: i == 1
                              ? OrderDetailStrings.text(
                                  _usesTicketTerminology
                                      ? 'vstupenky_a_mista'
                                      : 'applications_places',
                                )
                              : orderDetailTabLabels[i],
                        ),
                    ],
                  ),
                  Expanded(
                    child: IndexedStack(
                      index: index,
                      children: [
                        for (var i = 0; i < 5; i++)
                          _visited.contains(i)
                              ? SingleChildScrollView(
                                  // Expansion tiles below this scroller own distinct PageStorageKeys.
                                  key: PageStorageKey('order-${c.orderId}-$i'),
                                  padding: EdgeInsets.all(20),
                                  child: switch (i) {
                                    0 => _overview(),
                                    1 => _tickets(),
                                    2 => Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        _payments(),
                                        CancellationHistory(
                                          key: ValueKey('settlement-${c.orderId}-$_revision'),
                                          order: c.orderId,
                                          canOfferManual: d.model.allows('cancel'),
                                          orderCancelled: d.model.state == OrderModel.stornoState,
                                          canEdit: d.canWrite && !c.stale,
                                          onChanged: _refreshAfterCancellation,
                                        ),
                                      ],
                                    ),
                                    3 => _emails(),
                                    _ => OrderHistoryContent(
                                      key: ValueKey('history-$_revision'),
                                      orderId: c.orderId,
                                    ),
                                  },
                                )
                              : SizedBox.shrink(),
                      ],
                    ),
                  ),
                  if (c.dirtyDraftCount > 0 ||
                      _savingDrafts ||
                      _draftSaveError != null)
                    _draftActions(),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
