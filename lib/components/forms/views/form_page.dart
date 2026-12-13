import 'package:festapp_core/formatting.dart';

import 'dart:convert';

import 'package:fstapp/components/features/feature_constants.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/components/discount_codes/discount_strings.dart';
import 'package:fstapp/components/discount_codes/discount_code_entry.dart';

import '../form_opening_timer.dart';
import '../sale_opening_location_stub.dart'
    if (dart.library.js_interop) '../sale_opening_location_web.dart';
import '../sale_opening_strings.dart';
import '../widgets_view/sale_opening_notification.dart';
import '../form_appearance_theme.dart';

import '../payment_quote_refresh.dart';

import 'package:intl/intl.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/components/blueprint/blueprint_layout_adapter.dart';
import 'package:fstapp/components/forms/reservation_capability_store.dart';

import '../widgets_view/form_total_price.dart';
import '../models/verified_organization_identity.dart';
import '../payment_method_strings.dart';
import '../models/holder_models/field_holder.dart';
import '../widgets_view/organization_identity_footer.dart';

import 'package:fstapp/components/forms/models/form_presentation.dart';
import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/forms/order_overview_strings.dart';

import 'customer_order_overview.dart';

import 'package:fstapp/components/payments/payment_browser_stub.dart'
    if (dart.library.html) 'package:fstapp/components/payments/payment_browser_web.dart'
    if (dart.library.js_interop) 'package:fstapp/components/payments/payment_browser_web.dart';
import 'package:fstapp/components/forms/waitlist_commands.dart';
import 'package:fstapp/components/forms/waitlist_strings.dart';
import 'package:fstapp/components/forms/models/holder_models/form_ticket_model.dart';
import 'package:fstapp/services/dialog_helper.dart';

import 'dart:async';

import 'package:fstapp/components/forms/widgets_view/presale_content.dart';
import 'package:fstapp/components/fonts/form_font_catalog.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/inventory/views/inventory_strings.dart';

import 'package:auto_route/auto_route.dart';
import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/blueprint/blueprint_seat.dart';
import 'package:fstapp/components/blueprint/seat_reservation/widgets/seat_reservation_widget.dart';
import 'package:fstapp/components/forms/views/reservation_page.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/components/forms/form_session.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/forms/db_forms.dart';
import 'package:fstapp/components/eshop/db_orders.dart';
import 'package:fstapp/components/forms/views/order_preview_screen.dart';
import 'package:fstapp/components/forms/widgets_view/form_helper.dart';
import 'package:fstapp/components/forms/widgets_view/option_field_helper.dart';

import '../../features/feature_service.dart';

import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/buttons_helper.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/components/html/html_view.dart';

import '../models/holder_models/form_holder.dart';
import '../models/holder_models/ticket_holder.dart';
import '../form_strings.dart';
import '../widgets_view/form_page_fields.dart';
import '../widgets_view/product_buyer_inputs.dart';
import 'order_finish_screen.dart';

@RoutePage()
class FormPage extends StatefulWidget {
  static const ROUTE = "form";

  String? formLink;
  final String? offerId;
  final int? waitlistOrderId;
  FormPage({
    super.key,
    @pathParam this.formLink,
    this.offerId,
    this.waitlistOrderId,
  });

  @override
  _FormPageState createState() => _FormPageState();
}

class _FormPageState extends State<FormPage> {
  final _waitlist = WaitlistCommands();
  Map<String, dynamic>? _offerBundle;
  CustomerOrderScope? _overviewScope;
  bool _showOverview = false;
  bool _overviewAccessFailed = false;
  String? _offerId;
  int? _waitlistOrderId;
  String? _waitlistToken;
  final Set<int> _selectedTicketIds = {};
  final Map<int, FormTicketModel> _ticketDrafts = {};
  String? _waitlistMessage;
  bool _demoCompleted = false;
  FormBundle? _changedCapacityForm;
  String? _paymentChangeReason;
  bool _definitionChanged = false;
  bool _checkingPage = false;
  bool get _paymentReviewRequired => _paymentChangeReason != null;
  bool _refreshingChangedForm = false;
  bool _isLoading = false;
  bool _submittingOrder = false;
  bool _formNotAvailable = false;
  int _formLoadGeneration = 0;
  bool _formLoadFailed = false;
  FormFontCatalog? _fonts;
  bool _fontLoadFailed = false;

  Map<String, dynamic>? formResult;
  FormHolder? formHolder;
  FormBundle? form;
  VerifiedOrganizationIdentity? _terminalIdentity;
  FormSession? formSession;

  var _formKey = GlobalKey<FormBuilderState>();
  final ScrollController _scrollController = ScrollController();

  final _discountCodeController = TextEditingController();
  Map<String, dynamic>? _discountQuote;
  String? _discountError;
  bool _discountBusy = false;
  bool get _previewOnly =>
      RightsService.canSeeReservations() &&
      context.routeData.queryParams
              .get('preview', false)
              .toString()
              .toLowerCase() ==
          'true';
  bool get _discountEnabled =>
      form != null &&
      !form!.demoSimulation &&
      !_previewOnly &&
      (!form!.definition.isWaitlist || _offerBundle != null) &&
      FeatureService.isFeatureEnabled(
        FeatureConstants.discountCodes,
        features: form!.occasion?.features,
      );

  Future<bool> _quoteDiscount() async {
    if (_discountCodeController.text.trim().isEmpty) {
      _discountQuote = null;
      return true;
    }
    if (_discountBusy || formHolder == null) return false;
    setState(() {
      _discountBusy = true;
      _discountError = null;
    });
    try {
      _formKey.currentState?.save();
      final quotedHolder = formHolder!;
      final input = FormHelper.replaceSpotWithId(
        FormHelper.getDataFromForm(quotedHolder),
      )..['form'] = form!.definition.key;
      final selection = jsonEncode(input['ticket']);
      final quotedCode = _discountCodeController.text.trim();
      input['discount'] = {'code': quotedCode};
      final response = await Supabase.instance.client.rpc(
        'quote_order_discount',
        params: {'p_input': input},
      );
      if (!mounted ||
          formHolder != quotedHolder ||
          quotedCode != _discountCodeController.text.trim())
        return false;
      final current = FormHelper.replaceSpotWithId(
        FormHelper.getDataFromForm(quotedHolder),
      );
      if (jsonEncode(current['ticket']) != selection) {
        setState(() {
          _discountQuote = null;
          _discountError = DiscountStrings.text('changed');
        });
        return false;
      }
      if (response['code'] != 200) {
        setState(() {
          _discountQuote = null;
          _discountError = DiscountStrings.text(
            response['reason'] ?? 'invalid',
          );
        });
        return false;
      }
      setState(
        () => _discountQuote = Map<String, dynamic>.from(response['quote']),
      );
      return true;
    } catch (_) {
      if (mounted)
        setState(() {
          _discountQuote = null;
          _discountError = DiscountStrings.text('invalid');
        });
      return false;
    } finally {
      if (mounted) setState(() => _discountBusy = false);
    }
  }

  bool _isSeatReservationVisible = false;
  bool _isOrderPreviewVisible = false;
  Completer<List<BlueprintSeat>?>? _seatReservationCompleter;
  StreamSubscription<dynamic>? _popStateSubscription;
  bool _isClosingProgrammatically = false;

  FormOpeningTimer? _saleOpeningTimer;
  Map<String, String>? _saleOpeningScope;
  bool _dependenciesInitialized = false;

  @override
  void dispose() {
    _discountCodeController.dispose();
    _popStateSubscription?.cancel();
    _saleOpeningTimer?.cancel();
    formSession?.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies(); // Call super FIRST

    // This ensures that if the widget rebuilds (e.g., from pop state),
    // we don't re-trigger the data load, but we do re-subscribe the listener.
    if (_dependenciesInitialized) {
      _popStateSubscription?.cancel();
      _popStateSubscription = RouterService.onPopState.listen(_handlePopState);
      return;
    }

    if (widget.formLink == null && context.routeData.hasPendingChildren) {
      widget.formLink = context.routeData.pendingChildren[0].params.getString(
        "formLink",
      );
    }

    _saleOpeningScope = consumeSaleOpeningLocation();
    // Call loadData, but DO NOT await it.
    // `loadData` correctly sets _isLoading, and the `build` method
    // will show a CircularProgressIndicator. This is the correct pattern.
    loadData();

    // Add the popstate listener from RouterService
    _popStateSubscription?.cancel(); // Cancel any old one
    _popStateSubscription = RouterService.onPopState.listen(_handlePopState);

    _dependenciesInitialized = true; // Mark as initialized
  }

  /// Handles browser back/forward events
  void _handlePopState(dynamic event) {
    if (_isClosingProgrammatically) {
      // This was a "Confirm" click from _hideSeatReservation or _hideOrderPreview.
      // The history is popped, and the overlay is already closing.
      // We just reset the flag and do nothing.
      _isClosingProgrammatically = false;
      _replaceOverviewUrl();
      return;
    }

    if (_isOrderPreviewVisible) {
      // Browser Back clicked while Order Preview is open.
      // URL is already popped. We just need to close the sheet and update state.
      // We set the flag to false BEFORE popping to prevent whenComplete from triggering _hideOrderPreview.
      setState(() {
        _isOrderPreviewVisible = false;
      });
      Navigator.of(context).pop();
      return;
    }

    // This was a "Browser Back" click.
    if (_isSeatReservationVisible) {
      if (formHolder?.controller?.reservationPending == true) {
        RouterService.pushOverlayState('seat-reservation');
        return;
      }
      // The overlay is visible, so this pop event must close it.
      // This handles both the "Confirm" case (if user uses fwd/back)
      // and the "Cancel" case (where user hits back to clear the hash).
      setState(() {
        _isSeatReservationVisible = false;
      });

      if (_seatReservationCompleter != null &&
          !_seatReservationCompleter!.isCompleted) {
        // User wants browser back to function as a "Confirm"
        formSession?.confirmSeatSelection();
        _seatReservationCompleter!.complete(formSession?.currentSeats);
      }
      _seatReservationCompleter = null;
    }
    // If the overlay is *not* visible, this pop event was
    // just cleaning up a dangling state from a "Cancel".
    // We don't need to do anything. The browser handles the URL.
  }

  Future<List<BlueprintSeat>?> _showSeatReservation(List<BlueprintSeat> seats) {
    if (_isSeatReservationVisible) return _seatReservationCompleter!.future;

    // Push a new history state via RouterService
    RouterService.pushOverlayState('seat-reservation');

    formSession!.startSeatSelection();
    // No need to updateSeats(seats) here as we are just opening it,
    // unless 'seats' differs from what's in ticket holder which shouldn't happen if we strictly follow ticket holder.
    // However, if the caller passed explicit seats (like from a specific ticket edit), we might want to respect that?
    // In `TicketFieldBuilder`, it passes `ticket.tickets.map((t) => t.seat!).toList()`.
    // Since we are using ticket holder as truth, we should be fine.

    setState(() {
      _isSeatReservationVisible = true;
    });

    _seatReservationCompleter = Completer<List<BlueprintSeat>?>();

    return _seatReservationCompleter!.future;
  }

  /// Hides the SeatReservationWidget and resolves the completer
  void _hideSeatReservation(List<BlueprintSeat>? seats) {
    if (!_isSeatReservationVisible ||
        (seats != null && formHolder?.controller?.reservationPending == true))
      return;
    _isClosingProgrammatically = true;
    RouterService.goBackProgrammatically();

    setState(() {
      _isSeatReservationVisible = false;
    });
    // If seats is null, it's a cancel (back button logic handles confirm via completer check above?)
    // Wait, _hideSeatReservation is called by US manually OR by history pop?
    // If `seats` is NOT null, it's a confirm.
    if (seats != null) {
      formSession!.confirmSeatSelection();
    } else {
      formSession!.cancelSeatSelection();
    }

    // Complete the future with the result (null for cancel, list for confirm)
    if (_seatReservationCompleter != null &&
        !_seatReservationCompleter!.isCompleted) {
      _seatReservationCompleter!.complete(seats);
    }
    _seatReservationCompleter = null;
  }

  void _hideOrderPreview() {
    // This is called when we want to forcefully close the sheet and history (e.g. submit success),
    // OR when the sheet has already closed (swipe/close button) and we just need to sync history.
    if (!_isOrderPreviewVisible) return;

    _isClosingProgrammatically = true;
    RouterService.goBackProgrammatically();

    setState(() {
      _isOrderPreviewVisible = false;
    });
  }

  Widget _buildSeatReservationOverlay() {
    if (!_isSeatReservationVisible) return const SizedBox.shrink();

    return Positioned.fill(
      child: Container(
        color: ThemeConfig.dddBackground, // Dim background
        child: Center(
          child: SeatReservationWidget(
            secret: formHolder!.controller!.secret!,
            formDataKey: formHolder!.controller!.formKey!,
            blueprintId: formHolder!.controller!.blueprintId!,
            demoSimulation: form!.demoSimulation || _previewOnly,
            selectedSeats: formSession!.currentSeats,
            maxTickets: formHolder!.getTicket()?.maxTickets,
            selectedAreaQuantity: (id) => formSession!.areaQuantity(id),
            onQuantityRequested: (binding, quantity, available, product) async {
              formSession!.setAreaQuantity(
                binding,
                quantity,
                available: available,
                product: product,
              );
            },
            onPendingChanged: (pending) {
              formHolder!.controller!.reservationPending = pending;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) setState(() {});
              });
            },
            beforeReservationRequest:
                formHolder!.controller!.rememberReservation,
            onSessionChanged: formHolder!.controller!.updateReservationSession,
            onSelectionChanged: (sts) {
              formSession!.updateSeats(sts);
            },
            onCloseSeatReservation:
                formHolder!.controller!.onCloseSeatReservation!,
          ),
        ),
      ),
    );
  }

  double get _contribution => formSession?.contribution ?? 0;

  double _totalWithDiscount(Map<String, dynamic>? discount) {
    final discounted = discount?['net'] as num?;
    return discounted != null
        ? discounted.toDouble() + _contribution
        : formSession?.totalPrice ?? 0;
  }

  Widget _buildPriceAndTicketInfo() {
    if ((formSession?.totalPrice ?? 0) <= 0)
      return SizedBox(); // Do not display if total price is 0

    // Visual-only meta-surcharge totals (per currency). Never affect totalPrice.
    final metaLines = OptionFieldHelper.formatMetaSurchargeSumLines(
      context,
      formSession?.metaSurchargeSums ?? const {},
    );

    final price = FormTotalPrice(
      amount: _totalWithDiscount(_discountQuote),
      discounted: _discountQuote != null,
      fractional: _contribution > 0,
      currencyCode: formHolder!.controller!.currencyCode,
      payments: form?.definition.payments,
      style: const TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.bold,
        color: Colors.white,
      ),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
      decoration: BoxDecoration(
        color: form?.definition.primaryColor != null
            ? Color(form!.definition.primaryColor!)
            : Theme.of(context).primaryColor,
        borderRadius: BorderRadius.circular(8.0),
        boxShadow: [BoxShadow(blurRadius: 5, color: Colors.black26)],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                "${formSession?.totalTickets ?? 0}x",
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.local_activity, color: Colors.white, size: 24),
              const SizedBox(width: 10),
              price,
            ],
          ),
          for (final line in metaLines)
            Padding(
              padding: const EdgeInsets.only(top: 2.0),
              child: Text(
                line,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<bool> _checkRoomCapacity() async {
    final definition = form!.definition;
    if (definition.demoSimulation ||
        (definition.isWaitlist && _offerId == null)) {
      return true;
    }
    final roomProducts = <String>{
      for (final field in definition.relatedFields)
        for (final product
            in field.productType?.products ?? const <ProductModel>[])
          if (product.requiresRoomSex) product.id.toString(),
    };
    if (roomProducts.isEmpty) return true;
    final holder = formHolder!;
    final startingPage = holder.activePage;
    final snapshot = FormHelper.getDataFromForm(holder);
    final people = <Map<String, dynamic>>[];
    for (final ticket in (snapshot['ticket'] as List? ?? const [])) {
      final products = <String>[];
      String? sex;
      for (final answer in (ticket['fields'] as List? ?? const [])) {
        final product = switch (answer['product_type']) {
          FormOptionProductModel(:final id) => id,
          String id => id,
          int id => id.toString(),
          _ => null,
        };
        if (product != null && roomProducts.contains(product)) {
          products.add(product);
        }
        if (answer['sex'] is String) sex = answer['sex'] as String;
      }
      people.add({'sex': sex, 'products': products});
    }
    if (!people.any((person) => (person['products'] as List).isNotEmpty)) {
      return true;
    }

    var message = InventoryStrings.roomCheckFailed;
    try {
      final result = await Supabase.instance.client
          .rpc(
            'check_form_room_capacity',
            params: {
              'p_form_key': definition.key,
              'p_people': people,
              if (_offerId != null) 'p_offer_id': _offerId,
              if (_offerId != null) 'p_offer_token': _waitlistToken,
            },
          )
          .timeout(const Duration(seconds: 8));
      if (!mounted ||
          formHolder != holder ||
          jsonEncode(FormHelper.getDataFromForm(holder)['ticket']) !=
              jsonEncode(snapshot['ticket'])) {
        return false;
      }
      if (result['available'] == true) return true;
      if (result['errorCode'] == 'ROOM_SEX_REQUIRED') {
        message = InventoryStrings.roomSexRequired;
      } else if (result['errorCode'] == 'ROOM_CAPACITY_EXCEEDED') {
        message = InventoryStrings.roomCapacityExceeded;
      } else if (result['errorCode'] == 'ROOM_TOO_MANY_BEDS') {
        message = InventoryStrings.roomTooManyBeds;
      }
    } catch (_) {
      if (!mounted || formHolder != holder) return false;
    }
    if (holder.activePage != startingPage) return false;
    final ticket = holder.getTicket();
    final lodgingPage = ticket == null ? -1 : holder.pageOf(ticket.id);
    if (lodgingPage >= 0 && lodgingPage != startingPage) {
      await _openFormPage(lodgingPage);
    }
    if (mounted && formHolder == holder) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
    return false;
  }

  Future<void> _revealFieldPage(int fieldId) async {
    final holder = formHolder!;
    final index = holder.pageOf(fieldId);
    if (index < 0 || index == holder.activePage) return;
    setState(() => holder.activePage = index);
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _openFormPage(int index) async {
    final holder = formHolder!;
    setState(() => holder.activePage = index);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || holder != formHolder || holder.activePage != index) return;
    final heading = holder.pageHeadings[holder.pages[index].id]?.currentContext;
    if (heading == null || !heading.mounted) return;
    Focus.of(heading).requestFocus();
    await Scrollable.ensureVisible(heading);
  }

  Future<void> _continueForm(BuildContext scrollContext) async {
    final holder = formHolder!;
    if (_checkingPage) return;
    _checkingPage = true;
    try {
      if (!holder.hasNextPage) {
        await _showOrderPreview(scrollContext);
        return;
      }
      final page = holder.activePage;
      final ids = holder.fieldsOnPage(page).map((field) => field.id).toSet();
      if (await FormHelper.saveValidateAndScroll(holder, fieldIds: ids) &&
          mounted &&
          holder == formHolder &&
          page == holder.activePage) {
        final ticket = holder.getTicket();
        if (ticket != null && ids.contains(ticket.id)) {
          if (!_checkParticipants(ticket) || !await _checkRoomCapacity())
            return;
          if (!mounted || formHolder != holder || holder.activePage != page)
            return;
        }
        await _openFormPage(page + 1);
      }
    } finally {
      _checkingPage = false;
    }
  }

  bool _checkParticipants(TicketHolder ticket) {
    final noProducts =
        !form!.definition.isWaitlist && (formSession?.totalProducts ?? 0) == 0;
    if (ticket.tickets.isNotEmpty &&
        ticket.tickets.length <= ticket.maxTickets &&
        !noProducts) {
      return true;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          noProducts && ticket.tickets.isNotEmpty
              ? FormStrings.page('chooseProduct')
              : WaitlistStrings.text('FORM_CAPACITY_EXCEEDED'),
        ),
      ),
    );
    return false;
  }

  Future<void> _registerWaitlist() async {
    if (_isLoading) return;
    setState(() => _isLoading = true);
    try {
      final data = FormHelper.getDataFromForm(formHolder!);
      final payload = <String, dynamic>{
        'form': form!.definition.key,
        'form_revision': ?formHolder!.formRevision,
        'client_capabilities': ['form_pages_v1'],
        'fields': data['fields'],
        'tickets': [
          for (final person
              in (data['ticket'] as List? ??
                  (formHolder!.pages.isNotEmpty
                      ? [
                          {'fields': <Object>[]},
                        ]
                      : [])))
            {
              'fields': [
                for (final field in person['fields'])
                  {
                    for (final entry in (field as Map).entries)
                      if (int.tryParse(entry.key.toString()) != null)
                        entry.key.toString(): entry.value,
                  },
              ],
            },
        ],
      };
      for (final field in formHolder!.fields) {
        if (['email', 'name', 'surname', 'phone'].contains(field.fieldType)) {
          payload[field.fieldType] = field.getValue(_formKey);
        }
      }
      final result = await _waitlist.command('register', payload);
      if (result['orderOverviewUrl'] is String) {
        final scope = CustomerOrderScope.fromUri(
          Uri.parse(result['orderOverviewUrl']),
        );
        if (mounted) {
          setState(() {
            _overviewScope = scope;
            _showOverview = scope != null;
          });
        }
        _replaceOverviewUrl();
        return;
      }
      if (mounted) {
        setState(() {
          _waitlistMessage =
              '${WaitlistStrings.registered} ${result['order']?['order_symbol'] ?? ''}. ${WaitlistStrings.explanation} ${WaitlistStrings.queued}';
        });
      }
    } on WaitlistCommandException catch (e) {
      if (mounted && e.data['errorCode'] == 'FORM_DEFINITION_CHANGED') {
        setState(() => _definitionChanged = true);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FormStrings.page('waitlistRetry'))),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FormStrings.page('waitlistRetry'))),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _showOrderPreview(BuildContext scrollContext) async {
    if (formHolder?.controller?.reservationPending == true) return;
    if (_paymentReviewRequired) {
      await _applyChangedCapacity();
      return;
    }
    if (!_discountEnabled && _discountCodeController.text.trim().isNotEmpty) {
      setState(() {
        _discountCodeController.clear();
        _discountQuote = null;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(DiscountStrings.text('changed'))));
      return;
    }
    TextInput.finishAutofillContext();
    final ticket = formHolder?.getTicket();
    final valid = await FormHelper.saveValidateAndScroll(
      formHolder!,
      reveal: _revealFieldPage,
    );
    if (valid && mounted && ticket != null && !_checkParticipants(ticket)) {
      await _revealFieldPage(ticket.id);
      return;
    }
    if (!mounted) return;
    if (valid && !await _checkRoomCapacity()) return;
    if (!mounted || formHolder?.controller?.reservationPending == true) return;
    setState(() {});
    final joinsWaitlist =
        form!.definition.isWaitlist &&
        _offerBundle == null &&
        !form!.definition.demoSimulation &&
        !_previewOnly;
    if (valid && joinsWaitlist && formHolder!.pages.isEmpty) {
      final confirmed = await DialogHelper.showConfirmationDialog(
        context,
        WaitlistStrings.title,
        WaitlistStrings.explanation,
      );
      if (confirmed && mounted) await _registerWaitlist();
      return;
    }
    if (valid &&
        _discountCodeController.text.trim().isNotEmpty &&
        !await _quoteDiscount())
      return;
    if (valid && mounted) {
      final confirmedDiscount = _discountQuote == null
          ? null
          : Map<String, dynamic>.unmodifiable(_discountQuote!);
      final confirmedTotal = joinsWaitlist ? 0.0 : _totalWithDiscount(confirmedDiscount);
      RouterService.pushOverlayState('order-preview');
      setState(() {
        _isOrderPreviewVisible = true;
      });

      final identity = form!.organizationIdentity;
      final newsletterPrivacyUrl =
          identity != null &&
              !joinsWaitlist &&
              _offerId == null &&
              !form!.demoSimulation &&
              !_previewOnly
          ? FormMetadata.newsletterPrivacyUrl(form!.definition.data)
          : null;
      var newsletterOptIn = false;
      var newsletterActivity = false;

      final confirmed =
          await showModalBottomSheet<bool>(
            context: context,
            isScrollControlled: true,
            builder: (sheetContext) {
              // Inherit the theme from the current context (which has the form's custom theme)
              return Theme(
                data: _buildFormTheme(context),
                child: OrderPreviewScreen(
                  organizationIdentity: identity,
                  newsletterPrivacyUrl: newsletterPrivacyUrl,
                  onNewsletterChanged: (value) => newsletterOptIn = value,
                  onNewsletterActivityChanged: (value) => newsletterActivity = value,
                  formHolder: formHolder!,
                  totalPrice: confirmedTotal,
                  contribution: joinsWaitlist ? 0 : _contribution,
                  discount: confirmedDiscount,
                  payments: form!.definition.payments,
                  paymentSurface: paymentSurface(),
                  metaSurchargeSums: formSession?.metaSurchargeSums ?? const {},
                  joinsWaitlist: joinsWaitlist,
                  onSendPressed: joinsWaitlist
                      ? () => Navigator.of(sheetContext).pop(true)
                      : () => _sendOrder(
                          confirmedDiscount,
                          newsletterConsent: newsletterOptIn && identity != null
                              ? {
                                  'version': 1,
                                  if (newsletterActivity) 'activityConsentVersion': 1,
                                  'unitId': identity.unitId,
                                  'organizerRevision': identity.revision,
                                  'privacyUrl': newsletterPrivacyUrl,
                                  'locale': Localizations.localeOf(sheetContext)
                                      .languageCode,
                                }
                              : null,
                        ),
                  onClose: () => Navigator.of(context).pop(),
                  tone: form!
                      .definition
                      .data?[FormMetadata.metaCommunicationTone],
                  hasTickets: FeatureService.usesTicketTerminology(
                    features: form!.occasion?.features,
                  ),
                ),
              );
            },
          ).whenComplete(() {
            // If flag is still true, it means the sheet was closed via swipe or UI close button,
            // (not by our back button handler which sets it to false first).
            // So we need to sync history (pop the hash).
            if (_isOrderPreviewVisible) {
              _hideOrderPreview();
            }
          });
      if (confirmed == true && joinsWaitlist && mounted) {
        await _registerWaitlist();
      }
    }
  }

  void _scrollToTop() {
    if (_scrollController.hasClients) _scrollController.jumpTo(0.0);
  }

  Future<void> _sendOrder(
    Map<String, dynamic>? confirmedDiscount, {
    Map<String, dynamic>? newsletterConsent,
  }) async {
    if (_isLoading ||
        formHolder == null ||
        form == null ||
        formHolder?.controller?.reservationPending == true)
      return;
    if (form!.demoSimulation || _previewOnly) {
      _hideOrderPreview();
      setState(() => _demoCompleted = true);
      return;
    }

    setState(() {
      _isLoading = true;
      _submittingOrder = true;
    });

    final submittingController = formHolder!.controller!;
    // Pin the submitted values while the draft stays mounted behind the dialog.
    var data = FormHelper.getDataFromForm(formHolder!);
    data = FormHelper.replaceSpotWithId(data);
    data[FormMetadata.metaSecret] =
        formHolder?.controller?.secret ?? form!.definition.secret;
    data[FormMetadata.metaForm] = form!.definition.key;
    if (confirmedDiscount != null)
      data['discount'] = {
        'code': confirmedDiscount['code'],
        'fingerprint': confirmedDiscount['fingerprint'],
      };
    // Shared by checkout and waitlist offer acceptance below.
    data.addAll(formHolder!.orderSubmissionFields(paymentSurface()));
    if (newsletterConsent != null)
      data['newsletterConsent'] = newsletterConsent;
    formResult = data;
    await submittingController.rememberReservation();
    final submittedCapability = submittingController.capability;
    if (!mounted) return;

    var submissionAttempted = false;
    await showGeneralDialog(
      context: context,
      barrierDismissible: false, // Disable dismissing by tapping outside
      barrierLabel: "FinishOrderDialog",
      pageBuilder: (context, anim1, anim2) => FinishOrderScreen(
        organizationIdentity: form?.organizationIdentity,
        overviewAvailable: _overviewScope != null,
        occasionTitle: form!.occasion?.title ?? form!.definition.title,
        retryUnknownOutcome: confirmedDiscount != null,
        orderFutureFunction: () async {
          final reusePendingOnly =
              confirmedDiscount != null && submissionAttempted;
          submissionAttempted = true;
          if (_offerId != null) {
            try {
              final result = await _waitlist.accept(
                offerId: _offerId!,
                token: _waitlistToken,
                ticketIds: _selectedTicketIds.toList(),
                orderDetails: data,
                reusePendingOnly: reusePendingOnly,
              );
              return FunctionResponse(
                status: 200,
                data: {
                  ...result,
                  'ticketOrder': {'order': result['order']},
                },
              );
            } on WaitlistCommandException catch (e) {
              if (mounted && e.data['errorCode'] == 'FORM_DEFINITION_CHANGED') {
                setState(() => _definitionChanged = true);
              }
              if (mounted &&
                  [
                    'DISCOUNT_QUOTE_CHANGED',
                    'DISCOUNT_INVALID',
                  ].contains(e.data['errorCode'])) {
                setState(() => _paymentChangeReason = e.data['errorCode']);
              }
              return FunctionResponse(status: 200, data: e.data);
            }
          }
          final response = await DbOrders.sendTicketOrder(
            data,
            reusePendingOnly: reusePendingOnly,
          );
          if (mounted &&
              response.data is Map &&
              response.data['errorCode'] == 'FORM_DEFINITION_CHANGED') {
            setState(() => _definitionChanged = true);
          }
          if (response.data is Map &&
              {
                'STRIPE_PRICE_CHANGED',
                'DISCOUNT_QUOTE_CHANGED',
                'DISCOUNT_INVALID',
                'STRIPE_RECIPIENT_CHANGED',
              }.contains(response.data['errorCode'])) {
            if (mounted)
              setState(
                () =>
                    _paymentChangeReason = response.data['errorCode'] as String,
              );
          }
          if (response.data is Map &&
              response.data['errorCode'] == 'FORM_CAPACITY_EXCEEDED' &&
              widget.formLink != null) {
            final latest = await DbForms.getFormFromLink(widget.formLink!);
            if (mounted) setState(() => _changedCapacityForm = latest);
          }
          return response;
        },
        onOrderConfirmed: () async {
          await submittingController.capabilityStore?.clear(
            submittedCapability,
          );
          // Reset session tickets?
          // `_formKey.currentState?.reset()` resets the form fields.
          // TicketHolder might need manual reset or re-loadData will handle it.
          // formSession updateSeats([]) is effectively clearing it.
          // But since we use TicketHolder, we should reload data.
          if (_offerId != null && _overviewScope != null) {
            if (mounted) setState(() => _showOverview = true);
          } else {
            await loadData();
            formSession?.recalculateTotals();
          }
        },
        onSuccess: () async {
          if (!mounted) return;
          _discountCodeController.clear();
          _discountQuote = null;
          _discountError = null;
          Navigator.of(context).pop(); // Close the OrderPreview BottomSheet
          _scrollToTop();
        },
        tone: form!.definition.data?[FormMetadata.metaCommunicationTone],
        hasTickets: FeatureService.usesTicketTerminology(
          features: form!.occasion?.features,
        ),
      ),
      transitionBuilder: (context, anim1, anim2, child) {
        return Theme(
          data: _buildFormTheme(context),
          child: FadeTransition(
            opacity: anim1, // Fade animation
            child: child,
          ),
        );
      },
    );

    if (!mounted) return;
    if ((_paymentReviewRequired || _definitionChanged) &&
        _isOrderPreviewVisible) {
      Navigator.of(context)
          .pop(); // Retire the stale quote after closing its error.
      _scrollToTop();
    }
    setState(() {
      _isLoading = false;
      _submittingOrder = false;
    });
  }

  // ... (imports)

  ThemeData _buildFormTheme(BuildContext context) {
    var theme = _baseFormTheme(context);
    var form = this.form; // Use class member

    if (form != null) {
      if (form.definition.fontFamily != null && _fonts != null) {
        try {
          theme = theme.copyWith(
            textTheme: _fonts!.getTextTheme(
              form.definition.fontFamily!,
              theme.textTheme,
            ),
          );
        } catch (e) {
          AppLogger.error(e.toString());
        }
      }

      theme = formAppearanceTheme(theme, form.definition);
    }
    return theme;
  }

  Widget _withIdentity(Widget child) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      child,
      OrganizationIdentityFooter(
        identity: form?.organizationIdentity ?? _terminalIdentity,
      ),
    ],
  );

  ThemeData _baseFormTheme(BuildContext context) {
    if (form == null) return Theme.of(context);
    return formAppearanceBaseTheme(context, form!.definition);
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: _baseFormTheme(context),
    child: Builder(builder: _buildContent),
  );

  Widget _buildContent(BuildContext context) {
    // Check time limits
    bool isClosed = false;
    bool isBeforeStart = false;

    if (form != null && _offerBundle == null) {
      final now = DateTime.now();
      if (form!.definition.isOpen == false) {
        isClosed = true;
      } else if (form!.definition.startTime != null &&
          now.isBefore(form!.definition.startTimeUtc!)) {
        isClosed = true;
        isBeforeStart = true;
      } else if (form!.definition.endTime != null &&
          now.isAfter(form!.definition.endTimeUtc!)) {
        isClosed = true;
      }
    }

    dynamic previewParam = context.routeData.queryParams.get('preview', false);
    bool isPreviewParam = previewParam.toString().toLowerCase() == 'true';
    bool canPreview = RightsService.canSeeReservations();
    // Only allow preview if specifically requested AND user is editor
    bool showPreview = canPreview && isPreviewParam;
    bool showCountdown =
        isBeforeStart &&
        ((form?.definition.enableCountdown ?? false) ||
            (form?.definition.countdownTitle?.isNotEmpty ?? false) ||
            (form?.definition.canSubscribeSaleOpening ?? false) ||
            (form?.definition.saleOpeningEnabled ?? false) ||
            (form?.definition.data?['design']?['presale_header'] != null)) &&
        !showPreview;

    if (_isLoading && !_submittingOrder) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_formLoadFailed) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  CommonStrings.unexpectedError,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                TextButton(
                  onPressed: loadData,
                  child: Text(CommonStrings.retry),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (_showOverview && _overviewScope != null) {
      return Scaffold(
        body: SafeArea(child: SingleChildScrollView(child: _buildOverview())),
      );
    }
    if (_fontLoadFailed) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(FormStrings.fontLoadFailed),
              TextButton(onPressed: loadData, child: Text(CommonStrings.retry)),
            ],
          ),
        ),
      );
    }

    if (_demoCompleted) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  FormStrings.demoComplete,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 16),
                Text(FormStrings.demoResult, textAlign: TextAlign.center),
                const SizedBox(height: 24),
                TextButton(
                  onPressed: () => setState(() => _demoCompleted = false),
                  child: Text(CommonStrings.close),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (_waitlistMessage != null)
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: SingleChildScrollView(
              child: _withIdentity(Text(_waitlistMessage!)),
            ),
          ),
        ),
      );
    if (_offerBundle != null &&
        (_offerId == null ||
            (_offerBundle!['pendingCount'] as num? ?? 0) == 0)) {
      return Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                _buildOverview(),
                _buildWaitlistPeople(manage: true),
                OrganizationIdentityFooter(
                  identity: form?.organizationIdentity ?? _terminalIdentity,
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (form?.definition.registrationMode == 'full' && !isClosed) {
      return Scaffold(
        body: Center(
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: StylesConfig.formMaxWidth),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    if (form?.definition.header != null)
                      HtmlView(
                        html: form!.definition.header!,
                        isSelectable: true,
                      ),
                    Text(WaitlistStrings.full),
                    OrganizationIdentityFooter(
                      identity: form?.organizationIdentity ?? _terminalIdentity,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (_saleOpeningScope != null) {
      final scope = _saleOpeningScope!;
      return Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                if (scope['operation'] == 'invalid')
                  Text(SaleOpeningStrings.invalid)
                else
                  SaleOpeningNotification(
                    formLink: widget.formLink ?? '',
                    operation: scope['operation'],
                    token: scope['token'],
                  ),
                TextButton(
                  onPressed: () => setState(() => _saleOpeningScope = null),
                  child: Text(form?.definition.title ?? widget.formLink ?? ''),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (_formNotAvailable || (isClosed && !showPreview && !showCountdown)) {
      return Scaffold(
        body: SingleChildScrollView(
          child: _withIdentity(_buildFormNotAvailableMessage()),
        ),
      );
    }

    ThemeData theme = _buildFormTheme(context);

    Widget bodyContent;

    if (showCountdown) {
      bodyContent = Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: StylesConfig.formMaxWidth),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PresaleContent(
                targetTime: form!.definition.startTime!,
                html: form!.definition.presaleContent,
                header: form!.definition.presaleHeader,
                eventTitle: form!.occasion?.title ?? form!.definition.title,
                showTimer: form!.definition.enableCountdown,
                canSubscribe: form!.definition.canSubscribeSaleOpening,
                formLink: form!.definition.link ?? widget.formLink ?? '',
                hasTickets:
                    form!.definition.saleOpeningNotification?['hasTickets'] !=
                    false,
                informal: form!.definition.communicationTone == 'informal',
                onFinished: () {},
              ),
            ],
          ),
        ),
      );
    } else {
      final paged = formHolder?.pages.isNotEmpty == true;
      final showPrice =
          form?.definition.isWaitlist != true &&
          (formSession?.totalPrice ?? 0) > 0;
      final formContent = Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: StylesConfig.formMaxWidth),
          child: Builder(
            builder: (scrollContext) {
              return SingleChildScrollView(
                controller: _scrollController,
                child: Padding(
                  padding: const EdgeInsets.all(12.0),
                  child: Column(
                    children: [
                      if (form!.demoSimulation)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: Text(
                            FormStrings.demoNotice,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      if (showPreview)
                        Container(
                          width: double.infinity,
                          color: Colors.orangeAccent,
                          padding: const EdgeInsets.all(8.0),
                          margin: const EdgeInsets.only(bottom: 16.0),
                          child: Text(
                            FormStrings.previewMode,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                              color: Colors.black,
                            ),
                          ),
                        ),
                      if (formHolder == null)
                        const Center(child: CircularProgressIndicator())
                      else
                        FormBuilder(
                          key: _formKey,
                          onChanged: () {
                            if (_discountQuote != null)
                              setState(() => _discountQuote = null);
                          },
                          child: Builder(
                            builder: (context) {
                              formHolder!.continuePage =
                                  formHolder!.pages.isEmpty
                                  ? null
                                  : () => _continueForm(scrollContext);
                              return AutofillGroup(
                                child: Column(
                                  children: [
                                    if (form!.definition.header != null)
                                      Column(
                                        children: [
                                          HtmlView(
                                            html: form!.definition.header!,
                                            isSelectable: true,
                                          ),
                                          const SizedBox(height: 16),
                                        ],
                                      ),
                                    if (_definitionChanged ||
                                        _changedCapacityForm != null ||
                                        _paymentReviewRequired)
                                      Column(
                                        children: [
                                          Text(
                                            _definitionChanged
                                                ? FormStrings.page('changed')
                                                : _paymentReviewRequired
                                                ? PaymentMethodStrings.text(
                                                    _paymentChangeReason == 'STRIPE_RECIPIENT_CHANGED'
                                                        ? 'reason_recipient_changed'
                                                        : 'priceChanged',
                                                  )
                                                : WaitlistStrings.text(
                                                    'FORM_CAPACITY_EXCEEDED',
                                                  ),
                                          ),
                                          TextButton(
                                            onPressed: _refreshingChangedForm
                                                ? null
                                                : _applyChangedCapacity,
                                            child: Text(
                                              (_changedCapacityForm
                                                          ?.definition
                                                          .isWaitlist ??
                                                      false)
                                                  ? WaitlistStrings.text(
                                                      'regularToWaitlist',
                                                    )
                                                  : CommonStrings.refresh,
                                            ),
                                          ),
                                        ],
                                      ),
                                    if (form!.definition.isWaitlist)
                                      Text(
                                        '${WaitlistStrings.title}. ${WaitlistStrings.explanation}',
                                      ),
                                    if (_offerBundle == null &&
                                        form!.definition.isWaitlist &&
                                        form!.definition.showWaitlistCount &&
                                        form!.definition.capacity != null)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 16),
                                        child: Text.rich(
                                          TextSpan(
                                            children: [
                                              TextSpan(
                                                text: WaitlistStrings
                                                    .countSummary
                                                    .split('{count}')
                                                    .first,
                                              ),
                                              TextSpan(
                                                text: formatDisplayNumber(
                                                  form!
                                                          .definition
                                                          .capacity!
                                                          .waitingPeople +
                                                      form!
                                                          .definition
                                                          .capacity!
                                                          .offeredPlaces,
                                                ),
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              TextSpan(
                                                text: WaitlistStrings
                                                    .countSummary
                                                    .split('{count}')
                                                    .last,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    if (_offerBundle != null) ...[
                                      _buildOverview(),
                                      _buildWaitlistPeople(),
                                    ],
                                    if (_offerBundle == null &&
                                        form!
                                                .definition
                                                .capacity
                                                ?.showRemaining ==
                                            true &&
                                        form!
                                                .definition
                                                .capacity
                                                ?.remainingPublic !=
                                            null)
                                      Text(
                                        '${WaitlistStrings.remaining}: ${form!.definition.capacity!.remainingPublic}',
                                      ),
                                    if (formHolder!.pages.isEmpty)
                                      ...FormHelper.getAllFormFields(
                                        context,
                                        _formKey,
                                        formHolder!,
                                      )
                                    else
                                      FormPageFields(
                                        formKey: _formKey,
                                        holder: formHolder!,
                                      ),
                                    if (_discountEnabled &&
                                        !formHolder!.hasNextPage)
                                      DiscountCodeEntry(
                                        controller: _discountCodeController,
                                        busy: _discountBusy,
                                        quote: _discountQuote,
                                        error: _discountError,
                                        onChanged: () => setState(
                                          () => _discountQuote = null,
                                        ),
                                        onApply: () {
                                          _quoteDiscount();
                                        },
                                        onRemove: () {
                                          setState(() {
                                            _discountCodeController.clear();
                                            _discountQuote = null;
                                            _discountError = null;
                                          });
                                        },
                                      ),
                                    const SizedBox(height: 32),
                                    if (formHolder!.activePage > 0)
                                      TextButton(
                                        onPressed: () => _openFormPage(
                                          formHolder!.activePage - 1,
                                        ),
                                        child: Text(FormStrings.page('back')),
                                      ),
                                    ButtonsHelper.primaryButton(
                                      context: context,
                                      onPressed:
                                          (_isLoading ||
                                              formHolder
                                                      ?.controller
                                                      ?.reservationPending ==
                                                  true ||
                                              (!_definitionChanged &&
                                                  formHolder!.pages.isEmpty &&
                                                  !form!
                                                      .definition
                                                      .isWaitlist &&
                                                  (formSession?.totalProducts ??
                                                          0) ==
                                                      0))
                                          ? null
                                          : _definitionChanged
                                          ? _applyChangedCapacity
                                          : () => _continueForm(scrollContext),
                                      label: _definitionChanged
                                          ? CommonStrings.refresh
                                          : formHolder!.hasNextPage
                                          ? FormStrings.page('next')
                                          : formHolder!.pages.isNotEmpty
                                          ? FormStrings.page('review')
                                          : form!.definition.isWaitlist
                                          ? WaitlistStrings.register
                                          : (_offerId != null
                                                ? WaitlistStrings.accept
                                                : FormStrings.buttonContinue),
                                      isLoading: _isLoading,
                                      height: 50.0,
                                      width: 250.0,
                                    ),
                                    const SizedBox(height: 32),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      OrganizationIdentityFooter(
                        identity:
                            form?.organizationIdentity ?? _terminalIdentity,
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
      bodyContent = SafeArea(
        child: Stack(
          children: [
            if (paged)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (showPrice)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                      child: Align(
                        alignment: Alignment.topRight,
                        child: _buildPriceAndTicketInfo(),
                      ),
                    ),
                  Expanded(child: formContent),
                ],
              )
            else
              formContent,
            _buildSeatReservationOverlay(),
            if (!paged && showPrice)
              Positioned(top: 16, right: 16, child: _buildPriceAndTicketInfo()),
          ],
        ),
      );
    }

    final background = form == null
        ? null
        : formAppearanceBackground(theme, form!.definition);
    if (background != null) {
      bodyContent = DecoratedBox(decoration: background, child: bodyContent);
    }

    return Theme(
      data: theme,
      child: Scaffold(
        body: showCountdown
            ? SafeArea(
                child: SingleChildScrollView(child: _withIdentity(bodyContent)),
              )
            : AbsorbPointer(absorbing: _submittingOrder, child: bodyContent),
        floatingActionButtonLocation: FloatingActionButtonLocation.endDocked,
        floatingActionButton: Padding(
          padding: EdgeInsets.only(bottom: 24),
          child: Visibility(
            visible: RightsService.canSeeReservations(),
            child: FloatingActionButton(
              backgroundColor: theme.primaryColor,
              foregroundColor: theme.colorScheme.onPrimary,
              onPressed: () {
                RouterService.navigateOccasion(
                  context,
                  ReservationsPage.ROUTE,
                ).then((value) => loadData());
              },
              child: const Icon(Icons.edit),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFormNotAvailableMessage() {
    String notAvailableText = (form?.definition.headerOff?.isNotEmpty ?? false)
        ? form!.definition.headerOff!
        : FormStrings.reservationUnavailableMessage;
    return Center(
      child: Container(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.event_busy, size: 60),
            const SizedBox(height: 16),
            Text(
              FormStrings.reservationUnavailable,
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            IntrinsicWidth(
              child: HtmlView(html: notAvailableText, isSelectable: true),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  // Function to generate options for a specific item type and add them to the ticket fields
  Map<String, dynamic> generateOptionsForItemType(
    List<ProductTypeModel> allItems,
    String itemType,
  ) {
    var itemTypeModel = allItems.firstWhereOrNull(
      (item) => item.type == itemType,
    );

    if (itemTypeModel == null || itemTypeModel.products == null) {
      return {};
    }

    List<Map<String, dynamic>> options = [];

    for (var item in itemTypeModel.products!) {
      options.add({
        FormOptionDefinition.metaOptionsName: item.title.toString(),
        FormOptionDefinition.metaOptionsId: item.id.toString(),
        FormOptionDefinition.metaOptionsPrice:
            item.price ?? 0.0, // Include price in the options
      });
    }

    return {
      FormMetadata.metaType: FormMetadata.fieldTypeSelectOne,
      FormMetadata.metaOptions: options,
      FormMetadata.metaLabel: itemTypeModel.title,
      FormMetadata.metaOptionsType: itemType,
    };
  }

  Future<void> _applyChangedCapacity() async {
    if (formHolder == null || _refreshingChangedForm) return;
    final previousHolder = formHolder!;
    final review = _paymentReviewRequired;
    setState(() => _refreshingChangedForm = true);
    try {
      final definitionChanged = _definitionChanged;
      Map<String, dynamic>? latestOffer;
      if (definitionChanged && _offerId != null) {
        latestOffer = await _waitlist.read(
          token: _waitlistToken,
          offerId: _offerId,
          orderId: _waitlistOrderId,
        );
        if (!mounted || formHolder != previousHolder) return;
        if (latestOffer['form'] == null) {
          await loadData(continueOffer: true);
          return;
        }
      }
      var latest = latestOffer != null
          ? FormBundle.fromJson(Map<String, dynamic>.from(latestOffer['form']))
          : (review || definitionChanged) && widget.formLink != null
          ? await DbForms.getFormFromLink(widget.formLink!)
          : _changedCapacityForm;
      if (latest == null || !mounted || formHolder != previousHolder) return;
      if (latest.definition.isWaitlist &&
          !await DialogHelper.showConfirmationDialog(
            context,
            WaitlistStrings.title,
            WaitlistStrings.explanation,
          ))
        return;
      if (!mounted) return;
      // Read the active hold from the controller. A new reservation can have
      // replaced the secret that arrived with the original form definition.
      final previousController = previousHolder.controller!;
      final keepsPlan =
          !latest.definition.isWaitlist &&
          latest.definition.blueprint != null &&
          latest.definition.blueprint == previousController.blueprintId;
      final refreshed = keepsPlan
          ? latest.withDefinition(
              latest.definition.copyWith(secret: previousController.secret),
            )
          : latest;
      final refreshedSelection = latestOffer == null
          ? null
          : selectableWaitlistOfferTickets(latestOffer)
                .where(_selectedTicketIds.contains)
                .take((latestOffer['pendingCount'] as num).toInt())
                .toSet();
      final previousTickets =
          previousHolder
              .getTicket()
              ?.tickets
              .where(
                (ticket) =>
                    refreshedSelection == null ||
                    refreshedSelection.contains(ticket.ticketId),
              )
              .toList() ??
          <FormTicketModel>[];
      final refreshedSeats = <int, BlueprintSeat>{};
      if (keepsPlan && previousTickets.any((ticket) => ticket.seat != null)) {
        final blueprintId = refreshed.definition.blueprint;
        if (blueprintId == null) throw StateError('Missing blueprint');
        final blueprint = await DbForms.getBlueprint(
          refreshed.definition.secret!,
          refreshed.definition.key!,
          blueprintId,
        );
        if (blueprint == null) throw StateError('Blueprint unavailable');
        refreshedSeats.addAll(
          refreshedReservedPaymentSeats(
            blueprint,
            previousTickets
                .map((ticket) => ticket.seat?.seatId)
                .whereType<int>(),
          ),
        );
      }
      if (!mounted || formHolder != previousHolder) return;
      final holder = FormHolder.fromDefinition(refreshed.definition);
      holder.restorePage(previousHolder);
      final buyerValues = <GlobalKey<FormBuilderState>, Map<String, Object>>{};
      void restoreFields(
        List<FieldHolder> target,
        List<FieldHolder> previous,
        GlobalKey<FormBuilderState> key, {
        Map<String, Object>? restoredBuyerValues,
      }) {
        for (final field in target) {
          final old = previous.firstWhereOrNull(
            (candidate) => candidate.id == field.id,
          );
          if (old == null || old.fieldType != field.fieldType) continue;
          if (field.fieldType == FormMetadata.fieldTypeContribution) {
            field.defaultValue = previousController.contributionForRefresh(old);
            continue;
          }
          final value = old.getValue(key);
          if (field is OptionsFieldProductHolder) {
            final values = value is List ? value : [value];
            final ids = values
                .map(
                  (item) =>
                      item is FormOptionDefinition ? item.id : item?.toString(),
                )
                .toSet();
            final selected = field.options
                .whereType<FormOptionProductModel>()
                .where(
                  (option) => ids.contains(option.id) && option.isAvailable,
                )
                .toList();
            final multiple =
                field.selectionType ==
                OptionsFieldProductSelectionType.selectMany;
            field.defaultValue = multiple
                ? selected.map((option) => option.id).toList()
                : selected.firstOrNull?.id;
            if (restoredBuyerValues != null &&
                old is OptionsFieldProductHolder) {
              for (final product in multiple ? selected : selected.take(1)) {
                final previousProduct = old.options
                    .whereType<FormOptionProductModel>()
                    .firstWhereOrNull((option) => option.id == product.id);
                if (previousProduct == null) continue;
                restoredBuyerValues.addAll(
                  ProductBuyerInputs.valuesForRefresh(
                    key.currentState,
                    ProductBuyerInputs.scopeFor(field.id, product.id),
                    previousFields: previousProduct.buyerFields,
                    fields: product.buyerFields,
                    quantityLimit: product.maxPerParticipant,
                  ),
                );
              }
            }
          } else if (field.fieldType != FormMetadata.fieldTypeSpot &&
              field.fieldType != FormMetadata.fieldTypeTicket) {
            field.defaultValue = value is FormOptionDefinition
                ? value.id
                : value;
          }
        }
      }

      restoreFields(
        holder.fields,
        previousHolder.fields,
        previousHolder.controller!.globalKey,
      );
      final ticketHolder = holder.getTicket();
      ticketHolder?.tickets = previousTickets.map((person) {
        final fields = FormHolder.fromDefinition(refreshed.definition)
            .getTicket()!
            .fields;
        final ticketKey = GlobalKey<FormBuilderState>();
        final values = <String, Object>{};
        restoreFields(
          fields,
          person.ticketValues,
          person.ticketKey,
          restoredBuyerValues: values,
        );
        final seat = refreshedSeats[person.seat?.seat?.id];
        final previousProduct = person.seat?.seat?.product;
        final product = seat?.seat?.product;
        if (product != null &&
            previousProduct != null &&
            product.id != null &&
            previousProduct.id == product.id) {
          values.addAll(
            ProductBuyerInputs.valuesForRefresh(
              person.ticketKey.currentState,
              ProductBuyerInputs.scopeFor('spot', product.id!),
              previousFields: previousProduct.buyerFields ?? const [],
              fields: product.buyerFields ?? const [],
            ),
          );
        }
        if (values.isNotEmpty) buyerValues[ticketKey] = values;
        return FormTicketModel(
          ticketValues: fields,
          ticketKey: ticketKey,
          ticketId: person.ticketId,
          seat: seat,
        );
      }).toList();
      formSession?.dispose();
      setState(() {
        _formKey = GlobalKey<FormBuilderState>();
        form = refreshed;
        formHolder = holder;
        _changedCapacityForm = null;
        _paymentChangeReason = null;
        _definitionChanged = false;
        if (latestOffer != null && refreshedSelection != null) {
          _offerBundle = latestOffer;
          _selectedTicketIds
            ..clear()
            ..addAll(refreshedSelection);
          _ticketDrafts.clear();
          ticketHolder
            ?..fixedTickets = true
            ..maxTickets = (latestOffer['pendingCount'] as num).toInt();
        }
        holder.controller =
            FormHolderController(
                globalKey: _formKey,
                secret: refreshed.definition.secret,
                blueprintId: refreshed.definition.blueprint,
                formKey: refreshed.definition.key,
                showSeatReservation: _showSeatReservation,
                onCloseSeatReservation: _hideSeatReservation,
              )
              ..capabilityStore = previousController.capabilityStore
              ..capability = keepsPlan ? previousController.capability : null
              ..reservationExpiresAt = keepsPlan
                  ? previousController.reservationExpiresAt
                  : null;
        formSession = FormSession(
          form: refreshed,
          formHolder: holder,
          formKey: _formKey,
        );
        formSession!.addListener(() {
          _discountQuote = null;
          if (mounted) setState(() {});
        });
        holder.controller!.updateTotalPrice = formSession!.recalculateTotals;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || formHolder != holder) return;
      // Apply once to mounted fields so deselecting and reselecting a product
      // still clears its previous answers.
      for (final entry in buyerValues.entries) {
        entry.key.currentState?.patchValue(entry.value);
      }
      formSession!.recalculateTotals();
      if (definitionChanged) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(FormStrings.page('changed'))));
      }
      if (review && !definitionChanged && !refreshed.definition.isWaitlist)
        await _showOrderPreview(context);
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(PaymentMethodStrings.text('refreshFailed'))),
        );
    } finally {
      if (mounted) setState(() => _refreshingChangedForm = false);
    }
  }

  void _populateOfferPeople() {
    final ticket = formHolder!.getTicket();
    if (ticket == null) return;
    ticket.fixedTickets = true;
    ticket.maxTickets = (_offerBundle!['pendingCount'] as num?)?.toInt() ?? 0;
    for (final t in ticket.tickets) {
      for (final field in t.ticketValues) {
        if (t.ticketKey.currentState != null)
          field.defaultValue = field.getValue(t.ticketKey);
      }
      if (t.ticketId != null) _ticketDrafts[t.ticketId!] = t;
    }
    final existing = _ticketDrafts;
    ticket.tickets = [
      for (final person in _offerBundle!['tickets'] as List)
        if (_selectedTicketIds.contains(person['id']))
          existing[person['id']] ?? _personTicket(person),
    ];
    final values = <String, dynamic>{};
    for (final field in _offerBundle!['orderData']?['fields'] ?? []) {
      values.addAll(Map<String, dynamic>.from(field));
    }
    for (final field in formHolder!.fields) {
      if (values.containsKey(field.id.toString()))
        field.defaultValue = values[field.id.toString()];
    }
  }

  FormTicketModel _personTicket(dynamic person) {
    final fields = FormHolder.fromDefinition(form!.definition)
        .getTicket()!
        .fields;
    final answers = <String, dynamic>{};
    for (final field in person['answers']?['fields'] ?? []) {
      answers.addAll(Map<String, dynamic>.from(field));
    }
    for (final field in fields) {
      if (answers.containsKey(field.id.toString()))
        field.defaultValue = answers[field.id.toString()];
    }
    return FormTicketModel(
      ticketId: person['id'],
      ticketValues: fields,
      ticketKey: GlobalKey<FormBuilderState>(),
    );
  }

  void _replaceOverviewUrl() {
    if (!_showOverview || _overviewScope == null) return;
    RouterService.changeUrl(_overviewScope!.uri.toString());
  }

  Future<void> _resolveOverviewAccess() async {
    final token = _waitlistToken;
    final offerId = _offerId;
    final orderId = _waitlistOrderId;
    bool current() =>
        mounted &&
        token == _waitlistToken &&
        offerId == _offerId &&
        orderId == _waitlistOrderId;
    try {
      final scope = await _waitlist.overviewAccess(
        token: token,
        offerId: offerId,
        orderId: orderId,
      );
      if (current())
        setState(() {
          _overviewScope = scope;
          _overviewAccessFailed = false;
        });
    } catch (_) {
      if (current()) setState(() => _overviewAccessFailed = true);
    }
  }

  Widget _buildOverview() {
    final scope = _overviewScope;
    if (scope == null) {
      if (!_overviewAccessFailed) return const SizedBox.shrink();
      return Column(
        children: [
          Text(OrderOverviewStrings.text('failed')),
          TextButton(
            onPressed: _resolveOverviewAccess,
            child: Text(CommonStrings.refresh),
          ),
        ],
      );
    }
    return CustomerOrderOverviewView(
      scope: scope,
      key: ValueKey((scope, _showOverview)),
      load: () async {
        final result = await _waitlist.overview(scope);
        final canonical = result.root['formLink'] as String?;
        RouterService.canonicalizePublicLink(
          'form',
          widget.formLink,
          canonical,
        );
        if (canonical != null) widget.formLink = canonical;
        return result;
      },
      offerInPage: !_showOverview,
      onContinue: _offerId == null || !_showOverview
          ? null
          : () async {
              try {
                final bundle = await _waitlist.read(
                  token: _waitlistToken,
                  offerId: _offerId,
                );
                if (bundle['form'] == null ||
                    (bundle['pendingCount'] as num? ?? 0) == 0)
                  return;
                if (!mounted ||
                    _overviewScope?.orderId != scope.orderId ||
                    _overviewScope?.token != scope.token)
                  return;
                setState(() => _showOverview = false);
                // Keep the write capability in memory; reload never recovers it from a view token.
                await _loadOfferContinuation();
              } catch (_) {
                /* Keep the overview when the offer is no longer active. */
              }
            },
    );
  }

  Future<void> _loadOfferContinuation() async {
    // The loader reads the in-memory offer scope. Avoid re-parsing the view URL.
    await loadData(continueOffer: true);
  }

  Widget _buildWaitlistPeople({bool manage = false}) {
    final bundle = _offerBundle!;
    final expires = DateTime.tryParse(bundle['expiresAt'] ?? '');
    final expiryLabel = expires == null
        ? ''
        : DateFormat.yMd().add_jm().format(
            expires.toOccasionTime(bundle['timeZone'] as String?),
          );
    final selectable = manage
        ? null
        : selectableWaitlistOfferTickets(bundle).toSet();
    final canDecline = _selectedTicketIds.every(
      (id) => (bundle['slots'] as List).any(
        (s) => s['ticketId'] == id && s['outcome'] == 'pending',
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          manage && _offerId != null
              ? WaitlistStrings.expired
              : WaitlistStrings.selectPeople,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        if (_offerId != null)
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              Text(
                '${WaitlistStrings.text('offeredPlaces')}: ${bundle['pendingCount']}',
              ),
              if (expiryLabel.isNotEmpty)
                Text('${WaitlistStrings.expiresAt}: $expiryLabel'),
            ],
          ),
        if (!manage) Text(WaitlistStrings.productAvailability),
        for (final person in bundle['tickets'] as List)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              (person['answers']?['fields'] as List? ?? [])
                  .expand((f) => (f as Map).values)
                  .join(' · '),
            ),
            subtitle: Text(WaitlistStrings.text(person['lifecycle'])),
            value: _selectedTicketIds.contains(person['id']),
            onChanged:
                ([
                      'admitted',
                      'cancelled',
                      'withdrawn',
                    ].contains(person['lifecycle']) ||
                    (selectable != null && !selectable.contains(person['id'])))
                ? null
                : (checked) {
                    if (checked == true &&
                        !manage &&
                        _selectedTicketIds.length >=
                            (bundle['pendingCount'] as num))
                      return;
                    setState(() {
                      if (checked == true) {
                        _selectedTicketIds.add(person['id']);
                      } else {
                        _selectedTicketIds.remove(person['id']);
                      }
                      if (!manage) _populateOfferPeople();
                    });
                  },
          ),
        if (_selectedTicketIds.isEmpty) Text(WaitlistStrings.selectPeople),
        if (!manage && !canDecline)
          Text(WaitlistStrings.text('declineAssigned')),
        if (!manage || _offerId == null)
          TextButton(
            onPressed: _selectedTicketIds.isEmpty || (!manage && !canDecline)
                ? null
                : () => _resolveWaitlist(manage ? 'withdraw' : 'decline'),
            child: Text(
              manage ? WaitlistStrings.withdraw : WaitlistStrings.decline,
            ),
          ),
      ],
    );
  }

  Future<void> _resolveWaitlist(String operation) async {
    final confirmed = await DialogHelper.showConfirmationDialog(
      context,
      WaitlistStrings.title,
      WaitlistStrings.confirm,
    );
    if (!confirmed || !mounted) return;
    setState(() => _isLoading = true);
    try {
      await _waitlist.command(operation, {
        if (_offerId != null) 'offerId': _offerId,
        if (_waitlistOrderId != null) 'orderId': _waitlistOrderId,
        if (_waitlistToken != null) 'token': _waitlistToken,
        'ticketIds': _selectedTicketIds.toList(),
      });
      await loadData();
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${WaitlistStrings.stale} ($e)')),
        );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> loadData({bool continueOffer = false}) async {
    if (!mounted) return;
    final generation = ++_formLoadGeneration;
    setState(() {
      _isLoading = true;
      _fontLoadFailed = false;
      _formNotAvailable = false; // Reset the message flag
      _formLoadFailed = false;
      form = null;
      _terminalIdentity = null;
    });

    if (widget.formLink == null &&
        widget.offerId == null &&
        widget.waitlistOrderId == null) {
      setState(() {
        _isLoading = false;
        _formNotAvailable = true; // Show message if formLink is null
      });
      return;
    }
    //var key = UuidConverter.base62ToUuid(widget.id!);

    try {
      _offerId ??= widget.offerId;
      _waitlistOrderId ??= widget.waitlistOrderId;
      if (!continueOffer && _showOverview && _overviewScope != null) {
        setState(() {
          _isLoading = false;
        });
        return;
      }
      if (_offerId != null || _waitlistOrderId != null) {
        final offerBundle = await _waitlist.read(
          token: _waitlistToken,
          offerId: _offerId,
          orderId: _waitlistOrderId,
        );
        if (!mounted || generation != _formLoadGeneration) return;
        _offerBundle = offerBundle;
        final canonical =
            (_offerBundle!['form'] as Map?)?['link'] as String? ??
            _offerBundle!['formLink'] as String?;
        RouterService.canonicalizePublicLink(
          'form',
          widget.formLink,
          canonical,
        );
        if (canonical != null) widget.formLink = canonical;
        _terminalIdentity = VerifiedOrganizationIdentity.tryParse(
          _offerBundle!['organizationIdentity'],
        );
        if (_offerBundle!['form'] == null) {
          if (mounted)
            setState(() {
              _waitlistMessage = WaitlistStrings.text(
                _offerBundle!['offerStatus'] ?? 'invalid',
              );
              _isLoading = false;
            });
          return;
        }
        form = FormBundle.fromJson(
          Map<String, dynamic>.from(_offerBundle!['form']),
        );
        unawaited(_resolveOverviewAccess());
      } else {
        final loaded = await DbForms.getFormFromLink(widget.formLink!);
        if (!mounted || generation != _formLoadGeneration) return;
        form = loaded;
      }
      if (form == null) {
        setState(() {
          _isLoading = false;
          _formNotAvailable = true; // Show message if form is not found
        });
        return;
      }

      _saleOpeningTimer?.cancel();
      final starts = form!.definition.startTimeUtc;
      if (form!.definition.isOpen == true &&
          starts != null &&
          starts.isAfter(DateTime.now())) {
        _saleOpeningTimer = FormOpeningTimer(starts, () {
          if (mounted) loadData();
        });
      }
      final canonicalLink = form!.definition.link;
      RouterService.canonicalizePublicLink('form', widget.formLink, canonicalLink);
      if (canonicalLink != null) {
        widget.formLink = canonicalLink;
        await RightsService.updateAppData(
          formLink: canonicalLink,
          refreshOffline: false,
        );
      }
      if (!mounted || generation != _formLoadGeneration) return;

      _fonts = null;
      if (form!.definition.fontFamily?.isNotEmpty == true) {
        try {
          final fonts = await FormFontCatalog.load();
          if (!mounted || generation != _formLoadGeneration) return;
          _fonts = fonts;
          if (form!.definition.data?['design']?['background_mode'] != null)
            await _fonts!.ensureFamily(form!.definition.fontFamily!);
        } catch (error) {
          if (!mounted || generation != _formLoadGeneration) return;
          AppLogger.error('Form font catalog loading failed: $error');
          if (mounted) {
            setState(() {
              _fontLoadFailed = true;
              _isLoading = false;
            });
          }
          return;
        }
      }
      if (!mounted || generation != _formLoadGeneration) return;

      formHolder = FormHolder.fromDefinition(form!.definition);
      if (_offerBundle != null) {
        _selectedTicketIds.clear();
        _ticketDrafts.clear();
        for (final slot in _offerBundle!['slots'] as List) {
          if (slot['outcome'] == 'pending')
            _selectedTicketIds.add(slot['ticketId']);
        }
        _populateOfferPeople();
      }

      formSession?.dispose();
      formSession = FormSession(
        form: form!,
        formHolder: formHolder!,
        formKey: _formKey,
      );
      formSession!.addListener(() {
        _discountQuote = null;
        setState(() {});
      });

      final capabilityStore = form!.demoSimulation || _previewOnly
          ? null
          : ReservationCapabilityStore(
              backend: Supabase.instance.client.rest.url,
              formKey: form!.definition.key!,
            );
      final restoredCapability = await capabilityStore?.restore();
      if (!mounted || generation != _formLoadGeneration) return;
      formHolder!.controller =
          FormHolderController(
              secret: restoredCapability?.secret ?? form!.definition.secret,
              blueprintId: form!.definition.blueprint,
              globalKey: _formKey,
              formKey: form!.definition.key!,
              updateTotalPrice: formSession!.recalculateTotals,
              showSeatReservation: _showSeatReservation,
              onCloseSeatReservation: _hideSeatReservation,
            )
            ..capabilityStore = capabilityStore
            ..capability = restoredCapability
            ..reservationExpiresAt = restoredCapability?.expiresAt;
      if (restoredCapability != null &&
          formHolder!.controller!.blueprintId != null) {
        final restoredController = formHolder!.controller!;
        restoredController.reservationPending = true;
        try {
          final source = await DbForms.getBlueprint(
            restoredController.secret!,
            restoredController.formKey!,
            restoredController.blueprintId!,
          );
          if (!mounted || generation != _formLoadGeneration) return;
          if (source?.layoutSnapshot == null)
            throw StateError('layout_unavailable');
          formSession!.updateSeats(
            BlueprintLayoutAdapter(source!).selectedSeats(source),
          );
          await restoredController.updateReservationSession(
            restoredController.secret!,
            source.reservationExpiresAt,
          );
          restoredController.reservationPending = false;
        } catch (_) {
          // Keep checkout gated. Opening the picker provides authoritative Retry.
        }
      }

      setState(() {
        _isLoading = false;
      });
    } catch (error, stack) {
      if (!mounted || generation != _formLoadGeneration) return;
      AppLogger.error('Form loading failed: $error\n$stack');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _formLoadFailed = true;
        });
      }
    }
  }
}
