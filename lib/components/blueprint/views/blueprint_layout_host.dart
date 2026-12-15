import '../../eshop/cancellation/cancellation_flow.dart';
import 'blueprint_seat_swap_dialog.dart';
import 'package:fstapp/components/eshop/ticket_commands.dart';

import '../seating_controller.dart';
import '../seating_transport.dart';
import '../seating_panel.dart';
import '../seating_models.dart';
import '../seating_strings.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:easy_localization/easy_localization.dart';
import '../blueprint_command_rejection.dart';
import 'blueprint_standing_setup_dialog.dart';
import 'package:fstapp/components/_shared/copy_button.dart';
import 'blueprint_inline_name.dart';
import 'blueprint_standing_capacity_control.dart';
import 'blueprint_layout_help.dart';
import 'package:fstapp/services/dialog_helper.dart';
import '../blueprint_seat_state.dart';
import 'package:fstapp/components/eshop/db_tickets.dart';
import 'package:fstapp/components/eshop/models/ticket_model.dart';
import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:fstapp/components/eshop/ticket_cancellation_updates.dart';
import '../blueprint_text_preparation.dart';
import 'package:fstapp/components/eshop/views/ticket_batches_page.dart';
import 'package:fstapp/components/eshop/ticket_batch_strings.dart';
import 'dart:async';
import '../../fonts/font_resource_loading.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'blueprint_plan_editor.dart';
import 'package:festapp_core/eshop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/_shared/editor_action_bar.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/eshop/db_eshop.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/theme_config.dart';
import 'package:venue_seat_picker/venue_seat_picker.dart';
import '../blueprint_layout_contract.dart';
import '../blueprint_group_binding.dart';
import '../blueprint_layout_resources.dart';
import '../blueprint_layout_controller.dart';
import '../blueprint_model.dart';
import '../blueprint_strings.dart';
import 'blueprint_create_order_dialog.dart';
import '../blueprint_seat_order_preview.dart';
import 'package:fstapp/components/eshop/seat_order_commands.dart';
import 'package:fstapp/app_config.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'blueprint_layout_legend.dart';
import 'blueprint_editor_feedback.dart';
import 'blueprint_product_dialogs.dart';

enum _BlueprintScreenMode { reservations, edit }

/// Business UI surrounds the public editor; geometry and its history remain in
/// the package, while all prices, rights and commands remain in Festapp.
class BlueprintLayoutHost extends StatefulWidget {
  const BlueprintLayoutHost(
      {super.key,
      required this.source,
      required this.reload,
      this.loadTextResources,
      this.assetResolver,
      this.seatingTransport,
      this.focusNodeIds = const {},
      this.focusRevision = 0});
  final BlueprintModel source;
  final Set<String> focusNodeIds;
  final int focusRevision;
  final SeatingTransport? seatingTransport;
  final Future<BlueprintTextResources> Function()? loadTextResources;
  final BlueprintLayoutAssetResolver? assetResolver;
  final Future<BlueprintModel?> Function() reload;
  @override
  State<BlueprintLayoutHost> createState() => _BlueprintLayoutHostState();
}

class _BlueprintLayoutHostState extends State<BlueprintLayoutHost> {
  late BlueprintLayoutController controller;
  final _hostFocus = FocusNode(debugLabel: 'Blueprint host actions');
  late _BlueprintScreenMode _screenMode;
  Set<String> _commercialSelection = {};
  SeatingController? _seating;
  bool _seatingOpen = false;
  final Map<String, GlobalKey> _commercialRowKeys = {};
  bool _showIndividualCommercialSeats = false;
  bool get _editingPlan => _screenMode == _BlueprintScreenMode.edit;
  String? _message;
  BlueprintSeatState? _legendHover;
  late final _assets = widget.assetResolver ?? BlueprintLayoutAssetResolver();
  bool _assetsPending = false;
  bool _assetsFailed = false;
  bool _operationPending = false;
  Future<void>? _modeFlight;
  int _assetGeneration = 0;
  Future<BlueprintTextResources>? _fontCatalog;
  // Public viewers use saved outlines; this editor loads native faces on demand.
  Future<BlueprintTextResources> get _fonts => _fontCatalog ??= _loadFonts();

  Future<BlueprintTextResources> _loadFonts() async {
    try {
      return await readFontResource(() => Future<BlueprintTextResources>.sync(() =>
          widget.loadTextResources?.call() ??
          BlueprintTextResources.load(controller.snapshot.occasionId)));
    } catch (_) {
      _fontCatalog = null;
      rethrow;
    }
  }
  bool get _canEdit => RightsService.canEditOccasion();
  bool get _canOrder => RightsService.canUpdateOrders();
  bool get _busy =>
      _saveFlight != null ||
      controller.isBusy ||
      _operationPending ||
      _assetsPending ||
      _modeFlight != null;

  @override
  void initState() {
    super.initState();
    controller = BlueprintLayoutController(source: widget.source);
    controller.layout.readOnly = !_canEdit;
    RightsService.occasionLinkModelNotifier.addListener(_rightsChanged);
    // Decide once on entry. Inserting or saving never leaves explicit editing.
    _screenMode = _canEdit && controller.layout.document.nodes.isEmpty
        ? _BlueprintScreenMode.edit
        : _BlueprintScreenMode.reservations;
    _loadAssets();
    final blueprintId = controller.snapshot.blueprintId;
    if (blueprintId != null) {
      _seating = SeatingController(
        transport: widget.seatingTransport ?? SeatingTransport(Supabase.instance.client),
        occasionId: controller.snapshot.occasionId, blueprintId: blueprintId,
      )..addListener(_seatingChanged);
      _seating!.load(discover: true);
    }
  }

  void _seatingChanged() { if (mounted) setState(() {}); }

  Future<void> _openSeating() async {
    if (_busy || _seating == null) return;
    await finishBlueprintTextEditing();
    if (!mounted) return;
    final ready = await confirmSeatingSavedPlan(context,
      isDirty: () => controller.isDirty,
      save: () => _run(_save), discard: controller.cancel);
    if (!mounted || !ready) return;
    controller.setMode(BlueprintLayoutMode.manage);
    setState(() { _screenMode = _BlueprintScreenMode.reservations; _seatingOpen = true; });
    await _seating!.load(discover: true);
  }

  Future<void> _openSeatingWaitlist() async {
    final forms = seatingRows(_seating?.workspace?['forms']).where((f) => f['link'] is String).toList();
    if (forms.isEmpty) return;
    Map<String, dynamic>? form;
    if (forms.length == 1) { form = forms.single; }
    else {
      form = await showDialog<Map<String, dynamic>>(context: context, builder: (dialogContext) => AppSimpleDialog(
        onClose: () => Navigator.pop(dialogContext), title: Text(SeatingStrings.text('waiting')),
        children: [for (final f in forms) SimpleDialogOption(onPressed: () => Navigator.pop(dialogContext, f), child: Text(f['title']?.toString() ?? '#${f['id']}'))],
      ));
    }
    if (form == null || !mounted) return;
    await context.router.navigate(FormsNavigationRoute(children: [FormDetailRoute(formLink: form['link'] as String, children: const [FormTabsRoute(children: [FormResponsesRoute()])])]));
  }


  void _rightsChanged() {
    if (!mounted) return;
    _seating?.invalidateIdentity();
    _seating?.load(discover: true);
    setState(() {
      controller.layout.readOnly = !_canEdit;
      if (controller.mode == BlueprintLayoutMode.block
          ? !_canEdit
          : !_canOrder) {
        controller.setMode(BlueprintLayoutMode.manage);
      }
    });
  }

  @override
  void dispose() {
    RightsService.occasionLinkModelNotifier.removeListener(_rightsChanged);
    _seating?.removeListener(_seatingChanged);
    _seating?.dispose();
    _assets.dispose();
    _saveNoticeTimer?.cancel();
    _hostFocus.dispose();
    controller.dispose();
    super.dispose();
  }

  Future<void> _setScreenMode(_BlueprintScreenMode mode) {
    if (_seating?.committing == true) return Future.value();
    if (_seatingOpen) setState(() => _seatingOpen = false);
    if (_modeFlight != null) return _modeFlight!;
    if (_busy ||
        mode == _screenMode ||
        (mode == _BlueprintScreenMode.edit && !_canEdit)) {
      return Future.value();
    }
    if (!_editingPlan) {
      _applyScreenMode(mode);
      return Future.value();
    }
    final session = controller;
    final flight = _finishScreenMode(session, mode);
    setState(() {
      _message = null;
      _modeFlight = flight;
    });
    return flight;
  }

  Future<void> _finishScreenMode(
      BlueprintLayoutController session, _BlueprintScreenMode mode) async {
    try {
      await finishBlueprintTextEditing();
      if (!mounted || !identical(session, controller)) return;
      final document = session.layout.document;
      if (!session.validatePlacementForReservations()) {
        throw StateError('layout_placement_invalid');
      }
      final issues =
          compileScene(document, resources: session.layout.resources)['issues']
              as List;
      // Unsaved labels use the editor's local font renderer in either mode.
      // Canonical paths are prepared only for the explicit save snapshot.
      if (issues.any((issue) => !const {
            'text_layout_unavailable',
            'font_family_unavailable',
            'font_face_unavailable'
          }.contains(issue['reason']))) {
        throw StateError('invalid_layout_resources');
      }
      _applyScreenMode(mode);
    } catch (error) {
      if (mounted && identical(session, controller)) {
        setState(() => _message = BlueprintStrings.layoutErrorMessage(error));
      }
    } finally {
      if (mounted && identical(session, controller)) {
        setState(() => _modeFlight = null);
      }
    }
  }

  void _editFromCanvas(Set<String> selection) {
    if (_editingPlan ||
        !_canEdit ||
        _busy ||
        controller.mode != BlueprintLayoutMode.manage) return;
    _applyScreenMode(_BlueprintScreenMode.edit);
    controller.layout.select({
      for (final node in controller.layout.document.nodes)
        if (selection.contains(node.id)) node.id,
    });
  }

  void _applyScreenMode(_BlueprintScreenMode mode) {
    controller.layout.cancelGesture();
    controller.layout.select({});
    controller.setMode(BlueprintLayoutMode.manage);
    setState(() {
      _screenMode = mode;
      _legendHover = null;
      _message = null;
    });
    _hostFocus.requestFocus();
  }

  KeyEventResult _hostHistoryKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent ||
        !_editingPlan ||
        !_canEdit ||
        _busy ||
        controller.layout.readOnly ||
        controller.layout.saving ||
        ModalRoute.of(context)?.isCurrent == false) {
      return KeyEventResult.ignored;
    }
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused?.widget is EditableText ||
        focused?.findAncestorStateOfType<EditableTextState>() != null) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (!keyboard.isControlPressed && !keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyZ) {
      keyboard.isShiftPressed
          ? controller.layout.redo()
          : controller.layout.undo();
    } else if (event.logicalKey == LogicalKeyboardKey.keyY) {
      controller.layout.redo();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _startOperation(BlueprintLayoutMode mode) {
    final blocking = mode == BlueprintLayoutMode.block;
    if (_busy || _editingPlan || (blocking ? !_canEdit : !_canOrder)) return;
    final selected =
        Set<String>.from(blocking ? _blockableSeatIds : _detailSeatIds);
    if (mode == BlueprintLayoutMode.order) {
      for (final unit in controller.layout.document.selectionUnits) {
        final members = Set<String>.from(unit['nodeIds'] as List);
        if (members.any(selected.contains)) selected.addAll(members);
      }
    }
    controller.setMode(mode);
    final eligible = selected.where((id) {
      final seat = controller.snapshot.seatBindings[id];
      if (seat?.spotId == null) return false;
      if (blocking) return !controller.isProtected(id);
      if (seat!.blocked) return false;
      return mode != BlueprintLayoutMode.order ||
          (!controller.isProtected(id) &&
              controller.adapter.product(seat)?.price != null);
    }).toList();
    // A swap never silently picks two seats from a larger selection.
    if (mode != BlueprintLayoutMode.swap || eligible.length <= 2) {
      for (final id in eligible) {
        if (controller.operationSelection.contains(id)) continue;
        if (mode == BlueprintLayoutMode.order) {
          final unit = controller.layout.document.selectionUnits
              .where((u) => (u['nodeIds'] as List? ?? const []).contains(id))
              .firstOrNull;
          if (unit != null &&
              (unit['nodeIds'] as List)
                  .any((member) => !eligible.contains(member))) continue;
        }
        controller.activateNode(id);
      }
    }
    // Semantics activation need not focus the button. Keep Escape available
    // even when the new operation replaces that button before any canvas click.
    _hostFocus.requestFocus();
  }

  void _cancelOperation() {
    if (_busy) return;
    controller.setMode(BlueprintLayoutMode.manage);
    _hostFocus.requestFocus();
  }

  Future<void> _loadAssets() async {
    final session = controller;
    final generation = ++_assetGeneration;
    final requested = session.layout.resources;
    bool current() =>
        mounted &&
        identical(session, controller) &&
        generation == _assetGeneration;
    setState(() {
      _assetsPending = true;
      _assetsFailed = false;
    });
    try {
      final resources = await _assets.resolve(requested);
      if (!current()) return;
      if (!commitBlueprintImages(session.layout,
          requestedResources: requested, resolvedResources: resources)) {
        throw StateError('invalid_layout_resources');
      }
    } catch (error) {
      if (current())
        setState(() {
          _message = error.toString();
          _assetsFailed = true;
        });
    } finally {
      if (current()) setState(() => _assetsPending = false);
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _message = null);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() => _message = BlueprintStrings.layoutErrorMessage(error));
      }
    } finally {
      if (mounted) setState(() {});
    }
  }

  Timer? _saveNoticeTimer;
  bool _savedNotice = false;
  Future<void>? _saveFlight;
  Future<void> _save() {
    if (_saveFlight != null) return _saveFlight!;
    _saveNoticeTimer?.cancel();
    _savedNotice = false;
    final future = _saveCaptured().whenComplete(() {
      _saveFlight = null;
      if (mounted) setState(() {});
    });
    setState(() {
      _saveFlight = future;
    });
    return future;
  }

  Future<void> _saveCaptured() async {
    if (!_canEdit) return;
    await finishBlueprintTextEditing();
    if (!mounted || !_canEdit) return;
    if (controller.saver.pending == null &&
        !controller.validatePlacementForReservations()) {
      throw StateError('layout_placement_invalid');
    }
    BlueprintLayoutSnapshot? captured;
    Map<String, int>? capturedAreas;
    Map<String, dynamic>? prepared;
    if (controller.saver.pending == null) {
      if (controller.layout.document.schemaVersion == 2) {
        final session = controller;
        captured = session.snapshot;
        capturedAreas = session.areaCapacities;
        final resources = session.layout.resources;
        final provider = await _fonts;
        prepared = await BlueprintTextPreparation(provider.prepareTextBatch)
            .prepareSnapshot(
                captured.document,
                {for (final f in provider.families) f['id'] as String: f},
                resources);
        if (!mounted || !identical(session, controller)) return;
        if (identical(controller.layout.document, captured.document) &&
            !commitBlueprintTextResources(controller.layout, prepared))
          throw StateError('invalid_layout_resources');
      } else {
        throw const FormatException('canonical_document_required');
      }
    }
    controller.layout.readOnly = !_canEdit;
    if (!_canEdit) return;
    final result = await controller.save(
        captured: captured,
        capturedAreaCapacities: capturedAreas,
        preparedResources: prepared);
    if (!mounted) return;
    if (result.accepted) {
      setState(() => _savedNotice = true);
      _saveNoticeTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _savedNotice = false);
      });
      await _seating?.load();
      return;
    }
    setState(() => _message = [
          result.reason ?? BlueprintStrings.saveConflict,
          ...result.issues
              .map((i) => '${i.nodeId ?? i.spotId ?? ""}: ${i.reason}')
        ].join('\n'));
    await showDialog<void>(
        context: context,
        builder: (dialogContext) => AppAlertDialog(
              title: Text(BlueprintStrings.saveConflict),
              content: Text(_message!),
              actions: [
                TextButton(
                    onPressed: () async {
                      final copied = await CopyButton.copy(dialogContext,
                          jsonEncode(controller.snapshot.toJson()));
                      if (copied && dialogContext.mounted)
                        Navigator.pop(dialogContext);
                    },
                    child: Text(BlueprintStrings.copyDraft)),
                TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(CommonStrings.keepEditing)),
                FilledButton(
                    onPressed: () async {
                      final source = await widget.reload();
                      if (!mounted || source?.layoutSnapshot == null) return;
                      final old = controller;
                      setState(() {
                        controller = BlueprintLayoutController(source: source!);
                        controller.layout.readOnly = !_canEdit;
                        _modeFlight = null;
                        _fontCatalog = null;
                        _message = null;
                      });
                      old.dispose();
                      await _loadAssets();
                      if (dialogContext.mounted) Navigator.pop(dialogContext);
                    },
                    child: Text(BlueprintStrings.reloadSaved)),
              ],
            ));
  }

  Future<void> _refresh() async {
    final source = await widget.reload();
    if (mounted && source != null) controller.refreshLive(source);
  }

  Future<void> _order() async {
    if (!_canOrder || _busy || controller.selectedSpotIds.isEmpty) return;
    final session = controller;
    final blueprint = session.snapshot.blueprintId;
    if (blueprint == null) return;
    setState(() => _operationPending = true);
    try {
      final request = BlueprintSeatOrderRequest(
          occasionId: session.snapshot.occasionId,
          organizationId: AppConfig.organization,
          unitId: RightsService.currentUnit()?.id,
          blueprintId: blueprint,
          spotIds: session.selectedSpotIds);
      final commands = SupabaseSeatOrderCommands(Supabase.instance.client);
      final recovered = await commands.recover(request);
      if (!mounted || !identical(session, controller)) return;
      if (recovered != null) {
        await _refresh();
        if (mounted) controller.setMode(BlueprintLayoutMode.manage);
        return;
      }
      final requirements = await commands.requirements(request);
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      final done = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => BlueprintCreateOrderDialog(
              request: request,
              commands: commands,
              initialRequirements: requirements));
      if (done == true && mounted && identical(session, controller)) {
        await _refresh();
        if (mounted) controller.setMode(BlueprintLayoutMode.manage);
      }
    } catch (error) {
      if (mounted && identical(session, controller))
        setState(() => _message = error is SeatOrderPreparationPending
            ? 'FeatureBlueprint.orderPaymentPending'
                .tr(namedArgs: {'order': '${error.orderId}'})
            : BlueprintStrings.layoutErrorMessage(error));
    } finally {
      if (mounted) setState(() => _operationPending = false);
    }
  }

  Future<void> _createBatch() async {
    if (!_canOrder ||
        _busy ||
        controller.selectedSpotIds.isEmpty ||
        controller.selectedSpotIds.length > 200) return;
    setState(() => _operationPending = true);
    try {
      final done = await createTicketBatchFromSpots(context,
          blueprintId: widget.source.id!,
          spotIds: List<int>.of(controller.selectedSpotIds));
      if (done) {
        await _refresh();
        if (mounted) controller.setMode(BlueprintLayoutMode.manage);
      }
    } finally {
      if (mounted) setState(() => _operationPending = false);
    }
  }

  Future<void> _swap() async {
    if (!_canOrder || _busy || controller.selectedSpotIds.length != 2) return;
    final session = controller;
    setState(() {
      _operationPending = true;
      _message = null;
    });
    try {
      final recovered = await session.recoverSwap();
      if (recovered != null) {
        if (mounted && identical(session, controller)) {
          await _completeSwap(recovered);
          if (mounted) {
            await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => BlueprintSeatSwapDialog(initialOutcome: recovered));
          }
        }
        return;
      }
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      final preview = await session.previewSwap();
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => BlueprintSeatSwapDialog(
              preview: preview,
              onSwap: () {
                if (!mounted || !_canOrder || !identical(session, controller)) {
                  throw StateError('swap_confirmation_scope_changed');
                }
                return session.swapSelected(preview);
              },
              onSwapped: (outcome) async {
                if (mounted && identical(session, controller)) {
                  await _completeSwap(outcome);
                }
              }));
    } catch (error) {
      if (mounted)
        setState(() => _message =
            error is http.ClientException || error is TimeoutException
                ? BlueprintStrings.operationNetworkError
                : BlueprintStrings.layoutErrorMessage(error));
    } finally {
      if (mounted) setState(() => _operationPending = false);
    }
  }

  Future<void> _completeSwap(SeatSwapOutcome outcome) async {
    controller.setMode(BlueprintLayoutMode.manage);
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(BlueprintStrings.swapSuccess)));
    await _refresh();
  }

  String _productText(int? id) {
    final p = controller.products[id];
    if (p == null) return BlueprintStrings.noProductAssigned;
    final price = p.price;
    return '${p.title ?? ""}${price == null ? "" : " (${Utilities.formatPrice(context, price, currencyCode: p.currencyCode)})"}';
  }

  Future<void> _product(String nodeId,
      {bool group = false, bool freeOnly = false}) async {
    final picked = await showDialog<ProductModel>(
        context: context,
        builder: (_) => SelectProductDialog.catalog(
            products: controller.products.values.toList(),
            onProductSaved: controller.upsertCatalogProduct,
            currentProductId: group
                ? controller.snapshot.groupProducts[nodeId]
                : controller.effectiveProductId(nodeId),
            affectedSeatCount: (id) => controller.snapshot.seatBindings.values
                .where((s) => s.productId == id)
                .length));
    if (picked == null || !mounted) return;
    await _run(() async {
      if (group) {
        controller.applyGroupProduct(nodeId, picked.id!,
            freeOnly: freeOnly, replaceOverrides: true);
      } else {
        controller.assignSeatProduct(nodeId, picked.id!);
      }
    });
  }

  Future<void> _bulkProduct() async {
    final groups = _selectedCommercialGroups;
    final ids = {
      for (final seat in controller.snapshot.seatBindings.values)
        if (groups.contains(seat.groupNodeId) ||
            _commercialSelection.contains(seat.nodeId))
          seat.nodeId,
    };
    final blockers = ids.where(controller.isProtected).length;
    var freeOnly = false;
    if (blockers > 0) {
      final choice = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AppAlertDialog(
                title: Text(BlueprintStrings.selectProduct),
                content: Text(
                    '${BlueprintStrings.selectedCount(ids.length)}\n${BlueprintStrings.protectedCount(blockers)}'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: Text(CommonStrings.storno)),
                  FilledButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      child: Text(BlueprintStrings.onlyFreeSeats))
                ],
              ));
      if (choice != true || !mounted) return;
      freeOnly = true;
    }
    final product = await showDialog<ProductModel>(
        context: context,
        builder: (_) => SelectProductDialog.catalog(
            products: controller.products.values.toList(),
            onProductSaved: controller.upsertCatalogProduct,
            affectedSeatCount: (id) => controller.snapshot.seatBindings.values
                .where((s) => s.productId == id)
                .length));
    if (product != null && mounted)
      await _run(() async {
        if (groups.isNotEmpty) {
          controller.applyGroupsProduct(groups, product.id!,
              freeOnly: freeOnly,
              replaceOverrides: true,
              additionalSeatIds: _commercialSelection
                  .where(controller.snapshot.seatBindings.containsKey)
                  .toSet());
        } else {
          controller.assignProducts(ids, product.id!, freeOnly: freeOnly);
        }
      });
  }

  Widget _inspector(BuildContext context, LayoutNode node) {
    final snapshot = controller.snapshot;
    final binding = snapshot.seatBindings[node.id];

    final commercialGroupId = binding?.groupNodeId ??
        (node.kind == 'table'
            ? blueprintCommercialGroupFor(node, controller.layout.document,
                groupProducts: snapshot.groupProducts)
            : null) ??
        node.id;
    final commercialGroup = controller.layout.document.nodes
        .where((candidate) => candidate.id == commercialGroupId)
        .firstOrNull;
    final members = snapshot.seatBindings.values
        .where((s) => s.groupNodeId == commercialGroupId)
        .toList();
    final isGroup = binding == null;
    if (isGroup &&
        !const {'table', 'group', 'row', 'section'}.contains(node.kind) &&
        members.isEmpty) return const SizedBox.shrink();
    final blockers =
        members.where((s) => controller.isProtected(s.nodeId)).length;
    final products = members.map((s) => s.productId).toSet();
    final protected = binding != null && controller.isProtected(node.id);
    final defaultId = snapshot.groupProducts[commercialGroupId];
    return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              if (binding != null) ...[
                Text(BlueprintStrings.seatLabel,
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: _commercialName(
                    binding != null ? node : commercialGroup ?? node,
                    name:
                        binding?.title ?? commercialGroup?.label ?? node.label,
                    enabled: !protected,
                    style: Theme.of(context).textTheme.titleMedium),
              ),
            ]),
            const SizedBox(height: 8),
            Text(isGroup && products.length > 1
                ? BlueprintStrings.mixedProducts
                : _productText(binding?.productId ??
                    (isGroup && products.length == 1
                        ? products.first
                        : defaultId))),
            if (isGroup)
              Text(
                  '${BlueprintStrings.groupDefault}: ${_productText(defaultId)}'),
            if (isGroup) Text(BlueprintStrings.seatCount(members.length)),
            if (isGroup)
              Text(BlueprintStrings.defaultProductHint,
                  style: Theme.of(context).textTheme.bodySmall),
            if (isGroup && members.isEmpty) Text(BlueprintStrings.emptyGroup),
            if (protected)
              Text(BlueprintStrings.seatState(
                  controller.adapter.state(binding).name)),
            if (isGroup && blockers > 0)
              Semantics(
                  liveRegion: true,
                  child: Text(
                      BlueprintStrings.protectedCount(protected ? 1 : blockers),
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant))),
            if (binding != null &&
                _canOrder &&
                controller.adapter.spots[binding.spotId] != null)
              ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(BlueprintStrings.ticketLabel),
                  children: [
                    SelectableText(controller.adapter.spots[binding.spotId]!
                        .blueprintTooltip(context))
                  ]),
            if (_canEdit && !protected) ...[
              if (binding != null &&
                  defaultId != null &&
                  binding.productId != defaultId)
                TextButton(
                    key: const ValueKey('restore-table-product'),
                    onPressed: _busy || protected
                        ? null
                        : () => _run(() async =>
                            controller.assignSeatProduct(node.id, defaultId)),
                    child: Text(BlueprintStrings.useTableDefault)),
              TextButton.icon(
                  onPressed: _busy || protected || (isGroup && blockers > 0)
                      ? null
                      : () => _product(isGroup ? commercialGroupId : node.id,
                          group: isGroup),
                  icon: const Icon(Icons.sell_outlined),
                  label: Text(isGroup
                      ? BlueprintStrings.assignProductToGroup
                      : BlueprintStrings.selectProduct)),
              if (isGroup && blockers > 0)
                TextButton(
                    onPressed: _busy
                        ? null
                        : () => _product(commercialGroupId,
                            group: true, freeOnly: true),
                    child: Text(BlueprintStrings.onlyFreeSeats)),
              if (binding != null)
                SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(BlueprintStrings.blockSeat),
                    value: binding.blocked,
                    onChanged: _busy || protected
                        ? null
                        : (value) => _run(
                            () async => controller.setBlocked(node.id, value))),
            ],
            if (isGroup && members.isNotEmpty)
              ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(BlueprintStrings.individualAssignments),
                  children: [
                    for (final seat in members)
                      ListTile(
                          title: Text(seat.title),
                          subtitle: Text(_productText(seat.productId)),
                          selected: _commercialSelection.contains(seat.nodeId),
                          onTap: _busy
                              ? null
                              : () => _setCommercialSelection({seat.nodeId}))
                  ]),
          ],
        ));
  }

  String _commercialId(LayoutNode node) {
    final snapshot = controller.snapshot;
    if (snapshot.groupProducts.containsKey(node.id) ||
        snapshot.seatBindings.values.any((seat) => seat.groupNodeId == node.id))
      return node.id;
    return blueprintCommercialGroupFor(node, controller.layout.document,
            groupProducts: snapshot.groupProducts) ??
        node.id;
  }

  Map<String, LayoutNode> get _commercialTables {
    final nodes = {for (final n in controller.layout.document.nodes) n.id: n};
    final ids = {
      ...controller.snapshot.groupProducts.keys,
      ...controller.snapshot.seatBindings.values
          .map((seat) => seat.groupNodeId)
          .whereType<String>(),
      for (final n in nodes.values)
        if (n.kind == 'table') _commercialId(n),
    };
    final tables = [
      for (final id in ids)
        if (nodes[id] != null) nodes[id]!
    ]..sort((a, b) => Utilities.naturalCompare(a.label, b.label));
    return {for (final n in tables) n.id: n};
  }

  Set<String> get _selectedCommercialGroups => {
        for (final id in _commercialSelection)
          if (_commercialTables.containsKey(id)) id,
      };

  String _viewSelectionTarget(String id) {
    final node =
        controller.layout.document.nodes.where((n) => n.id == id).firstOrNull;
    return node?.kind == 'table' ? _commercialId(node!) : id;
  }

  void _setCommercialSelection(Set<String> selection) {
    if (_busy || controller.mode != BlueprintLayoutMode.manage) return;
    final nodes = {for (final n in controller.layout.document.nodes) n.id};
    setState(() => _commercialSelection = {
          for (final id in selection)
            if (nodes.contains(id)) _viewSelectionTarget(id),
        });
    setState(() {});
  }

  void _selectCommercialRow(String id) {
    final next = HardwareKeyboard.instance.isShiftPressed
        ? {..._commercialSelection}
        : <String>{};
    if (!next.add(id)) next.remove(id);
    _setCommercialSelection(next);
  }

  void _selectCommercialFromCanvas(Set<String> selection) {
    if (_editingPlan || _busy || controller.mode != BlueprintLayoutMode.manage)
      return;
    _setCommercialSelection(selection);
    final selectedId =
        _commercialSelection.length == 1 ? _commercialSelection.single : null;
    final tableId = selectedId == null
        ? null
        : controller.snapshot.seatBindings[selectedId]?.groupNodeId ??
            selectedId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _editingPlan ||
          controller.mode != BlueprintLayoutMode.manage) return;
      if (selectedId != null && !_commercialSelection.contains(selectedId))
        return;
      final rowContext = _commercialRowKeys[tableId]?.currentContext;
      if (rowContext != null) {
        // Reveal only inside the table list. The static helper also scrolls
        // ancestor viewports, including the administration tab's PageView.
        Scrollable.of(rowContext).position.ensureVisible(
              rowContext.findRenderObject()!,
              alignment: .5,
            );
      }
    });
  }

  Widget _commercialName(LayoutNode node,
      {String? name, bool enabled = true, TextStyle? style}) {
    return BlueprintInlineName(
        key: ValueKey('commercial-name-${node.id}'),
        nodeId: node.id,
        name: name ?? node.label,
        enabled: _canEdit && !_busy && enabled,
        style: style,
        onSubmitted: (value) =>
            _run(() => _commitCommercialRename(node.id, value)));
  }

  void _renameFromInspector(LayoutNode node, String name) {
    if (!_editingPlan || !_canEdit || _busy) {
      throw StateError('blueprint_read_only');
    }
    _run(() => _commitCommercialRename(
        node.kind == 'table' ? _commercialId(node) : node.id, name));
  }

  Future<void> _commitCommercialRename(String nodeId, String name) async {
    // A rename is an undoable local draft, not a shaping or persistence request.
    controller.renameCommercialNode(nodeId, name);
  }

  Future<void> _editAreaProduct(LayoutNode area) async {
    if (!_canEdit || _busy) return;
    final product = controller
        .products[controller.snapshot.areaBindings[area.id]?.productId];
    if (product == null) return;
    final result = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) =>
            EditProductDialog(product: product.copyWith(), isCreating: false));
    if (result == null || !mounted) return;
    await _run(() async {
      setState(() => _operationPending = true);
      try {
        final updated = product.copyWith(
            title: result['title'] as String, price: result['price'] as double);
        final saved = await DbEshop.saveProductBasics(updated);
        if (mounted) controller.upsertCatalogProduct(saved);
      } finally {
        if (mounted) setState(() => _operationPending = false);
      }
    });
  }

  Widget _areaDetail(LayoutNode area) {
    final availability = controller.adapter.areaAvailability[area.id];
    final capacity = controller.areaCapacity(area.id);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      BlueprintProductDetail(
        key: ValueKey(controller.snapshot.areaBindings.containsKey(area.id)
            ? 'commercial-area-product'
            : 'assign-standing-product'),
        title: BlueprintStrings.areaProduct,
        productText:
            _productText(controller.snapshot.areaBindings[area.id]?.productId),
        status: controller.snapshot.areaBindings.containsKey(area.id)
            ? BlueprintStrings.areaProductAssigned
            : BlueprintStrings.noProductAssigned,
        statusIcon: controller.snapshot.areaBindings.containsKey(area.id)
            ? Icons.check_circle_outline
            : Icons.info_outline,
        statusColor: controller.snapshot.areaBindings.containsKey(area.id)
            ? ThemeConfig.greenColor(context)
            : Theme.of(context).colorScheme.onSurfaceVariant,
        onTap: !_canEdit || _busy
            ? null
            : controller.snapshot.areaBindings.containsKey(area.id)
                ? () => _editAreaProduct(area)
                : !_canOrder
                    ? null
                    : () => showDialog<void>(
                        context: context,
                        builder: (_) => BlueprintStandingSetupDialog(
                            controller: controller,
                            nodeId: area.id,
                            occasionLink:
                                RightsService.currentOccasion()!.link!)),
      ),
      const SizedBox(height: 12),
      if (!controller.snapshot.areaBindings.containsKey(area.id)) ...[
        Text('${BlueprintStrings.standingCapacity}: $capacity'),
        const SizedBox(height: 8),
        Text(BlueprintStrings.standingRequiresProduct),
      ] else
        Text(BlueprintStrings.standingAvailability(
            (availability?['available'] as num?)?.toInt() ?? 0,
            (availability?['capacity'] as num?)?.toInt() ?? capacity)),
      if (_canEdit &&
          controller.snapshot.areaBindings.containsKey(area.id)) ...[
        const SizedBox(height: 16),
        BlueprintStandingCapacityControl(
            controller: controller, nodeId: area.id, enabled: !_busy),
      ],
    ]);
  }

  Widget _commercialTableRow(LayoutNode table, bool selected) {
    final members = controller.snapshot.seatBindings.values
        .where((seat) => seat.groupNodeId == table.id)
        .toList();
    final products = members.map((seat) => seat.productId).toSet();
    final summary = products.length > 1
        ? BlueprintStrings.mixedProducts
        : _productText(products.isEmpty
            ? controller.snapshot.groupProducts[table.id]
            : products.single);
    return _commercialNodeRow(
      node: table,
      selected: selected,
      summary: summary,
      count: members.length,
      icon: Icons.table_restaurant_outlined,
      highlighted: {table.id, ...members.map((seat) => seat.nodeId)},
    );
  }

  Widget _commercialNodeRow({
    required LayoutNode node,
    required bool selected,
    required String summary,
    required int count,
    required IconData icon,
    Set<String>? highlighted,
  }) {
    return Padding(
      key: _commercialRowKeys.putIfAbsent(node.id, () => GlobalKey()),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: MouseRegion(
        onEnter: (_) =>
            controller.layout.highlightObjects(highlighted ?? {node.id}),
        onExit: (_) => controller.layout.highlightObjects({}),
        child: Ink(
          decoration: BoxDecoration(
            border: Border.all(
                color: selected
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).dividerColor),
            borderRadius: BorderRadius.circular(8),
            color: selected
                ? Theme.of(context).colorScheme.primary.withValues(alpha: .12)
                : null,
          ),
          child: ListTile(
            key: ValueKey(
                'commercial-${node.kind == 'capacityArea' ? 'area' : 'table'}-${node.id}'),
            dense: true,
            contentPadding: const EdgeInsets.symmetric(horizontal: 8),
            minLeadingWidth: 18,
            horizontalTitleGap: 8,
            selected: selected,
            leading: Icon(icon, size: 18),
            title: Text(node.label.isEmpty
                ? (node.kind == 'capacityArea'
                    ? BlueprintStrings.standingAreas
                    : BlueprintStrings.tablesTitle)
                : node.label),
            subtitle:
                Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing:
                Text('($count)', style: Theme.of(context).textTheme.bodySmall),
            onTap: _busy ? null : () => _selectCommercialRow(node.id),
          ),
        ),
      ),
    );
  }

  Widget _groupProductDetail(LayoutNode table) {
    final members = controller.snapshot.seatBindings.values
        .where((seat) => seat.groupNodeId == table.id)
        .toList()
      ..sort((a, b) => Utilities.naturalCompare(a.title, b.title));
    final defaultId = controller.snapshot.groupProducts[table.id];
    final mixed = members.any((seat) => seat.productId != defaultId);
    final blockers =
        members.where((seat) => controller.isProtected(seat.nodeId)).length;
    final theme = Theme.of(context);
    final statusColor = mixed || defaultId == null
        ? theme.colorScheme.onSurfaceVariant
        : ThemeConfig.greenColor(context);
    final showSeats = _showIndividualCommercialSeats || mixed;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BlueprintProductDetail(
          title: BlueprintStrings.groupDefaultProduct,
          productText: _productText(defaultId),
          status: mixed
              ? BlueprintStrings.statusMixed
              : defaultId == null
                  ? BlueprintStrings.noProductAssigned
                  : BlueprintStrings.statusUniform,
          statusIcon: mixed
              ? Icons.tune
              : defaultId == null
                  ? Icons.info_outline
                  : Icons.check_circle_outline,
          statusColor: statusColor,
          onTap: !_canEdit || _busy || blockers > 0
              ? null
              : () => _product(table.id, group: true),
        ),
        if (blockers > 0) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.people_outline,
                  size: 18, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(BlueprintStrings.protectedCount(blockers),
                      style: theme.textTheme.bodyMedium)),
            ]),
          ),
          if (_canEdit) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : () => _product(table.id, group: true, freeOnly: true),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: Text(BlueprintStrings.onlyFreeSeats)),
          ],
        ],
        const SizedBox(height: 8),
        SwitchListTile(
          key: const ValueKey('commercial-individual-seats'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(BlueprintStrings.customizeIndividualSeats,
              style: theme.textTheme.bodyMedium),
          value: showSeats,
          onChanged: mixed
              ? null
              : (value) {
                  _showIndividualCommercialSeats = value;
                  setState(() {});
                },
        ),
        if (showSeats) const Divider(height: 16),
        if (showSeats)
          for (final seat in members)
            ListTile(
              key: ValueKey('commercial-seat-${seat.nodeId}'),
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              leading: Icon(
                  controller.isProtected(seat.nodeId)
                      ? Icons.lock_clock
                      : Icons.event_seat,
                  size: 20),
              title: Text(seat.title),
              subtitle: Text(_productText(seat.productId),
                  overflow: TextOverflow.ellipsis),
              trailing: _canEdit
                  ? IconButton(
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      tooltip: BlueprintStrings.editProduct,
                      onPressed: _busy || controller.isProtected(seat.nodeId)
                          ? null
                          : () => _product(seat.nodeId, group: false),
                    )
                  : null,
              onTap:
                  _busy ? null : () => _setCommercialSelection({seat.nodeId}),
            ),
        if (members.isEmpty) Text(BlueprintStrings.emptyGroup),
      ],
    );
  }

  Set<String> get _detailSeatIds => {
        for (final seat in controller.snapshot.seatBindings.values)
          if (_commercialSelection.contains(seat.nodeId) ||
              _commercialSelection.contains(seat.groupNodeId))
            seat.nodeId,
      };

  List<TicketModel> _ticketsForSeats(Set<String> seatIds) {
    final tickets = <int, TicketModel>{};
    for (final id in seatIds) {
      final binding = controller.snapshot.seatBindings[id];
      final spot = controller.adapter.spots[binding?.spotId];
      final source = spot?.blueprint;
      final link = source?.orderProductTickets
          ?.where((item) => item.id == spot?.orderProductTicket)
          .firstOrNull;
      if (link == null) continue;
      final ticket = source?.tickets
          ?.where((item) => item.id == link.ticketId)
          .firstOrNull;
      if (ticket?.id == null ||
          const {OrderModel.stornoState, OrderModel.waitlistedState}
              .contains(ticket!.state)) continue;
      tickets[ticket.id!] = ticket;
    }
    return tickets.values.toList();
  }

  List<int> _temporaryHolds(Set<String> seatIds) => [
        for (final id in seatIds)
          if (controller.snapshot.seatBindings[id] case final binding?)
            if (binding.spotId != null &&
                controller.adapter.spots[binding.spotId]?.orderProductTicket ==
                    null &&
                {BlueprintSeatState.selected, BlueprintSeatState.selectedByMe}
                    .contains(controller.adapter.state(binding)))
              binding.spotId!,
      ];

  Future<void> _releaseTemporaryHolds() async {
    if (!_canOrder || _busy) return;
    final session = controller;
    final seats = Set<String>.from(_detailSeatIds);
    final ids = _temporaryHolds(seats);
    if (ids.isEmpty) return;
    setState(() => _operationPending = true);
    try {
      final preview = await DbTickets.previewBlueprintHolds(
          session.snapshot.occasionId, ids);
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      if (!preview.canApply)
        throw BlueprintCommandRejection(
            409, {'reason': 'BLUEPRINT_SEAT_ORDERED'});
      if (preview.activeHoldCount == 0) {
        await _refresh();
        return;
      }
      final confirmed = await DialogHelper.showConfirmationDialogRich(
        context: context,
        title: BlueprintStrings.releaseTemporaryReservation,
        confirmButtonText: BlueprintStrings.releaseTemporaryReservation,
        content: SizedBox(
            width: 360,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(BlueprintStrings.releaseTemporaryReservationConfirm),
              const SizedBox(height: 12),
              Text(BlueprintStrings.releaseTemporaryReservationPreview(
                  preview.activeHoldCount, preview.affectedSpotIds.length)),
              const SizedBox(height: 8),
              SizedBox(
                  height: (preview.seats.length * 28.0)
                      .clamp(56.0, 240.0)
                      .toDouble(),
                  child: ListView.builder(
                      itemCount: preview.seats.length,
                      itemBuilder: (context, index) {
                        final seat = preview.seats[index];
                        return Text(seat.title ?? '#${seat.id}');
                      })),
            ])),
      );
      if (!mounted ||
          !confirmed ||
          !_canOrder ||
          !identical(session, controller)) return;
      await DbTickets.releaseBlueprintHolds(preview);
      await _refresh();
    } catch (error) {
      if (mounted)
        setState(() => _message = BlueprintStrings.layoutErrorMessage(error));
    } finally {
      if (mounted) setState(() => _operationPending = false);
    }
  }

  Future<void> _cancelSelectedTickets() async {
    if (!_canOrder || _busy) return;
    final session = controller;
    final blueprintId = session.snapshot.blueprintId;
    if (blueprintId == null) return;
    // Capture the complete selection. The server expands atomic units and
    // rejects protected/free selections instead of silently narrowing a batch.
    final ids = [
      for (final node in _detailSeatIds)
        if (controller.snapshot.seatBindings[node]?.spotId case final int id) id
    ];
    if (ids.isEmpty) return;
    setState(() => _operationPending = true);
    try {
      final recovered = await DbTickets.recoverBlueprintCancellation(
          session.snapshot.occasionId, blueprintId);
      if (recovered != null) {
        await _refresh();
        if (mounted) await showTicketCancellationUpdates(context, recovered);
        return;
      }
      final preview = await DbTickets.previewBlueprintCancellation(
          session.snapshot.occasionId, blueprintId, ids);
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      final flow = CancellationFlow();
      final policies = Map.fromEntries(await Future.wait(preview.orders.map(
        (order) async => MapEntry(order.orderId, await flow.load(order.orderId)),
      )));
      if (!mounted || !_canOrder || !identical(session, controller)) return;
      if (policies.values.any((policy) => policy['configured'] == true)) {
        final legacy = <int>[];
        for (final order in preview.orders) {
          final tickets = preview.seats.where((seat) => seat['orderId'] == order.orderId)
            .map((seat) => seat['ticketId'] as int).toSet().toList();
          final policy = policies[order.orderId]!;
          if (policy['configured'] == true && tickets.isNotEmpty) {
            await flow.open(context, order.orderId, policy, tickets: tickets, label: order.orderId.toString());
            if (!mounted || !_canOrder || !identical(session, controller)) return;
          } else {
            legacy.addAll(tickets);
          }
        }
        if (legacy.isNotEmpty) {
          final confirmLegacy = await showDialog<bool>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: Text(BlueprintStrings.cancelReservation),
              content: Text(OrderItemStrings.cancelItemsConfirmationText),
              actions: [
                TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(CommonStrings.back)),
                FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(BlueprintStrings.cancelReservation)),
              ],
            ),
          );
          if (!mounted || !_canOrder || !identical(session, controller)) return;
          if (confirmLegacy == true) {
            final outcome = await DbTickets.stornoTickets(legacy);
            if (mounted) await showTicketCancellationUpdates(context, outcome);
          }
          await _refresh();
          return;
        }
        await _refresh();
        return;
      }
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
                  title: Text(BlueprintStrings.cancelReservation),
                  content: SizedBox(
                      width: 560,
                      child: SingleChildScrollView(
                          child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                            Text(OrderItemStrings.cancelItemsConfirmationText),
                            for (final seat in preview.seats)
                              ListTile(
                                  title: Text(seat['title'] as String? ??
                                      '#${seat['spotId']}'),
                                  subtitle: Text(
                                      '${BlueprintStrings.ticketLabel}: ${seat['ticketId']} - ${BlueprintStrings.orderLabel} ${seat['orderId']} - #${seat['blueprintId']}')),
                            for (final order in preview.orders)
                              ListTile(
                                  title: Text(
                                      '${BlueprintStrings.orderLabel} ${order.orderId}'),
                                  subtitle: Text(
                                      '${Utilities.formatPrice(context, double.parse(order.beforeAmount), currencyCode: order.currencyCode)} → ${Utilities.formatPrice(context, double.parse(order.afterAmount), currencyCode: order.currencyCode)}'),
                                  trailing: Text(Utilities.formatPrice(
                                      context, double.parse(order.delta),
                                      currencyCode: order.currencyCode))),
                          ]))),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(dialogContext, false),
                        child: Text(CommonStrings.storno)),
                    FilledButton(
                        onPressed: () => Navigator.pop(dialogContext, true),
                        child: Text(BlueprintStrings.cancelReservation))
                  ]));
      if (!mounted ||
          confirmed != true ||
          !_canOrder ||
          !identical(session, controller)) return;
      final outcome = await DbTickets.cancelBlueprintTickets(preview);
      await _refresh();
      if (mounted) await showTicketCancellationUpdates(context, outcome);
    } catch (error) {
      if (mounted)
        setState(() => _message = BlueprintStrings.layoutErrorMessage(error));
    } finally {
      if (mounted) setState(() => _operationPending = false);
    }
  }

  Widget _reservationDetails(Map<String, LayoutNode> tables) {
    final byId = {
      for (final node in controller.layout.document.nodes) node.id: node
    };
    final grouped = <String, List<String>>{};
    for (final id in _commercialSelection) {
      if (byId[id] == null) continue;
      final owner = controller.snapshot.seatBindings[id]?.groupNodeId ?? id;
      grouped.putIfAbsent(owner, () => []).add(id);
    }
    final seats = _detailSeatIds;
    final tickets = _canOrder ? _ticketsForSeats(seats) : <TicketModel>[];
    final showParentNavigation = grouped.length == 1 &&
        _commercialSelection.length == 1 &&
        !_commercialSelection.contains(grouped.keys.single) &&
        tables.containsKey(grouped.keys.single);
    return Column(
      key: const ValueKey('commercial-detail-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
            child: Row(children: [
              Expanded(
                  child: Text(BlueprintStrings.manageSeats,
                      style: Theme.of(context).textTheme.titleMedium)),
              if (_commercialSelection.isNotEmpty)
                IconButton(
                    tooltip: CommonStrings.close,
                    onPressed: _busy ? null : () => _setCommercialSelection({}),
                    icon: const Icon(Icons.close, size: 20)),
            ])),
        const Divider(height: 1),
        Expanded(
            child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (grouped.isEmpty)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(BlueprintStrings.selectTableOrSeat)),
            if (_commercialSelection.length > 1 && _canEdit) ...[
              Text(BlueprintStrings.selectedCount(seats.length)),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                  key: const ValueKey('commercial-selection-product'),
                  onPressed: _busy ? null : _bulkProduct,
                  icon: const Icon(Icons.sell_outlined, size: 18),
                  label: Text(BlueprintStrings.assignSelectionProduct)),
              const SizedBox(height: 16),
            ],
            if (showParentNavigation)
              Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                      key: const ValueKey('commercial-detail-back'),
                      onPressed: _busy
                          ? null
                          : () =>
                              _setCommercialSelection({grouped.keys.single}),
                      icon: const Icon(Icons.arrow_back, size: 18),
                      label: Text(BlueprintStrings.backToGroup(
                          tables[grouped.keys.single]!.label)))),
            for (final entry in grouped.entries) ...[
              if (!showParentNavigation) ...[
                if (tables.containsKey(entry.key) &&
                    entry.value.contains(entry.key))
                  _commercialName(tables[entry.key]!,
                      style: Theme.of(context).textTheme.titleSmall)
                else if (byId[entry.key]?.kind == 'capacityArea')
                  _commercialName(byId[entry.key]!,
                      style: Theme.of(context).textTheme.titleSmall)
                else
                  Text(
                      tables[entry.key]?.label ??
                          byId[entry.key]?.label ??
                          BlueprintStrings.manageSeats,
                      style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 12),
              ],
              if (entry.value.contains(entry.key) &&
                  tables.containsKey(entry.key))
                _groupProductDetail(tables[entry.key]!)
              else
                for (final id in entry.value)
                  if (byId[id]!.kind == 'capacityArea')
                    _areaDetail(byId[id]!)
                  else
                    _inspector(context, byId[id]!),
              const SizedBox(height: 16),
              if (grouped.length > 1) const Divider(height: 24),
            ],
            if (_canOrder && _temporaryHolds(seats).isNotEmpty) ...[
              const Divider(height: 24),
              OutlinedButton.icon(
                key: const ValueKey('commercial-release-holds'),
                onPressed: _busy ? null : _releaseTemporaryHolds,
                icon: const Icon(Icons.lock_open_outlined, size: 18),
                label: Text(BlueprintStrings.releaseTemporaryReservation),
              ),
            ],
            if (tickets.isNotEmpty) ...[
              const Divider(height: 24),
              OutlinedButton.icon(
                  key: const ValueKey('commercial-cancel-tickets'),
                  style: OutlinedButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error),
                  onPressed: _busy ? null : _cancelSelectedTickets,
                  icon: const Icon(Icons.event_busy_outlined, size: 18),
                  label: Text(BlueprintStrings.cancelReservation)),
            ],
          ]),
        )),
      ],
    );
  }

  Widget _reservationsPanel(Map<String, LayoutNode> tables) {
    final areas = controller.layout.document.nodes
        .where((node) => node.kind == 'capacityArea')
        .toList();
    final selectedGroups = {
      ..._selectedCommercialGroups,
      for (final id in _commercialSelection)
        if (controller.snapshot.seatBindings[id]?.groupNodeId != null)
          controller.snapshot.seatBindings[id]!.groupNodeId!,
    };
    return Column(
      key: const ValueKey('blueprint-reservations-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (areas.isNotEmpty) ...[
                  Text(BlueprintStrings.standingAreas,
                      style: Theme.of(context).textTheme.titleMedium),
                  for (final area in areas)
                    _commercialNodeRow(
                      node: area,
                      selected: _commercialSelection.contains(area.id),
                      summary: _productText(
                          controller.snapshot.areaBindings[area.id]?.productId),
                      count: controller.areaCapacity(area.id),
                      icon: Icons.people_outline,
                    ),
                  const Divider(),
                ],
                Row(children: [
                  Expanded(
                      child: Text(BlueprintStrings.tablesTitle,
                          style: Theme.of(context).textTheme.titleMedium)),
                  if (_canEdit) ...[
                    IconButton(
                        key: const ValueKey('commercial-undo'),
                        tooltip: VenueLayoutStrings.text(context, 'Undo'),
                        onPressed: _busy || !controller.layout.canUndo
                            ? null
                            : controller.layout.undo,
                        icon: const Icon(Icons.undo, size: 18)),
                    IconButton(
                        key: const ValueKey('commercial-redo'),
                        tooltip: VenueLayoutStrings.text(context, 'Redo'),
                        onPressed: _busy || !controller.layout.canRedo
                            ? null
                            : controller.layout.redo,
                        icon: const Icon(Icons.redo, size: 18)),
                  ],
                ]),
                Text(BlueprintStrings.tableSelectionHint,
                    style: Theme.of(context).textTheme.bodySmall),
                if (tables.isEmpty) Text(BlueprintStrings.noTables),
                for (final table in tables.values)
                  _commercialTableRow(table, selectedGroups.contains(table.id)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  String _tableTooltip(LayoutNode table) {
    final id = _commercialId(table);
    final members = controller.snapshot.seatBindings.values
        .where((seat) => seat.groupNodeId == id)
        .toList();
    final products = members.map((seat) => seat.productId).toSet();
    return [
      controller.layout.document.nodes
          .firstWhere((node) => node.id == id)
          .label,
      BlueprintStrings.seatCount(members.length),
      products.length > 1
          ? BlueprintStrings.mixedProducts
          : _productText(products.isEmpty
              ? controller.snapshot.groupProducts[id]
              : products.single),
    ].join('\n');
  }

  Map<String, dynamic> get _standingPresentations => {
        if (!_editingPlan)
          for (final binding in controller.snapshot.areaBindings.values)
            if (controller.adapter.areaOccupancy(binding) case final occupancy?)
              binding.nodeId: {
                'capacityOccupancy': occupancy,
                'tooltip': BlueprintStrings.standingAvailability(
                    occupancy.capacity - occupancy.occupied, occupancy.capacity),
              },
      };

  Map<String, dynamic> get _presentations => {
        if (!_editingPlan)
          for (final node in controller.layout.document.nodes)
            if (node.kind == 'table') node.id: {'tooltip': _tableTooltip(node)},
        for (final binding in controller.snapshot.seatBindings.values)
          binding.nodeId: {
            'label': binding.title,
            for (final entry
                in controller.adapter.publicPresentation(binding,
                    document: controller.layout.document).entries)
              if (!_editingPlan || entry.key != 'fill') entry.key: entry.value,
            'selected': controller.operationSelection.contains(binding.nodeId),
            'highlighted': (_seatingOpen && _seating!.compatible.any((s) => s.id == binding.spotId)) || _legendHover != null &&
                (_legendHover == BlueprintSeatState.selectedByMe
                    ? controller.operationSelection.contains(binding.nodeId)
                    : controller.adapter.state(binding) == _legendHover),
            'tooltip': !_editingPlan &&
                    _canOrder &&
                    controller.adapter.spots[binding.spotId] != null
                ? controller.adapter.spots[binding.spotId]!
                    .blueprintTooltip(context)
                : [
                    binding.title,
                    BlueprintStrings.seatState(
                        controller.adapter.state(binding).name),
                    _productText(binding.productId),
                  ].join('\n'),
            'accessibilityLabel':
                '${binding.title}, ${_productText(binding.productId)}, ${BlueprintStrings.seatState(controller.adapter.state(binding).name)}',
          },
      };

  Widget _modeSelector() => LayoutBuilder(builder: (context, constraints) {
        if (constraints.maxWidth < 400 ||
            MediaQuery.sizeOf(context).width < 700) {
          return PopupMenuButton<_BlueprintScreenMode>(
            key: const ValueKey('blueprint-screen-mode'),
            enabled: !_busy,
            initialValue: _screenMode,
            onSelected: _setScreenMode,
            itemBuilder: (context) => [
              PopupMenuItem(
                  key: const ValueKey('blueprint-reservations-mode'),
                  value: _BlueprintScreenMode.reservations,
                  child: Text(BlueprintStrings.reservationsAndOrders)),
              if (_canEdit)
                PopupMenuItem(
                    key: const ValueKey('blueprint-edit-mode'),
                    value: _BlueprintScreenMode.edit,
                    child: Text(BlueprintStrings.editPlan)),
            ],
            child: Container(
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8)),
              child: Row(children: [
                if (constraints.maxWidth >= 120) ...[
                  Icon(
                      _editingPlan
                          ? Icons.edit_outlined
                          : Icons.event_seat_outlined,
                      size: 20),
                  const SizedBox(width: 8),
                ],
                Expanded(
                    child: Text(
                        _editingPlan
                            ? BlueprintStrings.editPlan
                            : BlueprintStrings.reservationsAndOrders,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis)),
                const Icon(Icons.arrow_drop_down),
              ]),
            ),
          );
        }
        return ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: LayoutBuilder(
            builder: (context, constraints) =>
                SegmentedButton<_BlueprintScreenMode>(
              direction:
                  constraints.maxWidth < 400 ? Axis.vertical : Axis.horizontal,
              key: const ValueKey('blueprint-screen-mode'),
              showSelectedIcon: true,
              style: ButtonStyle(
                minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
                textStyle: WidgetStatePropertyAll(Theme.of(context)
                    .textTheme
                    .labelLarge
                    ?.copyWith(fontWeight: FontWeight.w600)),
                backgroundColor: WidgetStateProperty.resolveWith((states) =>
                    states.contains(WidgetState.selected)
                        ? Theme.of(context).colorScheme.primaryContainer
                        : Theme.of(context).colorScheme.surface),
                foregroundColor: WidgetStateProperty.resolveWith((states) =>
                    states.contains(WidgetState.disabled)
                        ? Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: .38)
                        : states.contains(WidgetState.selected)
                            ? Theme.of(context).colorScheme.onPrimaryContainer
                            : Theme.of(context).colorScheme.onSurfaceVariant),
                side: WidgetStatePropertyAll(BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant)),
              ),
              segments: [
                ButtonSegment(
                    value: _BlueprintScreenMode.reservations,
                    icon: const Icon(Icons.event_seat_outlined),
                    tooltip: BlueprintStrings.reservationsAndOrders,
                    label: Text(BlueprintStrings.reservationsAndOrders,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        key: const ValueKey('blueprint-reservations-mode'))),
                if (_canEdit)
                  ButtonSegment(
                      value: _BlueprintScreenMode.edit,
                      icon: const Icon(Icons.edit_outlined),
                      tooltip: BlueprintStrings.editPlan,
                      label: Text(BlueprintStrings.editPlan,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          key: const ValueKey('blueprint-edit-mode'))),
              ],
              selected: {_screenMode},
              onSelectionChanged:
                  _busy ? null : (modes) => _setScreenMode(modes.single),
            ),
          ),
        );
      });

  Set<String> get _blockableSeatIds {
    final ids = (controller.mode == BlueprintLayoutMode.block
            ? controller.operationSelection
            : _detailSeatIds)
        .where((id) => !controller.isProtected(id))
        .toSet();
    for (final unit in controller.layout.document.selectionUnits) {
      final members = Set<String>.from(unit['nodeIds'] as List? ?? const []);
      if (!members.any(ids.contains)) continue;
      if (members.any(controller.isProtected)) {
        ids.removeAll(members);
      } else {
        ids.addAll(members);
      }
    }
    return ids;
  }

  void _toggleSelectedBlocked() {
    final ids = _blockableSeatIds;
    if (_busy || !_canEdit || ids.isEmpty) return;
    final block =
        ids.any((id) => !controller.snapshot.seatBindings[id]!.blocked);
    _run(() async {
      controller.setBlockedForSeats(ids, block);
      controller.setMode(BlueprintLayoutMode.manage);
    });
  }

  Widget _reservationAction(
          {required Key key,
          required String label,
          required IconData icon,
          VoidCallback? onPressed}) =>
      TextButton.icon(
          key: key,
          onPressed: onPressed,
          icon: Icon(icon, size: 20),
          label: Text(label));

  Widget _blockAction() {
    final ids = _blockableSeatIds;
    final unblock = ids.isNotEmpty &&
        ids.every((id) => controller.snapshot.seatBindings[id]!.blocked);
    return _reservationAction(
      key: const ValueKey('blueprint-toggle-blocked'),
      onPressed:
          _busy ? null : () => _startOperation(BlueprintLayoutMode.block),
      icon: unblock ? Icons.lock_open_outlined : Icons.block_outlined,
      label:
          unblock ? BlueprintStrings.unblockSeats : BlueprintStrings.blockSeats,
    );
  }

  Widget _toolbarActions() {
    if (MediaQuery.sizeOf(context).width < 700) {
      if (_editingPlan || controller.mode != BlueprintLayoutMode.manage)
        return const SizedBox.shrink();
      final ids = _blockableSeatIds;
      final unblock = ids.isNotEmpty &&
          ids.every((id) => controller.snapshot.seatBindings[id]!.blocked);
      return Row(mainAxisSize: MainAxisSize.min, children: [
        if (_canOrder)
          IconButton(
              key: const ValueKey('blueprint-start-order'),
              tooltip: BlueprintStrings.orderAction,
              onPressed: _busy
                  ? null
                  : () => _startOperation(BlueprintLayoutMode.order),
              icon: const Icon(Icons.add_shopping_cart)),
        if (_canOrder || _canEdit)
          PopupMenuButton<String>(
            key: const ValueKey('blueprint-more-actions'),
            enabled: !_busy,
            onSelected: (action) {
              if (action == 'swap') _startOperation(BlueprintLayoutMode.swap);
              if (action == 'block') _startOperation(BlueprintLayoutMode.block);
            },
            itemBuilder: (context) => [
              if (_canOrder)
                PopupMenuItem(
                    value: 'swap',
                    key: const ValueKey('blueprint-start-swap'),
                    child: Text(BlueprintStrings.legendSwapSeats)),
              if (_canEdit)
                PopupMenuItem(
                    value: 'block',
                    key: const ValueKey('blueprint-toggle-blocked'),
                    child: Text(unblock
                        ? BlueprintStrings.unblockSeats
                        : BlueprintStrings.blockSeats)),
            ],
          ),
      ]);
    }
    return Wrap(
      key: const ValueKey('blueprint-toolbar-actions'),
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!_editingPlan &&
            _canOrder &&
            controller.mode == BlueprintLayoutMode.manage) ...[
          Tooltip(
            message: BlueprintStrings.legendCreateOrder,
            child: _reservationAction(
              key: const ValueKey('blueprint-start-order'),
              onPressed: _busy
                  ? null
                  : () => _startOperation(BlueprintLayoutMode.order),
              icon: Icons.add_shopping_cart,
              label: BlueprintStrings.orderAction,
            ),
          ),
          _reservationAction(
            key: const ValueKey('blueprint-start-swap'),
            onPressed:
                _busy ? null : () => _startOperation(BlueprintLayoutMode.swap),
            icon: Icons.swap_horiz,
            label: BlueprintStrings.legendSwapSeats,
          ),
        ],
        if (!_editingPlan &&
            _canEdit &&
            controller.mode == BlueprintLayoutMode.manage)
          _blockAction(),
      ],
    );
  }

  Widget? _operationPanel() {
    if (_editingPlan || controller.mode == BlueprintLayoutMode.manage)
      return null;
    final ordering = controller.mode == BlueprintLayoutMode.order;
    final blocking = controller.mode == BlueprintLayoutMode.block;
    final blockIds = blocking ? _blockableSeatIds : <String>{};
    final unblocking = blocking &&
        blockIds.isNotEmpty &&
        blockIds.every((id) => controller.snapshot.seatBindings[id]!.blocked);
    final title = blocking
        ? (unblocking
            ? BlueprintStrings.unblockSeats
            : BlueprintStrings.blockSeats)
        : (ordering
            ? BlueprintStrings.orderSelectionTitle
            : BlueprintStrings.legendSwapSeats);
    final totals = <String?, double>{};
    for (final id in controller.operationSelection) {
      final binding = controller.snapshot.seatBindings[id];
      final product =
          binding == null ? null : controller.adapter.product(binding);
      if (product?.price != null) {
        totals.update(product!.currencyCode, (v) => v + product.price!,
            ifAbsent: () => product.price!);
      }
    }
    final total = totals.isEmpty
        ? Utilities.formatPrice(context, 0)
        : totals.entries
            .map((e) =>
                Utilities.formatPrice(context, e.value, currencyCode: e.key))
            .join(' + ');
    final valid = !_busy &&
        (blocking
            ? _canEdit && blockIds.isNotEmpty
            : controller.selectedSpotIds.isNotEmpty &&
                (ordering || controller.selectedSpotIds.length == 2));
    return ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Material(
          key: const ValueKey('blueprint-operation-panel'),
          elevation: 8,
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant)),
          child: Padding(
              padding: const EdgeInsets.all(12),
              child: Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 16,
                runSpacing: 8,
                children: [
                  Icon(
                      blocking
                          ? (unblocking
                              ? Icons.lock_open_outlined
                              : Icons.block_outlined)
                          : ordering
                              ? Icons.shopping_cart_outlined
                              : Icons.swap_horiz,
                      color: Theme.of(context).colorScheme.primary),
                  Semantics(
                      liveRegion: true,
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                            Text(blocking
                                ? BlueprintStrings.selectedCount(
                                    blockIds.length)
                                : ordering
                                    ? '${BlueprintStrings.selectedCount(controller.operationSelection.length)} · $total'
                                    : '${controller.operationSelection.length} / 2'),
                          ])),
                  TextButton(
                      key: const ValueKey('blueprint-cancel-operation'),
                      onPressed: _busy ? null : _cancelOperation,
                      child: Text(CommonStrings.storno)),
                  if (ordering && FeatureService.isTicketPregenerationEnabled())
                    OutlinedButton.icon(
                        onPressed:
                            valid && controller.selectedSpotIds.length <= 200
                                ? _createBatch
                                : null,
                        icon: const Icon(Icons.confirmation_number_outlined),
                        label: Text(TicketBatchStrings.create)),
                  FilledButton(
                      key: const ValueKey('blueprint-confirm-operation'),
                      onPressed: !valid
                          ? null
                          : blocking
                              ? _toggleSelectedBlocked
                              : (ordering ? _order : _swap),
                      child: Text(blocking
                          ? title
                          : ordering
                              ? BlueprintStrings.confirmOrder
                              : BlueprintStrings.legendSwapSeats)),
                ],
              )),
        ));
  }

  Widget _seatHelp() => IconButton(
        key: const ValueKey('blueprint-help'),
        constraints: const BoxConstraints.tightFor(width: 24, height: 24),
        padding: EdgeInsets.zero,
        tooltip: BlueprintStrings.helpTitle,
        icon: const Icon(Icons.info_outline),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (context) => AppAlertDialog(
            title: Text(BlueprintStrings.helpTitle),
            content: BlueprintLayoutHelp(
              editing: _editingPlan,
              canEnterEdit: !_editingPlan &&
                  _canEdit &&
                  controller.mode == BlueprintLayoutMode.manage,
              legend: BlueprintLayoutLegend(
                  states: controller.snapshot.seatBindings.values
                      .map(controller.adapter.state)),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(CommonStrings.close))
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final tables = _commercialTables;
        return CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (!_editingPlan) _cancelOperation();
              }
            },
            child: Focus(
                focusNode: _hostFocus,
                autofocus: true,
                onKeyEvent: _hostHistoryKey,
                child: Scaffold(
                  body: SafeArea(
                      child: BlueprintEditorFeedback(
                          message: _message,
                          status: _saveFlight != null
                              ? CommonStrings.saving
                              : _savedNotice
                                  ? CommonStrings.saved
                                  : null,
                          saving: _saveFlight != null,
                          onDismiss: () => setState(() => _message = null),
                          child: Column(children: [
                            if (_seating != null && !_seatingOpen)
                              SeatingSummary(controller: _seating!, open: _openSeating,
                                onWaitlist: seatingRows(_seating?.workspace?['forms']).any((f) => f['link'] is String) ? _openSeatingWaitlist : null),
                            if (_assetsFailed)
                              TextButton(
                                  onPressed:
                                      _assetsPending ? null : _loadAssets,
                                  child: Text(CommonStrings.retry)),
                            Expanded(
                                child: AbsorbPointer(
                                    absorbing: _busy || _assetsFailed,
                                    child: SeatingWorkspaceFrame(active: _seatingOpen, panel: _seatingOpen ? SeatingPanel(
                                          controller: _seating!, onClose: () => setState(() => _seatingOpen = false),
                                          onWaitlist: seatingRows(_seating?.workspace?['forms']).any((f) => f['link'] is String) ? _openSeatingWaitlist : null,
                                          onCommitted: _refresh,
                                        ) : null, child: BlueprintPlanEditor(
                                        nativeTextPreview: _canEdit,
                                        controller: controller.layout,
                                        focusNodeIds: widget.focusNodeIds,
                                        focusRevision: widget.focusRevision,
                                        footerTrailing: _seatHelp(),
                                        canvasBottomOverlay: _seatingOpen ? null : _operationPanel(),
                                        canvasHeader: _editingPlan
                                            ? null
                                            : BlueprintLayoutLegend(
                                                compact: true,
                                                onHover: (state) => setState(
                                                    () => _legendHover = state),
                                                states: controller.snapshot
                                                    .seatBindings.values
                                                    .map(controller
                                                        .adapter.state),
                                              ),
                                        toolbarPrefix: _modeSelector(),
                                        toolbarLeading: _seatingOpen ? null : _toolbarActions(),
                                        onRenameNode: _renameFromInspector,
                                        loadTextResources: () => _fonts,
                                        occasionId:
                                            controller.snapshot.occasionId,
                                        busy: _busy,
                                        onBusyChanged: (busy) {
                                          if (mounted)
                                            setState(
                                                () => _operationPending = busy);
                                        },
                                        toolbarTrailing: _canEdit
                                            ? Container(
                                                margin:
                                                    const EdgeInsetsDirectional
                                                        .only(start: 8),
                                                padding:
                                                    const EdgeInsetsDirectional
                                                        .only(start: 8),
                                                decoration: BoxDecoration(
                                                  border: BorderDirectional(
                                                      start: BorderSide(
                                                          color: Theme.of(
                                                                  context)
                                                              .colorScheme
                                                              .outlineVariant)),
                                                ),
                                                child: EditorActionBar(
                                                  inline: true,
                                                  hasChanges:
                                                      controller.isDirty,
                                                  enabled: !_busy,
                                                  onSave: () => _run(_save),
                                                  onDiscard: () => _run(
                                                      () async =>
                                                          controller.cancel()),
                                                ),
                                              )
                                            : null,
                                        libraryOverride: _seatingOpen || _editingPlan ? null : _reservationsPanel(tables),
                                        inspectorOverride: _seatingOpen ? const SizedBox.shrink() : _editingPlan
                                            ? null
                                            : _reservationDetails(tables),
                                        viewSelection: _seatingOpen ? {
                                          for (final seat in controller.snapshot.seatBindings.values)
                                            if (_seating!.pairs.values.any((p) => p.targetSpotId == seat.spotId)) seat.nodeId,
                                        } : _editingPlan
                                            ? null
                                            : controller.mode ==
                                                    BlueprintLayoutMode.manage
                                                ? _commercialSelection
                                                : controller.operationSelection,
                                        onViewSelectionChanged: _seatingOpen ? (selection) {
                                          if (selection.isEmpty) return;
                                          final spotId = controller.snapshot.seatBindings[selection.last]?.spotId;
                                          if (spotId != null) _seating!.pair(spotId);
                                        } : _editingPlan
                                            ? null
                                            : _selectCommercialFromCanvas,
                                        viewSelectionTarget:
                                            _seatingOpen ? (id) => id : _viewSelectionTarget,
                                        viewSelectableIds: _seatingOpen ? {
                                          for (final seat in controller.snapshot.seatBindings.values)
                                            if (_seating!.selectableSpotIds.contains(seat.spotId)) seat.nodeId,
                                        } : _editingPlan
                                            ? null
                                            : {
                                                for (final node in controller
                                                    .layout.document.nodes)
                                                  if (node.kind == 'seat' ||
                                                      node.kind ==
                                                          'capacityArea' ||
                                                      (controller.mode ==
                                                              BlueprintLayoutMode
                                                                  .manage &&
                                                          (node.kind ==
                                                                  'table' ||
                                                              tables.containsKey(
                                                                  node.id))))
                                                    node.id,
                                              },
                                        readOnlyLabelNodeIds: {
                                          for (final node in controller
                                              .layout.document.nodes)
                                            if (const {
                                                  'seat',
                                                  'table',
                                                  'capacityArea'
                                                }.contains(node.kind) ||
                                                tables.containsKey(node.id))
                                              node.id,
                                        },
                                        seatPresentation: _presentations,
                                        capacityPresentation: _standingPresentations,
                                        interactionEnabled: _editingPlan,
                                        showGallery: _editingPlan && _canEdit,
                                        onEditRequested: !_seatingOpen && !_editingPlan &&
                                                _canEdit &&
                                                controller.mode ==
                                                    BlueprintLayoutMode.manage
                                            ? _editFromCanvas
                                            : null,
                                        onNodeActivated:
                                            controller.activateNode)))),
                          ]))),
                )));
      });
}
