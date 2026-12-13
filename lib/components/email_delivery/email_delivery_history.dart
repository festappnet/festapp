import 'dart:async';

import 'package:fstapp/services/locale_date_time.dart';
import 'package:fstapp/components/notification_center/notification_detail_target.dart';
import 'package:fstapp/components/notification_center/notification_center_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/eshop/eshop_columns.dart';
import 'package:fstapp/components/eshop/views/order_state_display.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/components/eshop/orders_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:trina_grid/trina_grid.dart';

import 'email_delivery_model.dart';
import 'email_delivery_strings.dart';

class EmailDeliveryHistory extends StatefulWidget {
  final int? occasionId;
  final int? organizationId;
  final String? userId;
  final bool embedded;
  final bool compact;
  final int? orderId;
  final String? messageId;
  final String? campaignId;
  final Duration refreshInterval;
  final Future<dynamic> Function(String, Map<String, dynamic>)? read;
  const EmailDeliveryHistory({
    super.key,
    this.occasionId,
    this.messageId,
    this.campaignId,
    this.refreshInterval = const Duration(seconds: 30),
    this.orderId,
    this.organizationId,
    this.userId,
    this.embedded = false,
    this.compact = false,
    this.read,
  }) : assert(campaignId == null || read != null);
  @override
  State<EmailDeliveryHistory> createState() => _EmailDeliveryHistoryState();
}

class _EmailDeliveryHistoryState extends State<EmailDeliveryHistory> {
  static const _reportStates = [
    'waiting',
    'pending',
    'retry_wait',
    'preparing',
    'sending',
    'accepted',
    'delivery',
    'delay',
    'open',
    'click',
    'bounce',
    'complaint',
    'reject',
    'rendering_failure',
    'post_action_failed',
    'blocked',
    'dead',
    'unknown',
    'suppressed',
    'cancelled',
    'skipped',
    'unavailable',
  ];
  Timer? _pollTimer;
  Timer? _searchTimer;
  final _cursors = <String?>[null];
  String? _next;
  String? _state;
  String _search = '';
  bool _loadingPage = false;
  bool _backgroundRefresh = false;
  bool get _campaign => widget.campaignId != null;

  void _schedulePoll() {
    _pollTimer?.cancel();
    if (!_campaign) return;
    _pollTimer = Timer(widget.refreshInterval, () async {
      final controller = _controller;
      try {
        if (controller != null && ModalRoute.of(context)?.isCurrent != false) {
          _backgroundRefresh = true;
          await controller.reloadIfClean(
            canApply: () => mounted && identical(controller, _controller),
          );
        }
      } catch (_) {
        // Leave the last successful page visible on transient failures.
      } finally {
        _backgroundRefresh = false;
        if (mounted) _schedulePoll();
      }
    });
  }

  Future<List<EmailDeliveryModel>> _loadCampaignPage(int generation) async {
    if (generation != _generation) return [];
    final page = await _read(
      'deliveryPage',
      params: {
        'campaignId': widget.campaignId,
        'limit': 50,
        'afterId': ?_cursors.last,
        'state': ?_state,
        if (_search.isNotEmpty) 'search': _search,
      },
    );
    if (!mounted || generation != _generation) return [];
    if (page is! Map || page['rows'] is! List) {
      throw const FormatException('Invalid campaign delivery page');
    }
    final rows = (page['rows'] as List)
        .map(
          (row) => EmailDeliveryModel.fromJson(
            Map<String, dynamic>.from(row as Map),
          ),
        )
        .toList();
    setState(() {
      _next = page['next'] as String?;
      _loadingPage = false;
    });
    return rows;
  }

  void _changePage(VoidCallback change) {
    setState(() {
      change();
      _next = null;
      _loadingPage = true;
      _controller = _createController();
    });
    _schedulePoll();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _searchTimer?.cancel();
    super.dispose();
  }

  bool _organizationScope = false;
  String? _openedTarget;
  void _openTarget() {
    final target = widget.messageId;
    if (target == null) {
      _openedTarget = null;
      return;
    }
    if (_openedTarget == target) return;
    _openedTarget = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openScopedTarget(target);
    });
  }

  Future<void> _openScopedTarget(String target) async {
    final generation = _generation;
    try {
      final rows = await EmailDeliveryModel.loadHistory(
        (name, params) => _read(name, params: params),
        {
          'p_occasion': widget.occasionId,
          'p_organization': widget.organizationId,
          'p_order': widget.orderId,
          'p_user': widget.userId,
        },
      );
      if (!mounted || generation != _generation || target != widget.messageId)
        return;
      if (rows.any((row) => row.messageId == target)) {
        await _detail(target);
        if (mounted && target == widget.messageId)
          await clearNotificationDetailTarget(context, 'messageId', target);
        return;
      }
    } catch (_) {
      /* Use the same unavailable result for revoked and deleted targets. */
    }
    if (mounted && generation == _generation && target == widget.messageId) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(NotificationCenterStrings.text('unavailable'))),
      );
    }
  }

  int _generation = 0;
  SingleDataGridController<EmailDeliveryModel>? _controller;
  Future<dynamic> _read(String name, {required Map<String, dynamic> params}) =>
      widget.read?.call(name, params) ??
      Supabase.instance.client.rpc(name, params: params);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.compact) {
      if (_controller == null) {
        _controller = _createController();
        _schedulePoll();
      }
      _openTarget();
    }
  }

  @override
  void didUpdateWidget(covariant EmailDeliveryHistory oldWidget) {
    super.didUpdateWidget(oldWidget);
    _openTarget();
    if (oldWidget.occasionId != widget.occasionId ||
        oldWidget.organizationId != widget.organizationId ||
        oldWidget.orderId != widget.orderId ||
        oldWidget.userId != widget.userId ||
        oldWidget.campaignId != widget.campaignId ||
        oldWidget.read != widget.read) {
      _organizationScope = false;
      _cursors
        ..clear()
        ..add(null);
      _controller = _createController();
      _schedulePoll();
    }
  }

  SingleDataGridController<EmailDeliveryModel> _createController() {
    final generation = ++_generation;
    final params = <String, dynamic>{
      'p_occasion': _organizationScope ? null : widget.occasionId,
      'p_organization': widget.organizationId,
      'p_order': widget.orderId,
      'p_user': widget.userId,
    };
    final read =
        widget.read ??
        (String name, Map<String, dynamic> args) async =>
            Supabase.instance.client.rpc(name, params: args);
    return SingleDataGridController<EmailDeliveryModel>(
      context: context,
      loadData: () async {
        if (_campaign && _backgroundRefresh) {
          return _loadCampaignPage(generation);
        }
        final result = await ExceptionHandler.guard(
          context,
          futureFunction: () async {
            return _campaign
                ? _loadCampaignPage(generation)
                : EmailDeliveryModel.loadHistory(read, params);
          },
        );
        if (_campaign &&
            result == null &&
            mounted &&
            generation == _generation) {
          setState(() => _loadingPage = false);
        }
        return result ?? <EmailDeliveryModel>[];
      },
      fromPlutoJson: EmailDeliveryModel.fromPlutoJson,
      idColumn: 'id',
      firstColumnType: DataGridFirstColumn.none,
      actionsExtended: DataGridActionsController(
        isAddActionPossible: () => false,
        areAllActionsEnabled: () => false,
      ),
      headerChildren: [
        if (!_campaign)
          DataGridAction(
            name: CommonStrings.update,
            action: (controller, [originalAction]) => controller.reloadData(),
          ),
      ],
      columns: [
        TrinaColumn(
          title: OrdersStrings.gridId,
          field: 'id',
          hide: true,
          readOnly: true,
          type: _campaign ? TrinaColumnType.text() : TrinaColumnType.number(),
        ),
        if (_campaign)
          TrinaColumn(
            title: OrdersStrings.gridEmail,
            field: 'recipient',
            readOnly: true,
            width: 250,
            type: TrinaColumnType.text(),
          )
        else
          EshopColumns.orderSymbolColumn(),
        TrinaColumn(
          title: CommonStrings.date,
          field: 'created_at',
          formatter: (value) => LocaleDateTime.dateTimeCell(
            value,
            Localizations.localeOf(context).toString(),
          ),
          readOnly: true,
          width: 160,
          type: TrinaColumnType.text(),
        ),
        if (!_campaign)
          TrinaColumn(
            title: CommonStrings.type,
            field: 'kind',
            readOnly: true,
            width: 240,
            type: TrinaColumnType.text(),
          ),
        TrinaColumn(
          title: OrdersStrings.gridState,
          field: 'state',
          renderer: (cell) {
            final model =
                cell.row.cells[EmailDeliveryModel.reference]!.value
                    as EmailDeliveryModel;
            return OrderStateDisplay(
              formattedState: '${model.state};${cell.cell.value}',
              getBackground: (state) {
                final colors = Theme.of(context).colorScheme;
                if ([
                  'bounce',
                  'complaint',
                  'reject',
                  'rendering_failure',
                  'dead',
                  'unknown',
                  'post_action_failed',
                ].contains(state))
                  return colors.errorContainer;
                if (['delivery', 'open', 'click'].contains(state))
                  return colors.tertiaryContainer;
                if ([
                  'pending',
                  'preparing',
                  'sending',
                  'blocked',
                  'retry_wait',
                  'delay',
                ].contains(state))
                  return colors.secondaryContainer;
                return colors.surfaceContainerHighest;
              },
            );
          },
          readOnly: true,
          width: _campaign ? 170 : 280,
          type: TrinaColumnType.text(),
        ),
        if (_campaign)
          TrinaColumn(
            title: EmailDeliveryStrings.engagement,
            field: 'activity',
            readOnly: true,
            width: 170,
            type: TrinaColumnType.text(),
          ),
        TrinaColumn(
          title: CommonStrings.detailsLabel,
          field: 'detail',
          readOnly: true,
          width: 100,
          enableFilterMenuItem: false,
          type: TrinaColumnType.text(),
          renderer: (cell) => IconButton(
            tooltip: CommonStrings.detailsLabel,
            icon: const Icon(Icons.info_outline),
            onPressed: () {
              final row =
                  cell.row.cells[EmailDeliveryModel.reference]!.value
                      as EmailDeliveryModel;
              _detail(_campaign ? row.id as String : row.messageId);
            },
          ),
        ),
      ],
    );
  }

  Future<void> _detail(String messageId) async {
    final result = await ExceptionHandler.guard(
      context,
      futureFunction: () => _campaign
          ? _read(
              'deliveryDetail',
              params: {
                'campaignId': widget.campaignId,
                'recipientId': messageId,
              },
            )
          : _read(
              'get_email_delivery_detail',
              params: {'p_message': messageId},
            ),
    );
    if (!mounted || result is! Map) return;
    await showDialog<void>(
      context: context,
      builder: (_) => AppAlertDialog(
        title: Text(EmailDeliveryStrings.history),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: emailDeliveryMessageContent(context, result),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.compact)
      return EmailDeliveryTimeline(
        key: ValueKey('${widget.occasionId}/${widget.orderId}'),
        occasionId: widget.occasionId!,
        orderId: widget.orderId!,
        messageId: widget.messageId,
        read: (name, params) => _read(name, params: params),
      );
    final content = SizedBox(
      width: widget.embedded ? double.infinity : 900,
      height: widget.embedded ? double.infinity : 480,
      child: Column(
        children: [
          if (!widget.embedded)
            Padding(
              padding: const EdgeInsets.all(12),
              child: AppDialogHeader(
                title: Text(
                  EmailDeliveryStrings.history,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
          if (widget.organizationId != null &&
              widget.occasionId != null &&
              widget.orderId == null &&
              widget.userId == null)
            SwitchListTile(
              title: Text(EmailDeliveryStrings.organizationScope),
              value: _organizationScope,
              onChanged: (value) => setState(() {
                _organizationScope = value;
                _controller = _createController();
              }),
            ),
          if (_campaign)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  SizedBox(
                    width: 240,
                    child: TextField(
                      maxLength: 254,
                      decoration: InputDecoration(
                        labelText: OrdersStrings.gridEmail,
                        prefixIcon: const Icon(Icons.search),
                        counterText: '',
                      ),
                      onChanged: (value) {
                        _searchTimer?.cancel();
                        _searchTimer = Timer(
                          const Duration(milliseconds: 300),
                          () {
                            _changePage(() {
                              _search = value.trim();
                              _cursors
                                ..clear()
                                ..add(null);
                            });
                          },
                        );
                      },
                    ),
                  ),
                  SizedBox(
                    width: 240,
                    child: DropdownButtonFormField<String>(
                      initialValue: _state ?? '',
                      decoration: InputDecoration(
                        labelText: OrdersStrings.gridState,
                      ),
                      isExpanded: true,
                      items: [
                        DropdownMenuItem(
                          value: '',
                          child: Text(EmailDeliveryStrings.allStates),
                        ),
                        for (final state in _reportStates)
                          DropdownMenuItem(
                            value: state,
                            child: Text(EmailDeliveryStrings.state(state)),
                          ),
                      ],
                      onChanged: (value) => _changePage(() {
                        _state = value == '' ? null : value;
                        _cursors
                          ..clear()
                          ..add(null);
                      }),
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: SingleTableDataGrid<EmailDeliveryModel>(
              _controller!,
              key: ObjectKey(_controller),
            ),
          ),
          if (_campaign)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: MaterialLocalizations.of(context)
                      .previousPageTooltip,
                  onPressed: _loadingPage || _cursors.length == 1
                      ? null
                      : () => _changePage(() => _cursors.removeLast()),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${_cursors.length}'),
                IconButton(
                  tooltip: MaterialLocalizations.of(context).nextPageTooltip,
                  onPressed: _loadingPage || _next == null
                      ? null
                      : () => _changePage(() => _cursors.add(_next)),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
        ],
      ),
    );
    return widget.embedded ? content : AppDialog(child: content);
  }
}

Widget emailDeliveryMessageContent(BuildContext context, Map result) => Column(
  mainAxisSize: MainAxisSize.min,
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    if (result['message']?['state'] case final String state)
      Text(EmailDeliveryStrings.state(state)),
    Text(
      EmailDeliveryStrings.state(
        result['message']?['tracking_policy'] == 'disabled'
            ? 'tracking_disabled'
            : result['message']?['clicked_at'] != null
            ? 'click'
            : result['message']?['opened_at'] != null
            ? 'open'
            : 'not_observed',
      ),
    ),
    if (result['message']?['last_error'] == 'post_action_failed')
      Text(EmailDeliveryStrings.state('post_action_failed')),
    for (final entry in (result['attempts'] as List? ?? []))
      if (entry['error'] == 'preparation_failed')
        Text(
          '${EmailDeliveryStrings.state('preparation_failed')} - ${LocaleDateTime.instant(entry['at'], Localizations.localeOf(context).toString())}',
        )
      else
        Text(
          '${EmailDeliveryStrings.state(entry['state'].toString())} - ${LocaleDateTime.instant(entry['at'], Localizations.localeOf(context).toString())}${entry['error'] == null ? '' : ' - ${entry['error']}'}',
        ),
    for (final entry in (result['events'] as List? ?? []))
      Text(
        '${EmailDeliveryStrings.state(entry['type'].toString())} - ${LocaleDateTime.instant(entry['at'], Localizations.localeOf(context).toString())}',
      ),
  ],
);

/// Narrow order timeline. Pagination and state semantics use the reporting owner.
class EmailDeliveryTimeline extends StatefulWidget {
  const EmailDeliveryTimeline({
    super.key,
    required this.occasionId,
    required this.orderId,
    required this.read,
    this.messageId,
  });
  final int occasionId, orderId;
  final String? messageId;
  final Future<dynamic> Function(String, Map<String, dynamic>) read;
  @override
  State<EmailDeliveryTimeline> createState() => _EmailDeliveryTimelineState();
}

class _EmailDeliveryTimelineState extends State<EmailDeliveryTimeline> {
  late final _rows = EmailDeliveryModel.loadHistory(widget.read, {
    'p_occasion': widget.occasionId,
    'p_order': widget.orderId,
  });
  final _details = <String, Future<dynamic>>{};
  @override
  Widget build(BuildContext context) => FutureBuilder<List<EmailDeliveryModel>>(
    future: _rows,
    builder: (context, snapshot) {
      if (snapshot.hasError) return Text(EmailDeliveryStrings.unavailable);
      if (!snapshot.hasData)
        return const Center(child: CircularProgressIndicator());
      if (widget.messageId != null &&
          !snapshot.data!.any((m) => m.messageId == widget.messageId))
        return Text(EmailDeliveryStrings.unavailable);
      final visible = snapshot.data!
          .where(
            (message) =>
                !message.isSupersededReminderPlan ||
                message.messageId == widget.messageId,
          )
          .toList();
      if (visible.isEmpty)
        return Text(EmailDeliveryStrings.recovery('noMessages'));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final message in visible)
            ExpansionTile(
              key: PageStorageKey((
                'order-email-message',
                widget.orderId,
                message.messageId,
              )),
              initiallyExpanded: message.messageId == widget.messageId,
              tilePadding: EdgeInsets.zero,
              title: Text(EmailDeliveryStrings.kind(message.kind)),
              subtitle: Text(
                [
                  message.recipient ?? '',
                  EmailDeliveryStrings.state(message.state),
                  if (message.createdAt != null)
                    LocaleDateTime.instant(
                      message.createdAt!.toIso8601String(),
                      Localizations.localeOf(context).toString(),
                    ),
                ].where((v) => v.isNotEmpty).join(' · '),
              ),
              onExpansionChanged: (open) {
                if (open)
                  setState(
                    () => _details.putIfAbsent(
                      message.messageId,
                      () => widget.read('get_email_delivery_detail', {
                        'p_message': message.messageId,
                      }),
                    ),
                  );
              },
              children: [
                FutureBuilder<dynamic>(
                  key: PageStorageKey((
                    'email-message-content',
                    message.messageId,
                  )),
                  future:
                      _details[message.messageId] ??
                      (message.messageId == widget.messageId
                          ? _details.putIfAbsent(
                              message.messageId,
                              () => widget.read('get_email_delivery_detail', {
                                'p_message': message.messageId,
                              }),
                            )
                          : null),
                  builder: (context, detail) => Padding(
                    padding: const EdgeInsets.all(12),
                    child: detail.hasError
                        ? Text(EmailDeliveryStrings.unavailable)
                        : detail.hasData
                        ? emailDeliveryMessageContent(
                            context,
                            detail.data as Map,
                          )
                        : const CircularProgressIndicator(),
                  ),
                ),
              ],
            ),
        ],
      );
    },
  );
}
