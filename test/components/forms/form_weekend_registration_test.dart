import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/models/holder_models/birth_date_field_holder.dart';
import 'package:fstapp/components/forms/views/form_page.dart';
import 'package:fstapp/components/forms/widgets_view/birth_date_field_builder.dart';
import 'package:fstapp/components/forms/views/order_preview_screen.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../../support/fixtures/local_app_storage_fixture.dart';
import '../../support/fixtures/root_supabase_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

class _FormsRouter extends RootStackRouter {
  @override
  List<AutoRoute> get routes => [
    AutoRoute(
      path: '/',
      page: PageInfo(
        'FormFixture',
        builder: (_) => FormPage(formLink: 'navsteva'),
      ),
    ),
  ];
}

void main() {
  WidgetEnvironmentFixture.register();

  testWidgets(
    'birth date supports typed and calendar entry with the same validation',
    (tester) async {
      final formKey = GlobalKey<FormBuilderState>();
      final translations = (jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ) as Map).cast<String, dynamic>();
      await WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: translations,
      ).pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: FormBuilder(
              key: formKey,
              child: Column(
                children: [
                  BirthDateFieldBuilder(
                    fieldHolder: BirthDateFieldHolder(
                      id: 5,
                      fieldType: 'birth_date',
                      isRequired: true,
                      title: 'Datum narození',
                      minYear: 18,
                      isHard: true,
                      message: 'Minimální věk je {minAge}.',
                    ),
                    eventDate: DateTime(2026, 6, 1),
                  ),
                  BirthDateFieldBuilder(
                    fieldHolder: BirthDateFieldHolder(
                      id: 6,
                      fieldType: 'birth_date',
                      isRequired: false,
                      title: 'Datum narození účastníka',
                      minYear: 18,
                      message: 'Doporučený věk je {minAge}.',
                    ),
                    eventDate: DateTime(2026, 6, 1),
                    isCardDesign: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final buyer = find.byType(TextField).first;
      final attendee = find.byType(TextField).last;
      final form = formKey.currentState!;
      final translationsCommon = translations['Common'] as Map;
      expect(form.validate(focusOnInvalid: false), isFalse);
      await tester.pump();
      expect(
        find.text(translationsCommon['fieldCannotBeEmpty'] as String),
        findsOneWidget,
      );
      expect(form.fields['6']!.hasError, isFalse);

      Future<void> checkDate(
        String text,
        DateTime? expected, {
        required bool valid,
      }) async {
        await tester.enterText(buyer, text);
        expect(form.validate(focusOnInvalid: false), valid);
        await tester.pump();
        expect(form.fields['5']!.value, expected);
      }

      await checkDate('31. 2. 2000', null, valid: false);
      expect(
        find.text(translationsCommon['invalidFormat'] as String),
        findsOneWidget,
      );
      await checkDate('1/1/9999', DateTime(9999), valid: false);
      await checkDate('1/6/2010', DateTime(2010, 6, 1), valid: false);
      expect(find.text('Minimální věk je 18.'), findsOneWidget);
      await checkDate('29. 2. 2000', DateTime(2000, 2, 29), valid: true);
      await checkDate('29/02/2000', DateTime(2000, 2, 29), valid: true);

      await tester.enterText(attendee, '1. 6. 2010');
      await tester.pump();
      expect(find.text('Doporučený věk je 18.', findRichText: true), findsOneWidget);
      expect(form.validate(focusOnInvalid: false), isTrue);
      final calendar = find
          .byTooltip(
            (translations['PersonFields'] as Map)['birthDateCalendar']
                as String,
          )
          .first;
      await tester.tap(calendar);
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      final dialog = tester.widget<DatePickerDialog>(
        find.byType(DatePickerDialog),
      );
      expect(dialog.initialDate, DateTime(2000, 2, 29));
      final material = MaterialLocalizations.of(
        tester.element(find.byType(DatePickerDialog)),
      );
      await tester.tap(find.text(material.okButtonLabel));
      await tester.pumpAndSettle();
      expect(form.saveAndValidate(focusOnInvalid: false), isTrue);
      expect(form.value['5'], DateTime(2000, 2, 29));
      expect(form.value['6'], DateTime(2010, 6, 1));
    },
  );

  testWidgets('weekend refresh preserves valid add-ons', (tester) async {
    tester.view.physicalSize = const Size(390, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final storage = await tester.runAsync(LocalAppStorageFixture.open);
    addTearDown(() => storage!.dispose());
    final definition = jsonDecode(
      File('test/fixtures/multipage_weekend_form.json').readAsStringSync(),
    );
    final program = (definition['fields'] as List).singleWhere(
      (field) => field['id'] == 203,
    )['product_type_data'];
    program['type'] = 'other';
    final workshop = (program['products'] as List).single as Map;
    workshop['max_per_participant'] = 2;
    workshop['buyer_fields'] = [
      {
        'id': 'note',
        'type': 'text',
        'label': 'Vzkaz k dílně',
        'required': false,
      },
      {
        'id': 'materials',
        'type': 'select_many',
        'label': 'Materiály',
        'required': true,
        'options': [
          {'id': 'paper', 'label': 'Papír'},
          {'id': 'clay', 'label': 'Hlína'},
        ],
      },
    ];
    var lodgingStillAvailable = true;
    final checks = <Map<String, dynamic>>[];
    final supabase = await tester.runAsync(
      () => RootSupabaseFixture.open((request) {
        final Object reply;
        if (request.url.path == '/rest/v1/rpc/check_form_room_capacity') {
          final input = (jsonDecode(request.body) as Map)
              .cast<String, dynamic>();
          checks.add(input);
          final people = input['p_people'] as List;
          final available =
              lodgingStillAvailable &&
              people.every((person) => person['sex'] == 'female');
          reply = {
            'available': available,
            if (!available) 'errorCode': 'ROOM_CAPACITY_EXCEEDED',
          };
        } else if (request.url.path == '/functions/v1/send-ticket-order') {
          definition['form_revision'] = 'updated-weekend-registration';
          final fields = workshop['buyer_fields'] as List;
          final materials = fields[1]['options'] as List;
          materials.removeWhere((option) => option['id'] == 'paper');
          reply = {'code': 409, 'errorCode': 'FORM_DEFINITION_CHANGED'};
        } else {
          expect(request.url.path, '/rest/v1/rpc/get_form_by_link');
          reply = {'code': 200, 'data': definition};
        }
        return http.Response(
          jsonEncode(reply),
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      }),
    );
    addTearDown(() => supabase!.dispose());

    final env = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: (jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ) as Map).cast<String, dynamic>(),
    );
    await env.pumpWidget(
      tester,
      MaterialApp.router(
        routerConfig: _FormsRouter().config(),
        builder: DependencyMaterialBridge.builder,
      ),
    );
    await tester.pumpAndSettle();

    Finder field(String name) => find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is FormBuilderField<String?> && widget.name == name,
      ),
      matching: find.byType(TextField),
    );
    Future<void> tapText(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tester.enterText(field('101'), 'Jana Nováková');
    await tester.enterText(field('102'), 'jana@example.com');
    await tapText('Další');
    expect(find.text('Účast a ubytování'), findsOneWidget);
    await tapText('Muž');
    await tapText('Lůžko na chatě');
    await tapText('Další');
    expect(find.text('Účast a ubytování'), findsOneWidget);
    expect(
      find.text('Pro zvolené účastníky už není volné ubytování.'),
      findsOneWidget,
    );

    await tapText('Žena');
    await tapText('Sobotní dílna');
    await tester.enterText(
      field('product:203:41:answer:note'),
      'Dvě místa spolu',
    );
    await tapText('Papír');
    await tapText('Hlína');
    final quantity = find.byWidgetPredicate(
      (widget) =>
          widget is FormBuilderField<int> &&
          widget.name == 'product:203:41:quantity',
    );
    final addUnit = find.byTooltip('Přidat kus');
    await tester.ensureVisible(addUnit);
    await tester.tap(addUnit);
    await tester.pumpAndSettle();
    final price = find.textContaining(RegExp(r'^660\s*Kč'));
    expect(price, findsOneWidget);
    final pinnedPrice = tester.getTopRight(price);
    expect(pinnedPrice.dy, lessThan(60));
    expect(pinnedPrice.dx, greaterThan(340));
    final mainScroll = tester.state<ScrollableState>(
      find.byType(Scrollable).first,
    );
    final previousOffset = mainScroll.position.pixels;
    mainScroll.position.jumpTo(
      previousOffset > 0 ? 0 : mainScroll.position.maxScrollExtent,
    );
    await tester.pumpAndSettle();
    expect(mainScroll.position.pixels, isNot(previousOffset));
    expect(tester.getTopRight(price), pinnedPrice);
    await tapText('Další');
    final nextHeading = find.text('Strava a příjezd');
    expect(nextHeading, findsOneWidget);
    expect(
      tester.getTopLeft(nextHeading).dy,
      greaterThan(tester.getBottomLeft(price).dy),
    );
    await tapText('Vegetariánská strava');
    await tapText('Bez lepku');
    await tester.enterText(field('302'), 'Dorazím v pátek po 19. hodině.');
    await tapText('Zpět');
    await tapText('Další');
    expect(find.text('Dorazím v pátek po 19. hodině.'), findsOneWidget);

    lodgingStillAvailable = false;
    await tapText('Přejít k souhrnu');
    expect(find.byType(OrderPreviewScreen), findsNothing);
    expect(find.text('Účast a ubytování'), findsOneWidget);
    await tapText('Místo pro vlastní stan');
    await tapText('Další');
    await tapText('Přejít k souhrnu');
    expect(find.byType(OrderPreviewScreen), findsOneWidget);
    final summary = tester.widget<OrderPreviewScreen>(
      find.byType(OrderPreviewScreen),
    );
    expect(summary.totalPrice, 300);
    final submit = find.descendant(
      of: find.byType(OrderPreviewScreen),
      matching: find.byType(FilledButton),
    );
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    final answers = tester
        .widgetList<SelectableText>(
          find.descendant(
            of: find.byType(OrderPreviewScreen),
            matching: find.byType(SelectableText),
          ),
        )
        .map((widget) => widget.textSpan?.toPlainText())
        .whereType<String>()
        .join(' ');
    for (final value in [
      'Jana Nováková',
      'Místo pro vlastní stan',
      '2 × Sobotní dílna',
      'Vzkaz k dílně: Dvě místa spolu',
      'Materiály: Papír, Hlína',
      'Vegetariánská strava, Bez lepku',
      'Dorazím v pátek po 19. hodině.',
    ]) {
      expect(answers, contains(value));
    }
    expect(
      checks.map((call) => call['p_people']),
      containsAll([
        [
          {
            'sex': 'male',
            'products': ['31'],
          },
        ],
        [
          {
            'sex': 'female',
            'products': ['31'],
          },
        ],
      ]),
    );

    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    final backToForm = find.text('Zpět na formulář');
    // The Edge function response is decoded in a real isolate.
    for (
      var attempt = 0;
      attempt < 100 && backToForm.evaluate().isEmpty;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    expect(backToForm, findsOneWidget);
    final submissions = supabase!.requests.where(
      (request) => request.url.path.endsWith('/send-ticket-order'),
    );
    expect(submissions, hasLength(1));
    final order = jsonDecode(submissions.single.body)['orderDetails'];
    expect(order['form_revision'], 'weekend-registration');
    final products = order['ticket'][0]['fields'] as List;
    final submittedWorkshop = products.singleWhere(
      (field) => field['product_type'].toString() == '41',
    );
    expect(submittedWorkshop['quantity'], 2);
    await tapText('Zpět na formulář');
    final refresh = find.widgetWithText(TextButton, 'Obnovit');
    expect(refresh, findsOneWidget);
    expect(tester.widget<TextButton>(refresh).onPressed, isNotNull);
    await tester.ensureVisible(refresh);
    await tester.pumpAndSettle();
    await tester.tap(refresh);
    final refreshed = find.text(
      'Formulář se mezitím změnil. Před pokračováním zkontrolujte své odpovědi.',
    );
    // The conflict banner is replaced by the notice after the refresh applies.
    for (
      var attempt = 0;
      attempt < 100 && refresh.evaluate().isNotEmpty;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pumpAndSettle();
    expect(
      supabase.requests.where((r) => r.url.path.endsWith('/get_form_by_link')),
      hasLength(2),
    );
    expect(refresh, findsNothing);
    expect(refreshed, findsOneWidget);
    await tapText('Zpět');

    expect(find.text('Dvě místa spolu'), findsOneWidget);
    expect(tester.state<FormBuilderFieldState>(quantity).value, 2);
    final materials = find.byWidgetPredicate(
      (widget) =>
          widget is FormBuilderCheckboxGroup<String> &&
          widget.name == 'product:203:41:answer:materials',
    );
    expect(tester.state<FormBuilderFieldState>(materials).value, ['clay']);
    final workshopChoice = find.text('Sobotní dílna').first;
    await tester.ensureVisible(workshopChoice);
    await tester.tap(workshopChoice);
    await tester.pumpAndSettle();
    await tester.tap(workshopChoice);
    await tester.pumpAndSettle();
    expect(tester.state<FormBuilderFieldState>(quantity).value, 1);
    expect(find.text('Dvě místa spolu'), findsNothing);
  });
}
