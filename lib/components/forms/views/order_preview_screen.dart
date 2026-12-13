import 'package:url_launcher/url_launcher.dart';
import '../models/holder_models/form_ticket_model.dart';
import '../widgets_view/product_buyer_inputs.dart';

import 'package:fstapp/components/discount_codes/discount_summary.dart';
import 'package:festapp_core/payments.dart';

import '../models/verified_organization_identity.dart';
import '../widgets_view/organization_identity_footer.dart';

import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/forms/models/holder_models/id_document_data.dart';
import 'package:fstapp/components/forms/widgets_view/form_helper.dart';
import 'package:fstapp/components/forms/widgets_view/option_field_helper.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';

import 'package:collection/collection.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/forms/public_order_strings.dart';

import '../models/holder_models/form_holder.dart';
import '../models/holder_models/ticket_holder.dart';
import '../form_strings.dart';
import '../payment_method_strings.dart';
import '../waitlist_strings.dart';
import '../widgets_view/payment_method_picker.dart';

class OrderPreviewScreen extends StatefulWidget {
  final FormHolder formHolder;
  final double totalPrice;
  final double contribution;
  final Map<String, dynamic>? discount;
  final VoidCallback onSendPressed;
  final String? newsletterPrivacyUrl;
  final ValueChanged<bool>? onNewsletterChanged;
  final ValueChanged<bool>? onNewsletterActivityChanged;
  final VoidCallback? onClose;
  final String? tone;
  final VerifiedOrganizationIdentity? organizationIdentity;
  final bool hasTickets;
  final bool joinsWaitlist;
  final Map<String, double> metaSurchargeSums;
  final Map<String, dynamic>? payments;
  final String paymentSurface;

  static const double fontSizeFactor = 1.1;

  const OrderPreviewScreen({
    super.key,
    required this.formHolder,
    required this.totalPrice,
    this.contribution = 0,
    this.discount,
    required this.onSendPressed,
    this.newsletterPrivacyUrl,
    this.onNewsletterChanged,
    this.onNewsletterActivityChanged,
    this.onClose,
    this.tone,
    this.organizationIdentity,
    this.hasTickets = true,
    this.joinsWaitlist = false,
    this.metaSurchargeSums = const {},
    this.payments,
    this.paymentSurface = 'web',
  });

  @override
  _OrderPreviewScreenState createState() => _OrderPreviewScreenState();
}

class _OrderPreviewScreenState extends State<OrderPreviewScreen> {
  late ScrollController _scrollController;
  String _paymentType = 'full';
  late final FormPaymentOptions _paymentOptions;
  late final String _quotedCurrency;
  String? _paymentMethod;
  bool _newsletterOptIn = false;
  bool _newsletterActivity = false;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    _paymentOptions = FormPaymentOptions.fromJson(widget.payments);
    _quotedCurrency = widget.formHolder.controller?.currencyCode ?? 'CZK';
    final methods = _paymentOptions.availableFor(widget.paymentSurface);
    _paymentMethod = methods.contains(widget.formHolder.paymentMethod)
        ? widget.formHolder.paymentMethod
        : methods.firstOrNull;
    _paymentType = widget.formHolder.paymentType ?? 'full';

    // After the frame is rendered, animate scroll to the bottom to reveal the Submit button.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.formHolder.pages.isEmpty && _scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(seconds: 1),
          curve: Curves.easeInOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  // Helper method to intersperse dividers between widgets.
  List<Widget> _addDividers(List<Widget> widgets) {
    if (widgets.isEmpty) return widgets;
    final List<Widget> result = [];
    for (int i = 0; i < widgets.length; i++) {
      result.add(widgets[i]);
      if (i != widgets.length - 1) {
        result.add(const Divider());
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Stack(
        children: [
          IntrinsicHeight(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: StylesConfig.formMaxWidth,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: SingleChildScrollView(
                    controller: _scrollController,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Header
                        Center(
                          child: Text(
                            PublicOrderStrings.summary,
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(
                                  fontSize:
                                      18 * OrderPreviewScreen.fontSizeFactor,
                                  fontWeight: FontWeight.bold,
                                ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        if (widget.joinsWaitlist) ...[
                          Text(WaitlistStrings.explanation),
                          const SizedBox(height: 16),
                        ],
                        // Personal Info Section with dividers between rows (no extra divider at end)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: _addDividers(_buildDataSection(context)),
                        ),

                        const SizedBox(height: 16),

                        // Tickets Section
                        _buildTicketsSection(context),

                        const SizedBox(height: 16),

                        // Payment type choice (deposit vs full), only for on-site deposit
                        if (!widget.joinsWaitlist &&
                            _hasDepositProducts() &&
                            FeatureService.isDepositChoiceAvailable())
                          _buildDepositSection(context),

                        // One summary owns original, reduction and final price.
                        if (!widget.joinsWaitlist) _buildTotalPrice(context),

                        const SizedBox(height: 16),

                        // Submit Button
                        if (widget.totalPrice > 0) ...[
                          PaymentMethodPicker(
                            hasTickets: widget.hasTickets,
                            options: _paymentOptions,
                            surface: widget.paymentSurface,
                            selected: _paymentMethod,
                            onChanged: (method) =>
                                setState(() => _paymentMethod = method),
                          ),
                          const SizedBox(height: 16),
                        ],
                        if (widget.newsletterPrivacyUrl != null &&
                            widget.organizationIdentity != null) ...[
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: _newsletterOptIn,
                            title: Text(
                              FormStrings.newsletterConsent(
                                widget.organizationIdentity!.legalName,
                              ),
                            ),
                            onChanged: (value) {
                              final checked = value == true;
                              setState(() {
                                _newsletterOptIn = checked;
                                if (!checked) _newsletterActivity = false;
                              });
                              widget.onNewsletterChanged?.call(checked);
                              if (!checked)
                                widget.onNewsletterActivityChanged?.call(false);
                            },
                          ),
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: _newsletterActivity,
                            title: Text(
                              FormStrings.newsletter('activityConsent'),
                            ),
                            onChanged: _newsletterOptIn
                                ? (value) {
                                    setState(
                                      () => _newsletterActivity = value == true,
                                    );
                                    widget.onNewsletterActivityChanged?.call(
                                      _newsletterActivity,
                                    );
                                  }
                                : null,
                          ),
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton(
                              onPressed: () => launchUrl(
                                Uri.parse(widget.newsletterPrivacyUrl!),
                              ),
                              child: Text(FormStrings.newsletter('privacy')),
                            ),
                          ),
                        ],
                        Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 440),
                            child: SizedBox(
                              width: double.infinity,
                              child: FilledButton(
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size(0, 50),
                                  padding: const EdgeInsets.all(16),
                                ),
                                onPressed:
                                    widget.totalPrice > 0 &&
                                        _paymentMethod == null
                                    ? null
                                    : () {
                                        widget.formHolder.paymentType =
                                            _paymentType;
                                        widget.formHolder.paymentMethod =
                                            widget.totalPrice > 0
                                            ? _paymentMethod
                                            : null;
                                        widget.formHolder.paymentAmountMinor =
                                            (widget.totalPrice * 100).round();
                                        widget.formHolder.paymentCurrency =
                                            _quotedCurrency;
                                        widget.formHolder.paymentConnectionId =
                                            _paymentOptions
                                                .providers[_paymentMethod]
                                                ?.connectionId;
                                        widget.onSendPressed();
                                      },
                                child: Text(
                                  widget.joinsWaitlist
                                      ? WaitlistStrings.register
                                      : widget.totalPrice <= 0
                                      ? PaymentMethodStrings.text('finishFree')
                                      : paymentConnectors.containsHosted(
                                          _paymentMethod,
                                        )
                                      ? PaymentMethodStrings.text('orderAndPay')
                                      : PublicOrderStrings.getSubmitButton(
                                          widget.hasTickets,
                                          widget.tone,
                                        ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (widget.formHolder.pages.isNotEmpty)
                          Center(
                            child: TextButton(
                              onPressed:
                                  widget.onClose ??
                                  () => Navigator.of(context).pop(),
                              child: Text(FormStrings.page('backToAnswers')),
                            ),
                          ),
                        OrganizationIdentityFooter(
                          identity: widget.organizationIdentity,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Close Icon
          Positioned(
            top: 0,
            right: 0,
            child: IconButton(
              icon: Icon(
                Icons.close,
                size: 24 * OrderPreviewScreen.fontSizeFactor,
              ),
              onPressed: () {
                if (widget.onClose != null) {
                  widget.onClose!();
                } else {
                  Navigator.of(context).pop();
                }
              },
              tooltip: CommonStrings.close,
            ),
          ),
        ],
      ),
    );
  }

  // Builds a list of info rows for the personal data section.
  List<Widget> _buildDataSection(BuildContext context) {
    final holder = widget.formHolder;
    final orderedFields = holder.pages.isEmpty
        ? holder.fields
        : [
            for (var index = 0; index < holder.pages.length; index++)
              ...holder.fieldsOnPage(index),
          ];
    final dataFields = orderedFields.where(
      (field) => field.fieldType != FormMetadata.fieldTypeTicket &&
          field.fieldType != FormMetadata.fieldTypeContribution,
    );

    final List<Widget> infoRows = [];
    for (var field in dataFields) {
      var value = field.getValue(widget.formHolder.controller!.globalKey);
      String? valueString = value.toString();
      if (value is IPreviewable) {
        valueString = value.toPreviewString(context: context);
      }
      if (value != null) {
        infoRows.add(
          _buildInfoRow(context, field.title!, valueString, field.fieldType),
        );
      }
    }
    return infoRows;
  }

  Widget _buildTicketsSection(BuildContext context) {
    final ticketHolder = widget.formHolder.getTicket();
    if (ticketHolder == null) return const SizedBox.shrink();

    return Column(
      children: ticketHolder.tickets.asMap().entries.map((entry) {
        final ticketIndex = entry.key + 1;
        final ticket = entry.value;

        final List<Widget> ticketInfoRows = [];

        ticketInfoRows.add(
          Text(
            widget.joinsWaitlist
                ? ticketHolder.tickets.length == 1
                      ? WaitlistStrings.text('yourRegistration')
                      : "${WaitlistStrings.text('person')} $ticketIndex"
                : ticketHolder.tickets.length > 1
                ? "${OrderItemStrings.singular(widget.hasTickets)} $ticketIndex"
                : OrderItemStrings.singular(widget.hasTickets),
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              fontSize: 16 * OrderPreviewScreen.fontSizeFactor,
              fontWeight: FontWeight.bold,
            ),
          ),
        );

        // If there is a seat, add it.
        if (ticket.seat != null) {
          ticketInfoRows.add(
            _buildInfoRow(
              context,
              FormHelper.spotLabel(),
              ticket.seat!.seat.toString(),
            ),
          );
          final product = ticket.seat?.seat?.product;
          if (product?.id != null && product?.buyerFields != null) {
            final fields = product!.buyerFields!;
            final answers = ProductBuyerInputs.readAnswers(
              ticket.ticketKey.currentState,
              ProductBuyerInputs.scopeFor('spot', product.id!),
              fields,
            );
            for (final field in fields) {
              if (answers[field.id] case final answer?) {
                ticketInfoRows.add(_buildInfoRow(context, field.label,
                  field.displayAnswer(answer)));
              }
            }
          }
        } else if (ticket.blueprintAreaNodeId == null && ticketHolder.hasSpot) {
          // Add warning if no seat selected but spots are enabled/required
          ticketInfoRows.add(
            _buildInfoRow(
              context,
              FormHelper.spotLabel(),
              PublicOrderStrings.selectSeat(widget.tone),
            ),
          );
        }

        // Add ticket details rows.
        final ticketDetails = ticket.ticketValues
            .where((entry) {
              final value = entry.getValue(ticket.ticketKey);
              return value != null && value.toString().isNotEmpty;
            })
            .map((entry) {
              String s;
              String? priceText;
              var value = entry.getValue(ticket.ticketKey);
              final selectedProducts = value is FormOptionProductModel
                  ? [value]
                  : value is Iterable && value.isNotEmpty && value.first is FormOptionProductModel
                      ? value.cast<FormOptionProductModel>().toList()
                      : const <FormOptionProductModel>[];
              if (selectedProducts.any((product) =>
                  product.buyerFields.isNotEmpty || product.maxPerParticipant > 1)) {
                return Column(
                  children: [
                    for (final product in selectedProducts)
                      _buildCustomizedProduct(context, ticket, entry.id, product),
                  ],
                );
              }
              if (value is FormOptionDefinition) {
                s = OptionFieldHelper.buildOptionTitle(context, value);
                priceText = OptionFieldHelper.buildPriceText(context, value);
                final metaText = OptionFieldHelper.buildMetaSurchargeText(
                  context,
                  value,
                );
                if (metaText != null) s = '$s\n$metaText';
              } else {
                if (value is Iterable &&
                    value.isNotEmpty &&
                    value.first is FormOptionProductModel) {
                  var sectionPrice = 0.0;
                  var products = List<FormOptionProductModel>.from(value);
                  sectionPrice += products.fold(
                    0,
                    (sum, product) => sum + product.price,
                  );
                  s = products.map((product) => product.title).join(', ');
                  priceText =
                      '+ ${Utilities.formatPrice(context, sectionPrice, currencyCode: _quotedCurrency, decimalDigits: (_paymentOptions.cardConfigured || widget.discount != null) ? null : 0)}';
                  final metaTexts = products
                      .map(
                        (p) => OptionFieldHelper.buildMetaSurchargeText(
                          context,
                          p,
                        ),
                      )
                      .whereType<String>()
                      .toList();
                  if (metaTexts.isNotEmpty) {
                    s = '$s\n${metaTexts.join('\n')}';
                  }
                } else if (value.isEmpty) {
                  s = "";
                } else {
                  s = value.toString();
                }
              }
              return _buildInfoRow(
                context,
                entry.title!,
                s,
                entry.fieldType,
                priceText,
              );
            })
            .toList();

        // Combine all ticket info rows with dividers.
        final List<Widget> combinedRows = _addDividers(
          ticketInfoRows + ticketDetails,
        );

        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8.0),
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: ThemeConfig.whiteColor(context),
              border: Border.all(
                color: Theme.of(context).primaryColor,
                width: 2.0,
              ),
              borderRadius: BorderRadius.circular(8.0),
            ),
            padding: const EdgeInsets.all(12.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: combinedRows,
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildInfoRow(
    BuildContext context,
    String label,
    String value, [
    String? fieldType,
    String? priceText,
  ]) {
    final displayValue = fieldType == FormMetadata.fieldTypeSelectMany
        ? value.split(FormMetadata.optionDelimiter).join(', ')
        : FormHelper.fieldTypeValue(context, value, fieldType);
    final labelValueWidget = SelectableText.rich(
      TextSpan(
        children: [
          TextSpan(
            text: "$label: ",
            style:
                Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                ) ??
                TextStyle(fontSize: 14 * OrderPreviewScreen.fontSizeFactor),
          ),
          TextSpan(
            text: displayValue,
            style:
                Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                  fontWeight: FontWeight.bold,
                ) ??
                TextStyle(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                  fontWeight: FontWeight.bold,
                ),
          ),
        ],
      ),
    );

    if (priceText == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4.0),
        child: labelValueWidget,
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.0),
      child: Row(
        children: [
          Expanded(child: labelValueWidget),
          Text(
            priceText,
            style:
                Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                  fontWeight: FontWeight.bold,
                  color: Theme.of(context).primaryColor,
                ) ??
                TextStyle(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                  fontWeight: FontWeight.bold,
                ),
          ),
        ],
      ),
    );
  }

  Widget _buildTotalPrice(BuildContext context) {
    final contributionField = widget.formHolder.fields.firstWhereOrNull(
      (field) => field.fieldType == FormMetadata.fieldTypeContribution,
    );
    // Visual-only meta-surcharge totals (per currency). Never affect totalPrice.
    final metaLines = OptionFieldHelper.formatMetaSurchargeSumLines(
      context,
      widget.metaSurchargeSums,
    );

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.discount != null)
            DiscountSummary(discount: widget.discount!),
          if (widget.contribution > 0 && contributionField != null)
            Container(
              constraints: const BoxConstraints(maxWidth: 480),
              margin: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.favorite_outline, color: Theme.of(context).colorScheme.primary, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      contributionField.title?.trim().isNotEmpty == true
                          ? contributionField.title!
                          : FormStrings.contribution,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    Utilities.formatPrice(context, widget.contribution,
                        currencyCode: _quotedCurrency, decimalDigits: null),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ],
              ),
            ),
          if (widget.discount == null || widget.contribution > 0)
            Text(
              PublicOrderStrings.totalPrice(
                context,
                Utilities.formatPrice(
                  context,
                  widget.totalPrice,
                  currencyCode: _quotedCurrency,
                  decimalDigits:
                      (_paymentOptions.cardConfigured ||
                          widget.discount != null || widget.contribution > 0)
                      ? null
                      : 0,
                ),
              ),
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontSize: 16 * OrderPreviewScreen.fontSizeFactor,
                fontWeight: FontWeight.bold,
              ),
            ),
          for (final line in metaLines)
            Padding(
              padding: const EdgeInsets.only(top: 4.0),
              child: Text(
                line,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontSize: 14 * OrderPreviewScreen.fontSizeFactor,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCustomizedProduct(
    BuildContext context,
    FormTicketModel ticket,
    int fieldId,
    FormOptionProductModel product,
  ) {
    final scope = ProductBuyerInputs.scopeFor(fieldId, product.id);
    final quantity = ProductBuyerInputs.readQuantity(ticket.ticketKey.currentState, scope);
    final answers = ProductBuyerInputs.readAnswers(ticket.ticketKey.currentState, scope, product.buyerFields);
    final total = product.price * quantity;
    final title = quantity == 1 ? product.title : '$quantity × ${product.title}';
    return Column(
      children: [
        _buildInfoRow(context, title, '', null,
          '+ ${Utilities.formatPrice(context, total, currencyCode: product.currencyCode)}'),
        for (final field in product.buyerFields)
          if (answers[field.id] case final answer?)
            _buildInfoRow(context, field.label,
              field.displayAnswer(answer)),
      ],
    );
  }

  bool _hasDepositProducts() {
    if (!FeatureService.isFeatureEnabled(FeatureConstants.deposit))
      return false;
    final ticketHolder = widget.formHolder.fields.firstWhereOrNull(
      (field) => field.fieldType == FormMetadata.fieldTypeTicket,
    ) as TicketHolder?;
    if (ticketHolder == null) return false;
    for (final ticket in ticketHolder.tickets) {
      for (final entry in ticket.ticketValues) {
        final value = entry.getValue(ticket.ticketKey);
        if (value is FormOptionProductModel && value.depositAmount != null) {
          return true;
        }
        if (value is Iterable) {
          for (final item in value) {
            if (item is FormOptionProductModel && item.depositAmount != null) {
              return true;
            }
          }
        }
      }
    }
    return false;
  }

  double _calculateDepositTotal() {
    double total = 0;
    final ticketHolder = widget.formHolder.fields.firstWhereOrNull(
      (field) => field.fieldType == FormMetadata.fieldTypeTicket,
    ) as TicketHolder?;
    if (ticketHolder == null) return total;
    for (final ticket in ticketHolder.tickets) {
      for (final entry in ticket.ticketValues) {
        final value = entry.getValue(ticket.ticketKey);
        if (value is FormOptionProductModel) {
          total += (value.depositAmount ?? value.price) * ProductBuyerInputs.readQuantity(
            ticket.ticketKey.currentState, ProductBuyerInputs.scopeFor(entry.id, value.id));
        } else if (value is Iterable) {
          for (final item in value) {
            if (item is FormOptionProductModel) {
              total += (item.depositAmount ?? item.price) * ProductBuyerInputs.readQuantity(
                  ticket.ticketKey.currentState, ProductBuyerInputs.scopeFor(entry.id, item.id));
            }
          }
        }
      }
    }
    return total;
  }

  Widget _buildDepositSection(BuildContext context) {
    final depositTotal = _calculateDepositTotal();
    final currencyCode = _quotedCurrency;
    final depositFeature = FeatureService.getDepositFeature();
    final isOnSite = depositFeature?.depositDeadline == "on_site";
    final infoText = isOnSite
        ? PublicOrderStrings.depositInfoOnSite
        : PublicOrderStrings.depositInfoDaysBefore(
            depositFeature?.depositDeadlineDays ?? 0,
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          PublicOrderStrings.paymentMethod,
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
            fontSize: 15 * OrderPreviewScreen.fontSizeFactor,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 8),
        RadioListTile<String>(
          value: 'deposit',
          groupValue: _paymentType,
          onChanged: (v) => setState(() => _paymentType = v!),
          title: Text(
            '${PublicOrderStrings.payWithDeposit} (${Utilities.formatPrice(context, depositTotal, currencyCode: currencyCode, decimalDigits: (_paymentOptions.cardConfigured || widget.discount != null) ? null : 0)})',
            style: TextStyle(fontSize: 14 * OrderPreviewScreen.fontSizeFactor),
          ),
          subtitle: Text(
            infoText,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontSize: 13 * OrderPreviewScreen.fontSizeFactor,
              fontStyle: FontStyle.italic,
            ),
          ),
          dense: true,
          contentPadding: EdgeInsets.zero,
        ),
        RadioListTile<String>(
          value: 'full',
          groupValue: _paymentType,
          onChanged: (v) => setState(() => _paymentType = v!),
          title: Text(
            '${PublicOrderStrings.payFullAmount} (${Utilities.formatPrice(context, widget.totalPrice, currencyCode: currencyCode, decimalDigits: (_paymentOptions.cardConfigured || widget.discount != null || widget.contribution > 0) ? null : 0)})',
            style: TextStyle(fontSize: 14 * OrderPreviewScreen.fontSizeFactor),
          ),
          dense: true,
          contentPadding: EdgeInsets.zero,
        ),
      ],
    );
  }
}
