import 'package:fstapp/components/forms/widgets_view/product_buyer_inputs.dart';
import 'package:fstapp/components/_shared/copy_button.dart';
import 'package:fstapp/components/_shared/async_download_button.dart';

import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_header.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/components/eshop/views/inline_order_field.dart';
import 'package:fstapp/components/eshop/views/order_payment_summary.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/eshop/order_detail_controller.dart';
import 'package:fstapp/components/eshop/models/order_admin_detail.dart';
import 'package:fstapp/components/eshop/views/order_detail_answers.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_strings.dart';
import 'package:fstapp/components/eshop/views/order_detail_view.dart';
import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';

import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();

  final terminologyCases = jsonDecode(
    File('test/fixtures/order_item_terminology.json').readAsStringSync(),
  ) as List;
  for (final value in terminologyCases) {
    test('occasion terminology: ${value['name']}', () {
      final features = (value['features'] as List? ?? []).map((feature) =>
        SimpleFeature(
          code: feature['code'] as String,
          isEnabled: feature['is_enabled'] == true,
          title: '',
          description: '',
        ),
      ).toList();
      expect(FeatureService.usesTicketTerminology(features: features),
          value['tickets']);
    });
  }

  setUpAll(() async {
    if (Platform.environment['FESTAPP_ORDER_DETAIL_CAPTURE_DIR'] == null)
      return;
    await (FontLoader('Futura')
          ..addFont(rootBundle.load('fonts/Futura PT Book.ttf'))
          ..addFont(rootBundle.load('fonts/Futura PT Medium.ttf')))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });
  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['FESTAPP_ORDER_DETAIL_CAPTURE_DIR'];
    if (directory == null) return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('order-detail-capture')),
      );
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      Directory(directory).createSync(recursive: true);
      File('$directory/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  Future<void> open(
    WidgetTester tester, {
    required String language,
    int count = 1,
    bool ticketsEnabled = true,
    bool agreementEnabled = false,
    bool issuanceHidden = false,
    int maximum = 10,
    List<Map<String, dynamic>> extraFields = const [],
    List<Map<String, dynamic>> answers = const [],
    String tab = 'overview',
    bool writable = false,
    bool canCancel = false,
    bool canNote = false,
    bool branded = false,
    double textScale = 1,
    Map<String, dynamic> contactData = const {},
    num price = 400,
    String orderSymbol = 'ORD-42',
    int formCount = 1,
    Map<String, dynamic>? paymentOverride,
    List<Map<String, dynamic>> placesOverride = const [],
    List<Map<String, dynamic>> plansOverride = const [],
    List<Map<String, dynamic>>? productsOverride,
    String? customerNote,
    String ticketState = 'ordered',
    List<String>? ticketLifecycles,
    String? admissionReason,
    int? formBlueprint,
    bool hasTicketSnapshot = true,
    String orderState = 'ordered',
    Map<String, int>? waitlistCounts,
    bool dark = false,
    Size size = const Size(1000, 1400),
    VoidCallback? onClose,
    String Function()? revision,
    List<Map<String, dynamic>> Function()? soldProducts,
    Future<dynamic> Function(Map<String, dynamic>)? editBuyerAnswers,
  }) async {
    await tester.binding.setSurfaceSize(size);
    final previous = RightsService.occasionLinkModelNotifier.value;
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
      occasion: OccasionModel(
        id: 71,
        isOpen: true,
        isHidden: false,
        isPromoted: false,
        features: [
          SimpleFeature(code: 'ticket', isEnabled: ticketsEnabled),
          SimpleFeature(code: 'contract', isEnabled: agreementEnabled),
        ],
      ),
    );
    final controller = OrderDetailController(
      orderId: 42,
      occasionId: 71,
      read: (name, args) async {
        if (name == 'update_order_product_buyer_answers_client_sync_v1' &&
            editBuyerAnswers != null) return editBuyerAnswers(args);
        expect(name, 'get_order_admin_detail');
        expect(args, {'p_order': 42, 'p_occasion': 71});
        return {
          'code': 200,
          'data': {
            'order': {
              'id': 42,
              'occasion': 71,
              'form_id': 88,
              'order_symbol': orderSymbol,
              'state': orderState,
              'price': price,
              'currency_code': 'CZK',
              'allowedActions': [
                if (writable) 'edit',
                if (canCancel) 'cancel',
                if (canNote) 'note',
              ],
              'data': {
                'name': 'Alex',
                'email': 'alex@example.com',
                if (customerNote != null) 'note': customerNote,
                ...contactData,
              },
            },
            if (waitlistCounts != null)
              'waitlistSummary': {'counts': waitlistCounts},
            'form': {
              'id': 88,
              'title': 'Přihláška na ples',
              'blueprint': formBlueprint,
            },
            'capabilities': {'write': writable},
            'orderRevision': revision?.call(),
            'payment':
                paymentOverride ??
                {'status': 'known', 'received': 0, 'totalOutstanding': price},
            'emailSummary': <String, dynamic>{},
            'answers': answers,
            'fields': [
              ...extraFields,
              {
                'id': 91,
                'type': 'ticket',
                'is_hidden': issuanceHidden,
                'data': {'max_tickets': maximum},
              },
            ],
            'tickets': [
              for (var i = 0; i < count; i++)
                {
                  'id': 100 + i,
                  'ticket_symbol': ticketsEnabled && !issuanceHidden
                      ? 'T-${100 + i}'
                      : null,
                  'state': ticketState,
                  if (ticketLifecycles != null)
                    'waitlistLifecycle': ticketLifecycles[i],
                  if (soldProducts != null)
                    'items': [
                      for (final product in soldProducts())
                        {'id': product['order_product_ticket_id'], 'canEditBuyerAnswers': true},
                    ],
                  if (admissionReason != null)
                    'admission': {'reason': admissionReason},
                  if (hasTicketSnapshot)
                    'snapshot': {
                      'products':
                          soldProducts?.call() ?? productsOverride ??
                          [
                            {
                              'id': 501,
                              'title': 'Historical supper',
                              'price': 125,
                            },
                            {
                              'id': 501,
                              'title': 'Historical supper',
                              'price': 275,
                            },
                          ],
                    },
                },
            ],
            'places': placesOverride,
            'plans': plansOverride,
            'placementFingerprint': 'presentation-fixture',
          },
        };
      },
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      RightsService.occasionLinkModelNotifier.value = previous;
      await tester.binding.setSurfaceSize(null);
    });
    expect(await controller.load(), isTrue);
    final environment = WidgetEnvironmentFixture(
      locale: Locale(language),
      translations: jsonDecode(
        File('assets/translations/$language.json').readAsStringSync(),
      ) as Map<String, dynamic>,
    );
    await environment.pumpWidget(
      tester,
      MaterialApp(
        locale: Locale(language),
        supportedLocales: [Locale(language)],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        theme: branded ? ThemeConfig.theme(brightness: Brightness.light) : null,
        darkTheme: branded
            ? ThemeConfig.theme(brightness: Brightness.dark)
            : ThemeData.dark(),
        builder: (context, child) => DependencyMaterialBridge.builder(
          context,
          MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
        ),
        home: Scaffold(
          body: RepaintBoundary(
            key: const ValueKey('order-detail-capture'),
            child: OrderDetailView(
              controller: controller,
              formCount: formCount,
              tab: tab,
              onTab: (_) {},
              onClose: () async => onClose?.call(),
              onChanged: () async {},
              onPrevious: () {},
              onNext: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final (agreementEnabled, writable, width) in [
    (true, true, 380.0),
    (true, true, 800.0),
    (false, true, 380.0),
    (true, false, 380.0),
  ]) {
    testWidgets(
      'agreement action follows the customer overview link with feature=$agreementEnabled, write=$writable, width=$width',
      (tester) async {
        await open(
          tester,
          language: 'cs',
          ticketsEnabled: false,
          agreementEnabled: agreementEnabled,
          writable: writable,
          size: Size(width, 1000),
        );

        final action = find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == 'Stáhnout smlouvu',
        );
        if (agreementEnabled && writable) {
          final overview = find.byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == 'Zákaznický přehled',
          );
          expect(action, findsOneWidget);
          expect(tester.widget<IconButton>(action).onPressed, isNotNull);
          expect(tester.getTopLeft(action).dx, tester.getTopRight(overview).dx);
          expect(tester.getCenter(action).dy, tester.getCenter(overview).dy);
        } else {
          expect(action, findsNothing);
        }
      },
    );
  }

  const hiddenChoice = {
    'id': 51,
    'type': 'select_one',
    'title': 'Zvýhodnění',
    'is_hidden': true,
  };
  testWidgets('empty hidden choices leave no empty form section', (tester) async {
    await open(tester, language: 'cs', extraFields: [hiddenChoice]);
    expect(find.textContaining('Zvýhodnění'), findsNothing);
    expect(find.byKey(const PageStorageKey(('order-answers', 42))), findsNothing);
  });

  testWidgets('historical selections and unanswered visible fields remain', (
    tester,
  ) async {
    await open(
      tester,
      language: 'cs',
      writable: true,
      extraFields: [
        hiddenChoice,
        {...hiddenChoice, 'id': 52, 'title': 'Doprava', 'is_hidden': false},
        {...hiddenChoice, 'id': 53, 'title': 'Volby', 'type': 'select_many'},
        {...hiddenChoice, 'id': 54, 'title': 'Strava'},
      ],
      answers: [
        {'51': 'Student'},
        {'53': []},
        {'54': '  '},
      ],
    );
    expect(find.textContaining('Zvýhodnění'), findsOneWidget);
    expect(find.text('Student'), findsOneWidget);
    expect(find.text('Doprava'), findsOneWidget);
    expect(find.textContaining('Volby'), findsNothing);
    expect(find.textContaining('Strava'), findsNothing);
  });

  for (final tab in ['overview', 'tickets']) {
    for (final linked in [false, true]) {
      testWidgets('plan coverage on $tab with linked plan=$linked', (
        tester,
      ) async {
        await open(
          tester,
          language: 'cs',
          tab: tab,
          ticketsEnabled: false,
          maximum: 1,
          formBlueprint: linked ? 7 : null,
          admissionReason: linked ? 'PRODUCT_MISMATCH' : null,
        );

        expect(find.textContaining('Místo neodpovídá'), findsNothing);
        expect(
          find.textContaining('přiřaďte zakoupený produkt'),
          linked ? findsOneWidget : findsNothing,
        );
        expect(find.text('Historical supper'), findsWidgets);
      });
    }
  }

  for (final tab in ['overview', 'tickets']) {
    testWidgets('waiting application has no admission warnings on $tab', (
      tester,
    ) async {
      await open(
        tester,
        language: 'cs',
        tab: tab,
        ticketsEnabled: false,
        maximum: 1,
        orderState: 'waitlisted',
        ticketState: 'waitlisted',
        waitlistCounts: {'waiting': 1},
        hasTicketSnapshot: false,
        admissionReason: 'ADMISSION_DATA_AMBIGUOUS',
      );

      expect(find.text('Čeká na místo'), findsOneWidget);
      expect(find.textContaining('Položka vstupného není jednoznačná'), findsNothing);
      expect(find.text('Historický přehled produktů není dostupný.'), findsNothing);
      if (tab == 'tickets') {
        expect(find.text('Přihláška 100'), findsOneWidget);
        expect(find.byType(ExpansionTile), findsNothing);
      }
    });
  }

  for (final tab in ['overview', 'tickets']) {
    testWidgets('declined waitlist entry shows the offer outcome on $tab', (
      tester,
    ) async {
      await open(
        tester,
        language: 'cs',
        tab: tab,
        ticketsEnabled: false,
        maximum: 1,
        orderState: 'waitlisted',
        ticketState: 'waitlisted',
        waitlistCounts: {'offer_declined': 1},
        hasTicketSnapshot: false,
      );

      expect(find.text('Čeká na místo'), findsNothing);
      expect(find.text('Nabídka odmítnuta'), findsNWidgets(2));
    });
  }

  testWidgets('mixed waitlist entries show their individual outcomes', (
    tester,
  ) async {
    await open(
      tester,
      language: 'cs',
      tab: 'tickets',
      ticketsEnabled: false,
      count: 2,
      orderState: 'waitlisted',
      ticketState: 'waitlisted',
      ticketLifecycles: ['offer_declined', 'waiting'],
      waitlistCounts: {'offer_declined': 1, 'waiting': 1},
      hasTicketSnapshot: false,
    );

    for (final (id, status) in [
      (100, 'Nabídka odmítnuta'),
      (101, 'Čeká na místo'),
    ]) {
      final tile = find.ancestor(
        of: find.text('Přihláška $id'),
        matching: find.byType(ListTile),
      );
      expect(find.descendant(of: tile, matching: find.text(status)), findsOneWidget);
    }
  });

  testWidgets('mixed waitlist entries without individual states stay unknown', (
    tester,
  ) async {
    await open(
      tester,
      language: 'cs',
      tab: 'tickets',
      ticketsEnabled: false,
      count: 2,
      orderState: 'waitlisted',
      ticketState: 'waitlisted',
      waitlistCounts: {'offer_declined': 1, 'waiting': 1},
      hasTicketSnapshot: false,
    );

    expect(find.text('Čeká na místo'), findsNothing);
    expect(find.text('Stav přihlášky není dostupný'), findsNWidgets(2));
  });

  testWidgets('product correction retries the same command and refreshes a conflict', (tester) async {
    var revision = 'rev-1';
    var note = 'For Alex';
    final requests = <Map<String, dynamic>>[];
    await open(
      tester, language: 'en', writable: true,
      revision: () => revision,
      soldProducts: () => [
        {
          'id': 501, 'order_product_ticket_id': 800, 'title': 'Festival shirt',
          'price': 250, 'buyer_fields': [
            {'id': 'note', 'type': 'text', 'label': 'Dedication', 'required': true},
          ],
          'buyer_answers': [
            {'id': 'note', 'type': 'text', 'label': 'Dedication', 'value': note},
          ],
        },
      ],
      editBuyerAnswers: (args) async {
        requests.add(args);
        if (requests.length == 1) throw StateError('Lost response');
        if (requests.length == 2) {
          revision = 'rev-2';
          note = 'Updated by a colleague';
          return {'code': 409, 'data': {'reason': 'ORDER_CHANGED_RELOAD_REQUIRED'}};
        }
        note = (args['p_customization'] as Map)['note'] as String;
        revision = 'rev-3';
        return {'code': 200};
      },
    );
    final edit = find.byTooltip(productBuyerText('editAnswers')).first;
    await tester.ensureVisible(edit);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    final input = find.byType(EditableText).last;
    await tester.enterText(input, 'Draft from this device');
    final save = find.widgetWithText(FilledButton, CommonStrings.save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
    expect(requests[0], requests[1]);
    expect(requests[0]['p_order_item'], 800);
    expect(requests[0]['p_expected_revision'], 'rev-1');
    expect(requests[0]['p_customization'], {'note': 'Draft from this device'});
    expect(find.text('Draft from this device'), findsOneWidget);
    await tester.tap(find.text('Load saved answers'));
    await tester.pumpAndSettle();
    expect(find.text('Updated by a colleague'), findsOneWidget);
    await tester.enterText(input, 'Final dedication');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(requests, hasLength(3));
    expect(requests.last['p_expected_revision'], 'rev-2');
    expect(requests.last['p_command_id'], isNot(requests.first['p_command_id']));
    expect(find.text('Dedication: Final dedication'), findsWidgets);
  });

  testWidgets(
    'absent name and additional questions do not create empty overview sections',
    (tester) async {
      await open(
        tester,
        language: 'cs',
        contactData: {'name': '', 'surname': ''},
      );
      expect(find.text('Údaje z formuláře'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectableText && (widget.data ?? '').trim().isEmpty,
        ),
        findsNothing,
      );
      expect(find.text('alex@example.com'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final field in <Map<String, dynamic>?>[
    null,
    {'id': 77, 'type': 'phone', 'title': 'Telefon', 'is_ticket_field': true},
    {'id': 77, 'type': 'phone', 'title': 'Telefon', 'is_hidden': true},
    {'id': 77, 'type': 'phone', 'title': 'Telefon'},
  ]) {
    testWidgets('phone summary follows offered form metadata: $field', (
      tester,
    ) async {
      await open(
        tester,
        language: 'cs',
        contactData: {'phone': '+420 777 000 099'},
        extraFields: [if (field != null) field],
      );
      final offered =
          field != null &&
          field['is_ticket_field'] != true &&
          field['is_hidden'] != true;
      final summary = find.byKey(const ValueKey('contact-phone-summary'));
      expect(summary, offered ? findsOneWidget : findsNothing);
      if (offered)
        expect(
          find.descendant(of: summary, matching: find.text('+420 777 000 099')),
          findsOneWidget,
        );
      expect(tester.takeException(), isNull);
    });
  }
  for (final cleared in [null, '']) {
    testWidgets(
      'explicit cleared phone stays empty despite legacy canonical value: $cleared',
      (tester) async {
        await open(
          tester,
          language: 'cs',
          contactData: {'phone': '+420 777 000 099'},
          extraFields: [
            {'id': 77, 'type': 'phone', 'title': 'Telefon'},
          ],
          answers: [
            {'77': cleared},
          ],
        );
        final summary = find.byKey(const ValueKey('contact-phone-summary'));
        expect(
          find.descendant(of: summary, matching: find.text('Nevyplněno')),
          findsOneWidget,
        );
        expect(find.text('+420 777 000 099'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'all remaining configured answers and source form survive contact promotion',
    (tester) async {
      await open(
        tester,
        language: 'cs',
        formCount: 2,
        contactData: {'phone': '+420 777 000 099'},
        extraFields: [
          {'id': 77, 'type': 'phone', 'title': 'Telefon na organizátora'},
          {'id': 78, 'type': 'email', 'title': 'E-mail pro potvrzení'},
          {'id': 79, 'type': 'name', 'title': 'Křestní jméno'},
          {'id': 80, 'type': 'surname', 'title': 'Příjmení účastníka'},
          {'id': 81, 'type': 'text', 'title': 'Další požadavek'},
          {
            'id': 82,
            'type': 'text',
            'title': 'Interní odpověď',
            'is_hidden': true,
          },
        ],
        answers: [
          {'77': '+420 777 000 099'},
          {'78': 'alex@example.com'},
          {'79': 'Alex'},
          {'80': 'Novotný'},
          {'81': 'Příchod v 18 hodin'},
          {'82': 'Domluveno s pořadatelem'},
        ],
      );
      for (final title in [
        'Telefon na organizátora',
        'E-mail pro potvrzení',
        'Křestní jméno',
        'Příjmení účastníka',
        'Další požadavek',
      ]) {
        expect(find.text(title), findsOneWidget);
      }
      expect(find.textContaining('Interní odpověď'), findsOneWidget);
      expect(find.text('Domluveno s pořadatelem'), findsOneWidget);
      expect(find.textContaining('Přihláška na ples'), findsOneWidget);
      final answers = tester.widget<ExpansionTile>(
        find.byKey(const PageStorageKey(('order-answers', 42))),
      );
      expect(answers.initiallyExpanded, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'offered phone has one canonical draft and global discard owner',
    (tester) async {
      await open(
        tester,
        language: 'cs',
        writable: true,
        contactData: {'phone': '+420 777 000 099'},
        extraFields: [
          {'id': 77, 'type': 'phone', 'title': 'Telefon na organizátora'},
        ],
      );
      final controller = tester
          .widget<OrderDetailView>(find.byType(OrderDetailView))
          .controller;
      await tester.tap(
        find.byTooltip('${CommonStrings.edit}: Telefon na organizátora'),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '+420 777 000 099',
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).keyboardType,
        TextInputType.phone,
      );
      await tester.enterText(find.byType(TextField), '+420 777 000 100');
      await tester.pump();
      expect(controller.dirtyInlineDraftCount, 1);
      expect(controller.dirtyDraftCount, 1);
      expect(find.text(CommonStrings.saveChanges), findsOneWidget);
      controller.discardDraft();
      await tester.pumpAndSettle();
      expect(controller.dirty, isFalse);
      expect(find.text('+420 777 000 099'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'contact email preserves a shared pending draft when opening its canonical pencil',
    (tester) async {
      await open(
        tester,
        language: 'en',
        writable: true,
        extraFields: [
          {'id': 78, 'type': 'email', 'title': 'Contact email'},
        ],
      );
      final controller = tester
          .widget<OrderDetailView>(find.byType(OrderDetailView))
          .controller;
      controller.email.text = 'pending@example.invalid';
      await tester.pump();
      expect(find.text('pending@example.invalid'), findsOneWidget);
      await tester.tap(find.byTooltip('${CommonStrings.edit}: Contact email'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'pending@example.invalid',
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).keyboardType,
        TextInputType.emailAddress,
      );
      expect(controller.dirtyInlineDraftCount, 0);
      expect(controller.dirtyDraftCount, 1);
      controller.discardDraft();
      await tester.pumpAndSettle();
      expect(controller.email.text, 'alex@example.com');
      expect(controller.dirty, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  for (final mobile in [false, true]) {
    testWidgets(
      'concept A composition and customer overview action: mobile=$mobile',
      (tester) async {
        await open(
          tester,
          language: 'cs',
          branded: true,
          dark: true,
          canCancel: true,
          writable: true,
          canNote: true,
          orderState: 'sent',
          ticketState: 'paid',
          size: mobile ? const Size(400, 1050) : const Size(760, 1100),
          textScale: mobile ? 1.6 : 1,
          orderSymbol: 'AB12CD34EF',
          contactData: {
            'name': 'Tomáš',
            'surname': 'Novotný',
            'email': 'tomas@example.invalid',
            'phone': '+420 777 000 099',
          },
          extraFields: [
            {'id': 101, 'type': 'text', 'title': 'Další požadavek'},
          ],
          answers: [
            {'101': 'Přijdeme po 18. hodině.'},
          ],
          price: 450,
          productsOverride: [
            {'id': 501, 'title': 'Místo', 'price': 450},
          ],
          paymentOverride: {
            'status': 'fully_paid',
            'received': 450,
            'returned': 0,
            'dueNow': 0,
            'totalOutstanding': 0,
          },
        );
        expect(find.text('Kontakt zákazníka'), findsNothing);
        expect(find.text('Podrobnosti platby'), findsNothing);
        expect(find.text('Zobrazit e-maily'), findsNothing);
        expect(find.text('Vstupenky a místa'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('contact-phone-summary')),
          findsNothing,
        );
        expect(
          tester.getTopLeft(find.byType(OrderPaymentSummary)).dy,
          lessThan(tester.getTopLeft(find.text('Tomáš Novotný')).dy),
        );
        final customer = find.byTooltip('Zákaznický přehled');
        expect(customer, findsOneWidget);
        expect(tester.getSize(customer).width, greaterThanOrEqualTo(44));
        expect(tester.getSize(customer).height, greaterThanOrEqualTo(44));
        final glyph = find.descendant(
          of: customer,
          matching: find.byIcon(Icons.open_in_new),
        );
        expect(tester.widget<Icon>(glyph).size, 16);
        final title = find.text(
          mobile ? 'AB12CD34EF' : 'Objednávka AB12CD34EF',
        );
        expect(
          (tester.getCenter(glyph).dy - tester.getCenter(title).dy).abs(),
          lessThan(1),
        );
        if (!mobile) {
          expect(
            (tester.getCenter(find.text('Odesláno')).dy -
                    tester.getCenter(find.text('Stornovat objednávku')).dy)
                .abs(),
            lessThan(8),
          );
        }
        final note = find.descendant(
          of: find.byKey(const ValueKey(('hidden-note', 42))),
          matching: find.byType(TextField),
        );
        expect(note, findsOneWidget);
        expect(
          tester.widget<TextField>(note).decoration!.border,
          isA<OutlineInputBorder>(),
        );
        expect(tester.takeException(), isNull);
        await capture(
          tester,
          mobile ? 'native-a-mobile-large-text' : 'native-a-desktop',
        );
      },
    );
  }

  for (final dark in [false, true]) {
    for (final writable in [false, true]) {
      testWidgets('overdue note presentation dark=$dark writable=$writable', (
        tester,
      ) async {
        await open(
          tester,
          language: 'cs',
          branded: true,
          dark: dark,
          writable: writable,
          canNote: writable,
          size: writable ? const Size(400, 1100) : const Size(760, 1100),
          textScale: writable ? 1.4 : 1,
          paymentOverride: {
            'status': 'partially_paid',
            'received': 100,
            'returned': 0,
            'totalOutstanding': 300,
            'dueNow': 300,
            'dueAt': '2026-10-01T12:00:00Z',
            'finalDeadline': '2026-10-01T12:00:00Z',
            'overdue': true,
          },
        );
        expect(find.text('Po splatnosti'), findsOneWidget);
        expect(find.text('Skrytá poznámka'), findsOneWidget);
        expect(find.textContaining('1. 10. 2026'), findsOneWidget);
        final field = find.descendant(
          of: find.byKey(const ValueKey(('hidden-note', 42))),
          matching: find.byType(TextField),
        );
        expect(field, writable ? findsOneWidget : findsNothing);
        if (writable) {
          expect(tester.widget<TextField>(field).decoration!.hintText, isNull);
          expect(tester.widget<TextField>(field).controller!.text, isEmpty);
          expect(find.text('Bez poznámky'), findsNothing);
        }
        await capture(
          tester,
          'native-overdue-${dark ? 'dark' : 'light'}-${writable ? 'editable-narrow' : 'readonly-wide'}',
        );
        if (writable) {
          final controller = tester
              .widget<OrderDetailView>(find.byType(OrderDetailView))
              .controller;
          await tester.enterText(
            field,
            'Domluveno s pořadatelem.\nDoplatek při příchodu.',
          );
          await tester.pump();
          expect(controller.dirtyInlineDraftCount, 1);
          expect(find.text(CommonStrings.saveChanges), findsOneWidget);
          await capture(tester, 'native-note-draft-${dark ? 'dark' : 'light'}');
          controller.discardDraft();
          await tester.pumpAndSettle();
          expect(tester.widget<TextField>(field).controller!.text, isEmpty);
          expect(controller.dirty, isFalse);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final dark in [false, true]) {
    for (final (state, displayState, text) in [
      ('ordered', 'ordered', 'Ordered'),
      ('sent', 'sent', 'Sent'),
      ('waitlisted', 'withdrawn', 'Removed from waitlist'),
    ]) {
      testWidgets('header state matches the table color: $state dark=$dark', (
        tester,
      ) async {
        await open(
          tester,
          language: 'en',
          orderState: state,
          waitlistCounts: state == 'waitlisted' ? {'withdrawn': 1} : null,
          dark: dark,
        );
        final label = find.text(text);
        final box = tester.widget<Container>(
          find.ancestor(of: label, matching: find.byType(Container)).first,
        );
        final context = tester.element(label);
        final background = SingleDataGridHeader.defaultTrinaGridConfiguration(
          context,
          'en',
        ).style.gridBackgroundColor;
        expect(
          (box.decoration as BoxDecoration).color,
          Color.alphaBlend(
            OrderModel.singleDataGridStateToColor(displayState),
            background,
          ),
        );
        final foreground = tester.widget<Text>(label).style!.color!;
        final bg = (box.decoration as BoxDecoration).color!.computeLuminance();
        final fg = foreground.computeLuminance();
        final contrast = bg > fg
            ? (bg + 0.05) / (fg + 0.05)
            : (fg + 0.05) / (bg + 0.05);
        expect(contrast, greaterThanOrEqualTo(4.5));
      });
    }
  }

  testWidgets('assigned seats are shown only for actual floor-plan geometry', (
    tester,
  ) async {
    await open(
      tester,
      language: 'cs',
      ticketsEnabled: false,
      plansOverride: [
        {'id': 9, 'title': 'Sál'},
      ],
      placesOverride: [
        {'blueprintId': 9, 'spotId': 1, 'active': true},
        {'blueprintId': 9, 'spotId': 1, 'active': true},
        {'blueprintId': 9, 'spotId': 2, 'active': false},
        {'blueprintId': 9, 'spotId': 3, 'active': true, 'standing': true},
      ],
    );
    expect(find.text('1 přihláška · 1 přiřazené místo'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ordinary note precedes hidden note and header omits copy', (
    tester,
  ) async {
    await open(tester, language: 'cs', customerNote: 'Přijdeme po 18. hodině.');
    final note = find.text('Přijdeme po 18. hodině.');
    final hidden = find.text('Skrytá poznámka');
    expect(note, findsOneWidget);
    expect(tester.getTopLeft(note).dy, lessThan(tester.getTopLeft(hidden).dy));
    expect(find.byType(CopyButton), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('paid ticket offers guarded PDF generation', (tester) async {
    await open(tester, language: 'cs', ticketState: 'paid', tab: 'tickets');
    await tester.tap(find.byKey(const ValueKey('ticket-selection-100')));
    await tester.pumpAndSettle();
    expect(find.byType(AsyncDownloadButton), findsOneWidget);
    expect(find.text('Stáhnout PDF'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final language in ['cs', 'en']) {
    final expectedTickets = language == 'cs'
        ? {
            0: '0 vstupenek',
            1: '1 vstupenka',
            2: '2 vstupenky',
            5: '5 vstupenek',
          }
        : {0: '0 tickets', 1: '1 ticket', 2: '2 tickets', 5: '5 tickets'};
    final expectedApplications = language == 'cs'
        ? {
            0: '0 přihlášek',
            1: '1 přihláška',
            2: '2 přihlášky',
            5: '5 přihlášek',
          }
        : {
            0: '0 applications',
            1: '1 application',
            2: '2 applications',
            5: '5 applications',
          };
    for (final tickets in [true, false]) {
      for (final count in [0, 1, 2, 5]) {
        testWidgets(
          '$language overview labels $count ${tickets ? 'tickets' : 'applications'} correctly',
          (tester) async {
            await open(
              tester,
              language: language,
              count: count,
              ticketsEnabled: tickets,
            );
            final countLabel = (tickets
                ? expectedTickets
                : expectedApplications)[count]!;
            final placesLabel = language == 'cs'
                ? '0 přiřazených míst'
                : '0 assigned places';
            expect(find.text(countLabel), findsOneWidget);
            expect(find.textContaining(placesLabel), findsNothing);
            expect(
              find.text(
                language == 'cs' ? 'Obsah objednávky' : 'Order contents',
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  }

  testWidgets(
    'single application preserves repeated historical product instances and exposes one editor',
    (tester) async {
      await open(
        tester,
        language: 'en',
        ticketsEnabled: false,
        maximum: 1,
        writable: true,
      );
      expect(find.text('Historical supper'), findsNWidgets(2));
      final rows = tester
          .widgetList<ListTile>(find.byType(ListTile))
          .where(
            (row) =>
                row.title is Text &&
                (row.title as Text).data == 'Historical supper',
          )
          .toList();
      expect(rows, hasLength(2));
      expect((rows[0].trailing as Text).data, contains('125'));
      expect((rows[1].trailing as Text).data, contains('275'));
      expect(find.text('Application 100'), findsNothing);
      expect(find.text('Edit products'), findsOneWidget);
      expect(find.text('Applications and places'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hidden issuance preserves occasion terminology without enabling downloads',
    (tester) async {
      await open(
        tester,
        language: 'en',
        count: 2,
        issuanceHidden: true,
        maximum: 2,
      );
      expect(find.text('Ticket 100'), findsOneWidget);
      expect(find.text('Ticket 101'), findsOneWidget);
      expect(find.text('Historical supper'), findsNWidgets(2));
      await tester.ensureVisible(find.text('Ticket 101'));
      await tester.tap(find.text('Ticket 101'));
      await tester.pumpAndSettle();
      expect(find.text('Historical supper'), findsNWidgets(4));
      expect(find.text('2 tickets'), findsOneWidget);
      expect(find.text('Tickets and places'), findsOneWidget);
      expect(find.byType(AsyncDownloadButton), findsNothing);
      expect(find.textContaining('assigned places'), findsNothing);
      expect(find.text('Edit products'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mobile navigation stays beside close and expand is absent', (
    tester,
  ) async {
    var closed = 0;
    await open(
      tester,
      language: 'en',
      size: const Size(360, 800),
      onClose: () => closed++,
    );
    final close = find.byIcon(Icons.close);
    expect(find.byIcon(Icons.open_in_full), findsNothing);
    expect(find.byIcon(Icons.close_fullscreen), findsNothing);
    final previous = find.byIcon(Icons.chevron_left);
    expect(tester.getTopLeft(close).dy, tester.getTopLeft(previous).dy);
    expect(tester.getBottomRight(close).dx, lessThanOrEqualTo(360));
    await tester.tap(close);
    expect(closed, 1);
    expect(tester.takeException(), isNull);
  });
  for (final language in ['cs', 'en']) {
    testWidgets(
      '$language answers are open and missing labels use translated field metadata',
      (tester) async {
        await open(
          tester,
          language: language,
          count: 0,
          extraFields: [
            {
              'id': 201,
              'type': 'city',
              'title': null,
              'is_ticket_field': false,
            },
            {
              'id': 202,
              'type': 'text',
              'title': 'null',
              'is_ticket_field': false,
            },
            {
              'id': 203,
              'type': 'text',
              'title': 'Custom question',
              'is_ticket_field': false,
            },
          ],
          answers: [
            {'201': 'Praha'},
            {'202': 'A saved answer'},
            {'203': 'Custom answer'},
          ],
        );
        expect(find.text('Praha'), findsOneWidget);
        expect(find.text('A saved answer'), findsOneWidget);
        expect(find.text('Custom question'), findsOneWidget);
        expect(find.text('null'), findsNothing);
        final answerTile = tester.widget<ExpansionTile>(
          find.byKey(const PageStorageKey(('order-answers', 42))),
        );
        expect(answerTile.initiallyExpanded, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'ticket expansion exposes local selection and clear-all removes it without a route change',
    (tester) async {
      await open(tester, language: 'en', count: 2, tab: 'tickets');
      await tester.tap(find.text('T-100'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Semantics>(
              find.byKey(const ValueKey('ticket-selection-100')),
            )
            .properties
            .selected,
        isTrue,
      );
      expect(find.byIcon(Icons.confirmation_number_outlined), findsNWidgets(2));
      expect(find.text('Historical supper'), findsNWidgets(2));
      await tester.tap(find.text('Show all entries'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Semantics>(
              find.byKey(const ValueKey('ticket-selection-100')),
            )
            .properties
            .selected,
        isFalse,
      );
      expect(find.byIcon(Icons.confirmation_number_outlined), findsNWidgets(2));
      expect(find.text('T-101'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  group('Order cancellation', () {
    late Completer<void> terms;
    var requests = 0;

    setUpAll(() async {
      await Supabase.initialize(
        url: 'https://cancellation-review.example.invalid',
        publishableKey: 'fixture',
        authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false,
          localStorage: EmptyLocalStorage(),
          detectSessionInUri: false,
        ),
        httpClient: MockClient((request) async {
          expect(request.url.path, endsWith('/rpc/get_cancellation_context'));
          expect(jsonDecode(request.body), {'p_order': 42});
          requests++;
          if (requests == 1) {
            await terms.future;
            return http.Response(
              '{"message":"Test connection failure"}',
              400,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            '{"configured":false,"canCancel":true}',
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
    });
    tearDownAll(() => Supabase.instance.dispose());

    testWidgets('opens the review while order terms are loading', (
      tester,
    ) async {
      terms = Completer<void>();
      await open(tester, language: 'en', writable: true, canCancel: true);
      await tester.tap(find.text('Cancel order'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Cancel the entire order'), findsOneWidget);
      expect(find.text('Loading cancellation terms…'), findsOneWidget);
      expect(find.text('Confirm cancellation'), findsNothing);
      terms.complete();
      await tester.pumpAndSettle();
      expect(find.text('Could not load cancellation terms.'), findsOneWidget);
      expect(find.text('Confirm cancellation'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel the entire order'), findsOneWidget);
      expect(find.text('Confirm cancellation'), findsOneWidget);
      expect(requests, 2);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel order'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
  testWidgets(
    'overview uses canonical tabs, exposes customer link and keeps hidden note below contact',
    (tester) async {
      await open(tester, language: 'en');
      expect(find.byType(TabBar), findsOneWidget);
      expect(find.byType(Tab), findsNWidgets(5));
      expect(find.byIcon(Icons.open_in_new), findsOneWidget);
      expect(find.text('Hidden note'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Hidden note')).dy,
        lessThan(tester.getTopLeft(find.text('Order contents')).dy),
      );
      expect(find.text('Cancel order'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancel capability does not expose mutation to a read-only viewer',
    (tester) async {
      await open(tester, language: 'en', canCancel: true, writable: false);
      expect(find.text('Cancel order'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('order answers edit one field inline and retain failed drafts', (
    tester,
  ) async {
    final original = [
      {'201': 'Praha'},
      {'202': 'customer@example.com'},
      {'203': 'Lunch'},
    ];
    final detail = OrderAdminDetail({
      'order': {
        'id': 42,
        'order_symbol': 'ORD-42',
        'state': 'ordered',
        'form_id': 88,
        'allowedActions': ['edit'],
      },
      'capabilities': {'write': true},
      'answers': original,
      'fields': [
        {'id': 201, 'type': 'city', 'is_ticket_field': false},
        {'id': 202, 'type': 'email', 'is_ticket_field': false},
        {'id': 203, 'type': 'product_type', 'is_ticket_field': false},
      ],
    });
    final previousContext = RightsService.occasionLinkModelNotifier.value;
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
      occasion: OccasionModel(
        id: 71,
        isOpen: true,
        isHidden: false,
        isPromoted: false,
      ),
    );
    final writes = <Map<String, dynamic>>[];
    var reject = true;
    final controller =
        OrderDetailController(
            orderId: 42,
            occasionId: 71,
            read: (name, args) async {
              if (name == 'get_order_admin_detail') {
                return {'code': 200, 'data': detail.json};
              }
              expect(name, 'update_order_detail_responses');
              if (reject) return {'code': 409};
              writes.add(args);
              return {'code': 200};
            },
          )
          ..detail = detail
          ..loading = false;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      RightsService.occasionLinkModelNotifier.value = previousContext;
    });
    final environment = WidgetEnvironmentFixture(
      locale: const Locale('en'),
      translations: jsonDecode(
        File('assets/translations/en.json').readAsStringSync(),
      ) as Map<String, dynamic>,
    );
    var allowed = true;
    await environment.pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: OrderDetailAnswers(
            detail: detail,
            controller: controller,
            canEdit: () => allowed,
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.edit_outlined), findsNWidgets(2));
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('Edit: City'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Brno');
    await tester.pump();
    expect(controller.dirty, isTrue);
    expect(find.text(CommonStrings.save), findsNothing);
    await expectLater(
      controller.saveDrafts(),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        'This value has changed. Cancel your edit and reload the order.',
      )),
    );
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Brno',
    );
    expect(controller.dirty, isTrue);
    allowed = false;
    await expectLater(controller.saveDrafts(), throwsA(isA<StateError>()));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(controller.dirty, isTrue);
    allowed = true;
    reject = false;
    await controller.saveDrafts();
    await tester.pumpAndSettle();
    expect(writes, [
      {
        'p_order': 42,
        'p_form': 88,
        'p_expected_fields': original,
        'p_responses': {'201': 'Brno'},
      },
    ]);
    expect(controller.dirty, isFalse);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('Edit: City'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Discarded draft');
    expect(controller.dirty, isTrue);
    controller.discardDraft();
    await tester.pumpAndSettle();
    expect(controller.dirty, isFalse);
    expect(find.byType(TextField), findsNothing);
    expect(writes, hasLength(1));
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'right-hand row pencil opens the shared email draft inline with global discard',
    (tester) async {
      await open(
        tester,
        language: 'en',
        writable: true,
        extraFields: [
          {
            'id': 202,
            'type': 'email',
            'title': 'Contact email',
            'is_ticket_field': false,
          },
        ],
        answers: [
          {'202': 'alex@example.com'},
        ],
      );
      final controller = tester
          .widget<OrderDetailView>(find.byType(OrderDetailView))
          .controller;
      final edit = find.byTooltip('Edit: Contact email');
      await tester.ensureVisible(edit);
      expect(
        tester.getCenter(edit).dy,
        greaterThan(tester.getCenter(find.text('Contact email')).dy),
      );
      expect(find.text('Edit email'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      final input = find.byType(TextField);
      expect(input, findsOneWidget);
      expect(
        tester.widget<TextField>(input).controller,
        same(controller.email),
      );
      final beforeDraft = tester.getTopLeft(input);
      await tester.enterText(input, 'draft@example.invalid');
      await tester.pump();
      expect(
        tester.getTopLeft(input),
        beforeDraft,
        reason: 'Global save controls must not shift the form',
      );
      expect(controller.dirtyDraftCount, 1);
      expect(controller.dirtyInlineDraftCount, 0);
      expect(find.text('Save changes'), findsOneWidget);
      await tester.tap(find.text('Discard changes'));
      await tester.pumpAndSettle();
      expect(controller.email.text, 'alex@example.com');
      expect(controller.dirty, isFalse);
      expect(find.text('Save changes'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'Escape from a focused inline textbox requests guarded detail close without dropping its draft',
    (tester) async {
      var closes = 0;
      await open(
        tester,
        language: 'en',
        writable: true,
        extraFields: [
          {
            'id': 202,
            'type': 'text',
            'title': 'Company',
            'is_ticket_field': false,
          },
        ],
        answers: [
          {'202': 'Praha'},
        ],
        onClose: () => closes++,
      );
      final edit = find.byTooltip('Edit: Company');
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Brno');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closes, 1);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'Brno',
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'one sticky action bar covers multiple inline drafts and globally discards them',
    (tester) async {
      await open(
        tester,
        language: 'en',
        writable: true,
        extraFields: [
          {
            'id': 301,
            'type': 'text',
            'title': 'Company',
            'is_ticket_field': false,
          },
          {
            'id': 302,
            'type': 'phone',
            'title': 'Telephone',
            'is_ticket_field': false,
          },
        ],
        answers: [
          {'301': 'Original company'},
          {'302': '12345'},
        ],
      );
      await tester.ensureVisible(find.byTooltip('Edit: Company'));
      await tester.tap(find.byTooltip('Edit: Company'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Draft company');
      await tester.pump();
      await tester.ensureVisible(find.byTooltip('Edit: Telephone'));
      await tester.tap(find.byTooltip('Edit: Telephone'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '98765');
      await tester.pump();
      expect(find.text(CommonStrings.saveChanges), findsOneWidget);
      expect(find.textContaining('Neuloženo'), findsNothing);
      expect(find.text(CommonStrings.save), findsNothing);
      final saveRect = tester.getRect(find.text(CommonStrings.saveChanges));
      expect(
        saveRect.top,
        greaterThan(tester.getRect(find.byType(TabBar)).top),
      );
      expect(
        saveRect.bottom,
        lessThan(tester.getBottomRight(find.byType(OrderDetailView)).dy),
      );
      expect(
        find.text(CommonStrings.saveChanges).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.text(DataGridStrings.discardChanges));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Original company'), findsOneWidget);
      expect(find.text('12345'), findsOneWidget);
      expect(find.text(CommonStrings.saveChanges), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
