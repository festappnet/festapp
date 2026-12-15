import 'package:festapp_core/time.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_api.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_policy_editor.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _LocalPolicies extends CancellationApi {
  _LocalPolicies()
    : super(
        SupabaseClient(
          'https://settlement.example.invalid',
          'test',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
        ),
      );

  final saved = <int, CancellationData>{};

  @override
  Future<CancellationData> policy(
    int unit, {
    String? profile,
    bool organization = false,
  }) async => saved[unit] ?? {'version': 0, 'forms': []};

  @override
  Future<CancellationData> publish(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    int expectedDraft = 0,
    bool organization = false,
  }) async {
    return saved[unit] = {
      'version': version + 1,
      'profileVersion': version + 1,
      'effectiveAt': effectiveAt.toUtc().toIso8601String(),
      'rules': rules,
      'forms': [],
    };
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _field(
  WidgetTester tester,
  String label,
  String value, {
  int index = 0,
}) async {
  final finder = find.widgetWithText(TextFormField, label).at(index);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, value);
  await tester.pumpAndSettle();
}

Future<void> _load(WidgetTester tester, _LocalPolicies api, int unit) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: CancellationPolicyEditor(
              key: ValueKey(unit),
              api: api,
              unit: unit,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(OccasionTimeContext.initializeTimeZones);

  testWidgets(
    'the same narrow editor publishes the travel and workshop bands independently',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = _LocalPolicies();

      await _load(tester, api, 1);
      await _field(tester, 'Policy name', 'Hvězda Mořská');
      await _tap(tester, find.text('Use inherited policy'));
      await _tap(tester, find.text('All forms').last);
      await _tap(tester, find.text('Price after discounts'));
      await _tap(tester, find.text('Price before discounts').last);
      for (final (index, from, to, percent) in [
        (0, '31', '60', '20'),
        (1, '15', '30', '50'),
        (2, '0', '14', '100'),
      ]) {
        await _tap(tester, find.text('Add band'));
        await _field(tester, 'From (days)', from, index: index);
        await _field(tester, 'To (days)', to, index: index);
        await _field(tester, 'Rate or amount', percent, index: index);
      }
      await _tap(tester, find.text('Publish policy'));
      final travel = api.saved[1]!['rules'] as Map;
      expect(travel['name'], 'Hvězda Mořská');
      expect(travel['basis'], 'gross');
      expect(
        (travel['bands'] as List).map(
          (band) => (band['from'], band['to'], band['value']),
        ),
        [(0, 14, 100), (15, 30, 50), (31, 60, 20)],
      );

      await _load(tester, api, 2);
      await _field(tester, 'Policy name', 'Ceramics workshop');
      await _tap(tester, find.text('Use inherited policy'));
      await _tap(tester, find.text('All forms').last);
      await _tap(tester, find.text('Add band'));
      await _field(tester, 'From (days)', '7');
      await _field(tester, 'To (days)', '1000');
      await _tap(tester, find.text('Percentage'));
      await _tap(tester, find.text('No fee').last);
      await _tap(tester, find.text('Publish policy'));
      final workshop = api.saved[2]!['rules'] as Map;
      expect(workshop['basis'], 'net');
      expect(
        (workshop['bands'] as List).single,
        containsPair('method', 'zero'),
      );
      expect((api.saved[1]!['rules'] as Map)['name'], 'Hvězda Mořská');
      expect(tester.takeException(), isNull);
    },
  );
}
