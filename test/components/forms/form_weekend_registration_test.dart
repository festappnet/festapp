import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/views/form_page.dart';
import 'package:fstapp/components/forms/views/order_preview_screen.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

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

  testWidgets('weekend registration rechecks lodging and preserves add-ons', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final definition = jsonDecode(
      File('test/fixtures/multipage_weekend_form.json').readAsStringSync(),
    );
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
    final price = find.textContaining(RegExp(r'^570\s*Kč'));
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
    expect(summary.totalPrice, 210);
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
      'Program navíc: Sobotní dílna',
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
  });
}
