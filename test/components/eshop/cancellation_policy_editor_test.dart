import 'dart:async';

import 'package:festapp_core/time.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/email_templates/email_preview_html.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_api.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_contract_editor.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_dialog.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_policy_editor.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_policy_model.dart';
import 'package:fstapp/components/eshop/cancellation/cancellation_policy_settings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../support/fixtures/cancellation_policy_fixture.dart';

class _LocalPolicies extends CancellationApi {
  _LocalPolicies()
    : super(
        SupabaseClient(
          'https://settlement.example.invalid',
          'test',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
        ),
      );

  final saved = <int, CancellationData>{1: travelPolicy()};
  final publications = <int, CancellationData>{};
  bool failLoad = false, failSave = false, conflict = false;
  DateTime? previewTime, simulationStart;
  CancellationData? simulationRules;
  bool staleBackfill = false, emptyBackfill = false;
  Completer<void>? previewGate;
  int applied = 0;
  String? appliedDocument;

  @override
  Future<int> recordContract(
    int order,
    int version,
    DateTime firstService,
    List<CancellationData> lines,
    String document,
  ) async {
    appliedDocument = document;
    return version + 1;
  }

  @override
  Future<CancellationData> previewBackfill(
    int unit,
    String profile,
    int version,
    DateTime from,
  ) async {
    expect(profile, saved[unit]!['profile']);
    expect(version, saved[unit]!['effectiveVersion']);
    expect(from.hour, 0);
    await previewGate?.future;
    return {
      'eligible': emptyBackfill ? 0 : 3,
      'needsReview': emptyBackfill ? 0 : 1,
      'skipped': 2,
      'confirmation': 'reviewed',
    };
  }

  @override
  Future<CancellationData> applyBackfill(
    int unit,
    String profile,
    int version,
    DateTime from, {
    required String evidence,
    required String confirmation,
  }) async {
    expect(evidence, 'Clause 5');
    expect(confirmation, 'reviewed');
    if (staleBackfill) {
      throw const PostgrestException(message: 'CANCELLATION_BACKFILL_CHANGED');
    }
    applied++;
    return {'applied': 3, 'needsReview': 1};
  }

  @override
  Future<CancellationData> policy(int unit, {String? profile}) async {
    if (failLoad) throw Exception('offline');
    return saved[unit] ?? {'version': 0, 'forms': []};
  }

  @override
  Future<void> renamePolicy(int unit, String profile, String name) async {
    expect(profile, saved[unit]!['profile']);
    saved[unit]!['displayName'] = name;
  }

  @override
  Future<CancellationData> savePolicyDraft(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    required int expectedDraft,
  }) async {
    if (failSave) throw Exception('offline');
    final previous = await policy(unit);
    if (version != previous['version'] ||
        expectedDraft != (previous['draftVersion'] ?? 0)) {
      throw const PostgrestException(message: 'CANCELLATION_POLICY_CHANGED');
    }
    return saved[unit] = {
      ...previous,
      'draftRules': {...rules}..remove('profileId'),
      'draftVersion': expectedDraft + 1,
      'draftEffectiveAt': effectiveAt.toUtc().toIso8601String(),
    };
  }

  @override
  Future<CancellationData> previewPublication(
    int unit,
    DateTime effectiveAt,
    CancellationData rules,
  ) async {
    previewTime = effectiveAt.toUtc();
    return {
      'assignments': [
        if (conflict)
          {
            'formId': 521,
            'before': {
              'profile': 'other',
              'name': 'Winter trip',
              'scope': 'forms',
              'version': 1,
            },
            'after': {
              'profile': rules['profileId'],
              'name': rules['name'],
              'scope': 'forms',
              'version': 2,
            },
            'conflict': true,
          },
      ],
      'confirmation': conflict ? 'approved-impact' : null,
    };
  }

  @override
  Future<CancellationData> publish(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    int expectedDraft = 0,
  }) async {
    final previous = await policy(unit);
    expect(version, previous['version']);
    expect(expectedDraft, previous['draftVersion'] ?? 0);
    expect(effectiveAt.toUtc(), previewTime);
    publications[unit] = rules;
    final published = {...rules}
      ..remove('profileId')
      ..remove('assignmentConfirmation');
    return saved[unit] = {
      ...previous,
      'version': version + 1,
      'profileVersion': version + 1,
      'effectiveAt': effectiveAt.toUtc().toIso8601String(),
      'effectiveSince': effectiveAt.toUtc().toIso8601String(),
      'effectiveVersion': version + 1,
      'rules': published,
      'effectiveRules': published,
      'draftVersion': 0,
      'draftRules': null,
    };
  }

  @override
  Future<CancellationData> simulate({
    required int unit,
    required CancellationData rules,
    required DateTime startsAt,
    required DateTime effectiveAt,
    required String reason,
    required List<CancellationData> lines,
    required List<CancellationData> movements,
  }) async {
    simulationStart = startsAt.toUtc();
    simulationRules = rules;
    expect(reason, 'withdrawal');
    expect(
      movements.every((m) => num.parse(m['amount'].toString()) == 0),
      isTrue,
    );
    return {'days': 20, 'fee': 2250, 'balance': 2250, 'currency': 'CZK'};
  }
}

class _FormPolicies extends _LocalPolicies {
  _FormPolicies() {
    final base = travelPolicy();
    const eventPolicy = {
      'name': 'Silvestrovská pouť',
      'scope': 'occasion',
      'source': 'occasion',
      'version': 1,
    };
    saved[1] = {
      ...base,
      'unit': 1,
      'profile': '4f477091-21bb-4a2d-b83f-73e489243487',
      'mode': 'inherit',
      'current': eventPolicy,
      'inherited': eventPolicy,
      'inheritedRules': base['rules'],
      'organizer': {
        'name': 'Podmínky pořadatele',
        'scope': 'unit',
        'source': 'unit',
        'version': 1,
      },
      'organizerRules': base['rules'],
      'rules': null,
      'effectiveRules': null,
      'effectiveVersion': null,
      'profiles': [],
    };
  }

  @override
  Future<CancellationData> policyContext(
    int? unit,
    int occasion, {
    int? form,
  }) async {
    expect((unit, occasion, form), (1, 12, 521));
    return saved[1]!;
  }

  @override
  Future<CancellationData> publish(
    int unit,
    int version,
    DateTime effectiveAt,
    CancellationData rules, {
    int expectedDraft = 0,
  }) async {
    final published = await super.publish(
      unit,
      version,
      effectiveAt,
      rules,
      expectedDraft: expectedDraft,
    );
    final directOrganizer = rules['inheritFrom'] == 'unit';
    return saved[unit] = {
      ...published,
      'mode': directOrganizer ? 'inherit' : 'disabled',
      'effectiveRules': rules,
      'current': directOrganizer
          ? saved[unit]!['organizer']
          : {'scope': 'disabled', 'source': 'form', 'version': version + 1},
    };
  }
}

class _LocalSettlement extends CancellationApi {
  _LocalSettlement({
    this.paid = 0,
    this.returned = 0,
    this.useFallback = false,
    this.requiresReview = false,
    this.unpublishedFixing = false,
    this.skipEmail = false,
    this.invoiceReview = false,
  }) : super(
         SupabaseClient(
           'https://settlement.example.invalid',
           'test',
           authOptions: const AuthClientOptions(autoRefreshToken: false),
         ),
       );

  final bool useFallback, requiresReview, unpublishedFixing, skipEmail;
  final bool invoiceReview;
  final num paid, returned;
  CancellationData? confirmed;
  CancellationData? receipt;
  CancellationData? liveContext;
  int contextReads = 0;
  bool? changed;

  @override
  Future<CancellationData> context(int order) async {
    contextReads++;
    return liveContext ?? (throw StateError('offline'));
  }

  String? savedReviewFingerprint;
  String? fingerprint;
  final cashReceipts = <num>[];

  @override
  Future<int> recordCashReceipt(
    int order,
    String command,
    String currency,
    String amount,
    DateTime receivedAt,
    String evidence,
  ) async {
    expect(order, 7848);
    expect(command, isNotEmpty);
    expect(currency, 'CZK');
    expect(amount, '250');
    expect(evidence, 'Receipt 24');
    cashReceipts.add(num.parse(amount));
    return 24;
  }

  int previews = 0;
  Completer<void>? emailGate;
  Completer<void>? fixingGate;
  bool exactFixing = false;
  bool loadPreviousFixing = false;
  bool previousFixing = false;
  bool frozenFixing = false;
  int fixingRequests = 0;
  final previewInputs = <CancellationData>[];
  Exception? fixingFailure;

  @override
  Future<CancellationData> preview(
    int order,
    CancellationData input, {
    String? caseId,
  }) async {
    previews++;
    previewInputs.add(CancellationData.from(input));
    final manualRate = num.tryParse(input['manualFxRate']?.toString() ?? '');
    final waitingForFixing =
        unpublishedFixing &&
        !previousFixing &&
        !exactFixing &&
        manualRate == null;
    final needsAmount =
        requiresReview &&
        !input.containsKey('balance') &&
        !input.containsKey('fee');
    final pendingResult = needsAmount || waitingForFixing;
    final feeInCents = useFallback
        ? (18000 * (manualRate ?? (exactFixing ? 25 : 24.7))).round()
        : 450000;
    final proposal = feeInCents % 100 == 0
        ? feeInCents ~/ 100
        : feeInCents / 100;
    final fee = num.tryParse(input['fee']?.toString() ?? '') ?? proposal;
    final balance =
        num.tryParse(input['balance']?.toString() ?? '') ??
        (fee - paid - cashReceipts.fold<num>(0, (a, b) => a + b) + returned);
    return {
      'fingerprint': 'preview-$previews',
      'fxFrozen': frozenFixing,
      'invoiceReview': invoiceReview,
      'invoiceWaitsForAccounting': invoiceReview && balance > 0,
      'status': waitingForFixing
          ? 'waiting_rate'
          : needsAmount
          ? 'review'
          : 'calculated',
      'full': input['tickets'] == null,
      'ticketIds': input['tickets'] ?? [4, 5],
      'days': 12,
      'basis': 'net',
      'reasons': {'withdrawal': 'bands'},
      'reason': input['reason'],
      'policyVersion': 3,
      if (!requiresReview)
        'band': {'method': 'percent', 'value': 100, 'from': 7, 'to': 14},
      'currency': 'CZK',
      'prices': [
        {'currency': 'CZK', 'gross': 5000, 'net': 4500, 'discount': 500},
      ],
      'fee': pendingResult ? null : proposal,
      'balance': pendingResult ? null : proposal - paid + returned,
      'collectionAmount': pendingResult || balance <= 0 ? null : balance,
      'collectionCurrency': 'CZK',
      if (useFallback)
        'fxConversions': [
          {
            'fromCurrency': 'EUR',
            'fromAmount': 180,
            'toCurrency': 'CZK',
            'toAmount': fee,
          },
        ],
      'collectionAccount': '1234/2010',
      'calculationBasisAmount': 4500,
      'confirmedFee': pendingResult ? null : balance + paid - returned,
      'confirmedBalance': pendingResult ? null : balance,
      'paid': paid,
      'returned': returned,
      'pending': 0,
      'availableRefund': 0,
      'automaticAllocation': true,
      'effectiveDay': '2026-12-15',
      'dueOn': input['refundDueOn'] ?? '2027-01-03',
      'refundDueOnOverride': input['refundDueOn'],
      if (manualRate != null)
        'fx': {
          'mode': 'manual',
          'source': 'manual',
          'rate': manualRate,
          'units': 1,
        }
      else if (useFallback)
        'fx': {
          'mode': waitingForFixing
              ? 'unpublished'
              : exactFixing
              ? 'exact'
              : previousFixing
              ? 'previous'
              : 'fallback',
          'requestedOn': '2026-12-15',
          'fixingOn': exactFixing ? '2026-12-15' : '2026-12-14',
          'ageDays': exactFixing ? 0 : 1,
          'source': 'CNB_API',
          'units': 1,
          'rate': exactFixing ? 25 : 24.7,
        },
    };
  }

  final emailInputs = <CancellationData>[];

  @override
  Future<CancellationData> previewEmail(
    int order,
    CancellationData input,
    String fingerprint, {
    String? caseId,
  }) async {
    emailInputs.add({...input, 'fingerprint': fingerprint});
    await emailGate?.future;
    if (skipEmail) return {'skipped': true};
    return {
      'from': 'organizer@example.invalid',
      'to': 'customer@example.invalid',
      'subject': 'Booking cancellation $fingerprint',
      'html':
          "<p>Active template $fingerprint</p>"
          "${input['refundDueOn'] == null ? '' : "<p>Refund due ${input['refundDueOn']}</p>"}",
      'pendingReference': !requiresReview && input['balance'] != '0',
    };
  }

  @override
  Future<void> checkFixing(String date) async {
    fixingRequests++;
    if (fixingFailure case final error?) throw error;
    final gate = fixingGate;
    if (gate != null) {
      await gate.future;
      exactFixing = true;
    } else if (loadPreviousFixing) {
      previousFixing = true;
    }
  }

  @override
  Future<void> saveReview(
    int order,
    CancellationData input,
    String fingerprint,
  ) async {
    savedReviewFingerprint = fingerprint;
  }

  @override
  Future<CancellationData> confirm(
    int order,
    CancellationData input,
    String fingerprint,
    String command, {
    String? caseId,
  }) async {
    confirmed = input;
    this.fingerprint = fingerprint;
    return {
      ...?receipt,
      if (skipEmail) 'email': {'state': 'skipped', 'reason': 'no_recipient'},
      if (skipEmail) 'payment': {'amount': 4500},
    };
  }
}

class _OnSiteSettlement extends _LocalSettlement {
  @override
  Future<CancellationData> preview(
    int order,
    CancellationData input, {
    String? caseId,
  }) async => {
    ...await super.preview(order, input, caseId: caseId),
    'basis': 'gross',
    'currency': 'EUR',
    'prices': [
      {'currency': 'EUR', 'gross': 94, 'net': 90, 'discount': 4},
    ],
    'onSiteCharges': [
      {'currency': 'EUR', 'amount': 85, 'convertedAmount': 85},
    ],
    'calculationBasisAmount': 179,
    'fee': 179,
    'confirmedFee': 179,
    'balance': 179,
    'confirmedBalance': 179,
    'collectionAmount': 179,
    'collectionCurrency': 'EUR',
  };
}

Finder _settlement(String name) => find.byKey(ValueKey('cancellation-$name'));

Future<void> _confirmSettlement(WidgetTester tester) async {
  await _tap(tester, _settlement('email-review'));
  await _tap(tester, _settlement('confirm'));
}

Future<void> _openSettlement(
  WidgetTester tester,
  _LocalSettlement api, {
  required double width,
  required double scale,
  List<int>? tickets,
  bool canAdjust = true,
  bool simulationOnly = false,
  String? caseId,
}) async {
  tester.view.physicalSize = Size(width, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => api.changed = await CancellationDialog.open(
              context,
              api: api,
              order: 7848,
              capabilities: {
                'canAdjust': canAdjust,
                if (simulationOnly) 'simulationOnly': true,
                'reasons': {'withdrawal': 'bands'},
              },
              ticketIds: tickets,
              caseId: caseId,
              orderLabel: '8P9H6V2R5P',
            ),
            child: const Text('Open cancellation'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, find.text('Open cancellation'));
}

Finder _action(String name) => find.byKey(ValueKey('policy-$name'));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _field(
  WidgetTester tester,
  String label,
  String value, {
  int index = 0,
}) async {
  final finder = find.widgetWithText(TextField, label).at(index);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, value);
  await tester.pumpAndSettle();
}

Future<void> _load(
  WidgetTester tester,
  _LocalPolicies api, {
  int unit = 1,
  int? occasion,
  int? form,
  double width = 960,
  double scale = 1,
  Future<void> Function(CancellationData)? onOpenForm,
}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: MediaQuery(
          data: MediaQueryData.fromView(tester.view)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: CancellationPolicyEditor(
            key: UniqueKey(),
            api: api,
            unit: unit,
            occasion: occasion,
            form: form,
            onOpenForm: onOpenForm,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(OccasionTimeContext.initializeTimeZones);

  _LocalSettlement refundCase({
    int revision = 2,
    bool allowed = true,
    num available = 20,
  }) => _LocalSettlement(paid: 5000)
    ..receipt = {'caseId': 'confirmed', 'revision': 2, 'balance': -500}
    ..liveContext = {
      'unit': 4,
      'cases': [
        {
          'caseId': 'confirmed',
          'revisions': [
            {'revision': 1},
            {'revision': revision},
          ],
          'live': {'canRefund': allowed, 'sourceRefundAmount': available},
        },
      ],
    };

  testWidgets(
    'renaming a policy updates its title without a draft or publication',
    (tester) async {
      final api = _LocalPolicies();
      final version = api.saved[1]!['version'];
      final originalRules = Map.of(api.saved[1]!['rules'] as Map);
      await _load(tester, api);

      await _tap(tester, _action('renamePolicy'));
      await _field(tester, 'Policy name', 'Winter pilgrimage');
      await _tap(tester, find.widgetWithText(TextButton, CommonStrings.save));

      expect(find.text('Winter pilgrimage'), findsOneWidget);
      expect(api.saved[1]!['rules'], originalRules);
      expect(api.saved[1]!['version'], version);
      expect(api.saved[1]!['draftRules'], isNull);
      expect(api.publications, isEmpty);
    },
  );

  testWidgets(
    'contract evidence selects a recorded document and requires a price',
    (tester) async {
      final api = _LocalPolicies();
      final version = {
        'name': 'Winter trip',
        'version': 3,
        'effectiveAt': '2026-09-01T10:00:00Z',
      };
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CancellationContractEditor(
              api: api,
              order: 123,
              data: {
                'startsAt': '2026-12-29T10:00:00Z',
                'contractVersion': 0,
                'contractTickets': [
                  {'id': 42, 'label': 'Ticket 42'},
                ],
                'contractDocuments': [
                  {...version, 'source': 'terms', 'reference': 'Edition 2026'},
                  {...version, 'source': 'backfill', 'reference': 'Contract A'},
                ],
              },
            ),
          ),
        ),
      );
      final save = find.widgetWithText(FilledButton, 'Save evidence');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await _tap(tester, find.text('Contract document'));
      await _tap(tester, find.text('Evidence for assigned terms'));
      expect(find.text('Winter trip · v3'), findsOneWidget);
      expect(find.text('Contract A'), findsOneWidget);
      await _tap(tester, save);
      expect(api.appliedDocument, isNull);
      await _field(tester, 'Price before discounts', '1000');
      await _tap(tester, save);
      expect(api.appliedDocument, 'backfill');
    },
  );

  testWidgets('a confirmed refund opens payment preparation separately', (
    tester,
  ) async {
    final api = refundCase();
    await _openSettlement(tester, api, width: 900, scale: 1);
    expect(api.contextReads, 0);
    await _confirmSettlement(tester);
    expect(api.contextReads, 1);
    expect(find.text('PaymentOperations.refund'), findsNothing);
    await tester.tap(find.text('Refund now'));
    await tester.pumpAndSettle();
    expect(find.text('PaymentOperations.refund'), findsOneWidget);
    expect(api.changed, isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(api.changed, isTrue);

    final deferred = refundCase();
    await _openSettlement(tester, deferred, width: 900, scale: 1);
    await _confirmSettlement(tester);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.text('PaymentOperations.refund'), findsNothing);
    expect(deferred.changed, isTrue);
  });

  testWidgets('stale, unavailable or unauthorized refunds stay closed', (
    tester,
  ) async {
    for (final api in [
      refundCase(revision: 3),
      refundCase(allowed: false),
      refundCase(available: 0),
      refundCase()..receipt!['caseId'] = 'another',
    ]) {
      await _openSettlement(tester, api, width: 900, scale: 1);
      await _confirmSettlement(tester);
      expect(api.contextReads, 1);
      expect(api.changed, isTrue);
    }
  });

  testWidgets('a refund lookup error preserves the committed cancellation', (
    tester,
  ) async {
    final api = refundCase()..liveContext = null;
    await _openSettlement(tester, api, width: 900, scale: 1);
    await _confirmSettlement(tester);
    expect(api.changed, isTrue);
    expect(find.textContaining('Cancellation saved.'), findsOneWidget);
  });

  testWidgets(
    'cancellation shows the applied band and signed net refund without overriding the preview',
    (tester) async {
      final api = _LocalSettlement(paid: 5000.75, returned: 150.25);
      await _openSettlement(tester, api, width: 900, scale: 1);
      expect(
        tester.widget<Text>(_settlement('formula')).data,
        '100% × 4500 CZK',
      );
      expect(find.text('Already refunded'), findsOneWidget);
      await _tap(tester, _settlement('policy-link'));
      expect(find.text('7 - 14'), findsOneWidget);
      expect(find.text('100% of the discounted price'), findsOneWidget);
      await _tap(tester, find.widgetWithText(TextButton, 'Close'));
      await _tap(tester, find.text('Adjust settlement'));
      String amount() =>
          tester.widget<TextFormField>(_settlement('amount')).controller!.text;
      expect(amount(), '-350.5');
      expect(_settlement('reset'), findsNothing);
      await _tap(tester, _settlement('mode'));
      await _tap(tester, find.text('Cancellation fee').last);
      expect(num.parse(amount()), 4500);
      expect(_settlement('check'), findsNothing);
      expect(api.previews, 1);
      await _confirmSettlement(tester);
      expect(api.confirmed?.containsKey('balance'), isFalse);
      expect(api.confirmed?.containsKey('fee'), isFalse);
      expect(api.fingerprint, 'preview-1');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancellation shows the price and on-site fee basis together', (
    tester,
  ) async {
    await _openSettlement(tester, _OnSiteSettlement(), width: 900, scale: 1);
    Finder inBreakdown(String value) => find.descendant(
      of: _settlement('breakdown'),
      matching: find.text(value),
    );

    expect(inBreakdown('Price before discounts'), findsOneWidget);
    expect(inBreakdown('94 EUR'), findsOneWidget);
    expect(inBreakdown('On-site amount in the fee basis'), findsOneWidget);
    expect(inBreakdown('85 EUR'), findsOneWidget);
    expect(inBreakdown('Percentage basis'), findsOneWidget);
    expect(inBreakdown('100% × 179 EUR'), findsOneWidget);
    expect(inBreakdown('90 EUR'), findsNothing);
  });

  testWidgets(
    'inline cancellation uses only the last signed amount and email at large text',
    (tester) async {
      final api = _LocalSettlement(paid: 5000);
      await _openSettlement(tester, api, width: 320, scale: 1.7);
      await _tap(tester, _settlement('edit-balance'));
      final field = _settlement('inline-balance');
      expect(
        find.descendant(of: _settlement('result'), matching: field),
        findsOneWidget,
      );
      final controller = tester.widget<TextFormField>(field).controller!;
      expect(controller.text, '-500');
      expect(controller.selection.textInside(controller.text), '-500');
      await tester.enterText(field, '-1,234');
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Enter a valid number.'), findsOneWidget);
      expect(_settlement('email-review'), findsNothing);
      expect(api.previews, 1);
      await tester.enterText(field, '-2');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.enterText(field, '-245,75');
      await tester.pump(const Duration(milliseconds: 450));
      expect(api.previews, 2);
      expect(api.previewInputs.last['balance'], '-245.75');
      expect(api.emailInputs, isEmpty);
      await tester.enterText(field, '0');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();
      expect(find.text('Settled'), findsWidgets);
      expect(api.emailInputs, isEmpty);
      final gate = api.emailGate = Completer<void>();
      await tester.ensureVisible(_settlement('email-review'));
      await tester.tap(_settlement('email-review'));
      await tester.pump();
      expect(api.emailInputs.single['balance'], '0');
      expect(_settlement('confirm'), findsNothing);
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EmailReceivedMessage>(find.byType(EmailReceivedMessage))
            .subject,
        'Booking cancellation preview-3',
      );
      await _tap(tester, _settlement('confirm'));
      expect(api.confirmed?['balance'], '0');
      expect(api.confirmed?.containsKey('fee'), isFalse);
      expect(api.fingerprint, 'preview-3');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('invoice handling is visible only when the customer owes money', (
    tester,
  ) async {
    final api = _LocalSettlement(invoiceReview: true, paid: 1000);
    await _openSettlement(tester, api, width: 360, scale: 1.5);
    expect(find.text('Balance due after document review'), findsWidgets);
    expect(
      find.textContaining('A payment is already recorded.'),
      findsOneWidget,
    );

    await _tap(tester, _settlement('email-review'));
    expect(find.text('Confirm and send email'), findsNothing);
    expect(find.text('Cancel order'), findsOneWidget);
    await _tap(tester, find.text('Back'));

    await _tap(tester, _settlement('edit-balance'));
    await _tap(tester, _settlement('flip-balance'));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(find.text('Refund to customer'), findsWidgets);
    expect(find.textContaining('A payment is already recorded.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inline cancellation reverses rounding and changes direction', (
    tester,
  ) async {
    final api = _LocalSettlement(paid: 0.05);
    await _openSettlement(tester, api, width: 360, scale: 1.5);
    await _tap(tester, _settlement('edit-balance'));
    final round = _settlement('round-balance');
    final flip = _settlement('flip-balance');

    await _tap(tester, flip);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(api.previewInputs.last['balance'], '-4499.95');
    await _tap(tester, round);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(api.previewInputs.last['balance'], '-4500');
    expect(tester.widget<FilterChip>(round).selected, isTrue);
    await _tap(tester, round);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(api.previewInputs.last['balance'], '-4499.95');
    await _confirmSettlement(tester);
    expect(api.confirmed?['balance'], '-4499.95');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'inline cancellation restores the policy and keeps a fee until editing',
    (tester) async {
      final api = _LocalSettlement(paid: 5000);
      await _openSettlement(tester, api, width: 900, scale: 1);
      await _tap(tester, find.text('Adjust settlement'));
      await _tap(tester, _settlement('mode'));
      await _tap(tester, find.text('Cancellation fee').last);
      await tester.enterText(_settlement('amount'), '4000');
      await tester.pumpAndSettle();
      await _tap(tester, _settlement('check'));
      await _tap(tester, _settlement('edit-balance'));
      final field = _settlement('inline-balance');
      expect(tester.widget<TextFormField>(field).controller!.text, '-1000');
      await _tap(tester, _settlement('balance-done'));
      expect(
        tester.widget<TextFormField>(_settlement('amount')).controller!.text,
        '4000',
      );
      await _tap(tester, _settlement('edit-balance'));
      await tester.enterText(field, '-410,25');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(api.previewInputs.last['balance'], '-410.25');
      expect(api.previewInputs.last.containsKey('fee'), isFalse);
      await _tap(tester, _settlement('reset'));
      expect(field, findsNothing);
      expect(api.previews, 4);
      await _confirmSettlement(tester);
      expect(api.confirmed?.containsKey('balance'), isFalse);
      expect(api.confirmed?.containsKey('fee'), isFalse);
      expect(api.fingerprint, 'preview-4');
    },
  );

  testWidgets(
    'cash outside the order is recorded only from adjustments and refreshes the preview',
    (tester) async {
      final api = _LocalSettlement();
      await _openSettlement(tester, api, width: 900, scale: 1);
      const action = 'Cash outside the order records';
      expect(find.text(action), findsNothing);
      await _tap(tester, find.text('Adjust settlement'));
      expect(find.textContaining('counted twice'), findsNothing);
      await _tap(tester, find.text(action));
      expect(find.textContaining('counted twice'), findsOneWidget);
      await _field(tester, 'Cash amount received', '250');
      await _field(tester, 'Evidence reference', 'Receipt 24');
      await _tap(tester, find.text('Save evidence'));
      expect(api.cashReceipts, [250]);
      expect(
        tester.widget<TextFormField>(_settlement('amount')).controller!.text,
        '4250',
      );
      expect(api.previews, 2);
      expect(find.textContaining('counted twice'), findsNothing);
      await _confirmSettlement(tester);
      expect(api.fingerprint, 'preview-2');
    },
  );

  testWidgets('read-only cancellation has no inline amount action', (
    tester,
  ) async {
    await _openSettlement(
      tester,
      _LocalSettlement(),
      width: 360,
      scale: 1,
      canAdjust: false,
    );
    expect(_settlement('edit-balance'), findsNothing);
    expect(_settlement('adjust'), findsNothing);
    expect(find.text('Cash outside the order records'), findsNothing);
    expect(_settlement('email-review'), findsOneWidget);
  });

  testWidgets(
    'cancellation resets a manual refund to the signed policy balance',
    (tester) async {
      final api = _LocalSettlement(paid: 5000);
      await _openSettlement(tester, api, width: 900, scale: 1);
      await _tap(tester, find.text('Adjust settlement'));
      final amount = _settlement('amount');
      await tester.ensureVisible(amount);
      await tester.enterText(amount, '-245,75');
      await tester.pumpAndSettle();
      await _tap(tester, _settlement('check'));
      expect(find.text('-245.75 CZK'), findsOneWidget);
      await _tap(tester, _settlement('reset'));
      expect(tester.widget<TextFormField>(amount).controller!.text, '-500');
      expect(_settlement('reset'), findsNothing);
      await _confirmSettlement(tester);
      expect(api.confirmed?.containsKey('balance'), isFalse);
      expect(api.fingerprint, 'preview-3');
    },
  );

  testWidgets(
    'cancellation requires a fresh preview after editing at large text',
    (tester) async {
      final api = _LocalSettlement();
      await _openSettlement(tester, api, width: 320, scale: 1.7, tickets: [4]);
      final result = _settlement('result');
      expect(result, findsOneWidget);
      final appliedRule = tester.widget<Text>(_settlement('rule')).data!;
      expect(appliedRule, contains('12 days before start'));
      expect(appliedRule, contains('100% of the discounted price'));
      expect(
        find.descendant(of: result, matching: find.text('4500 CZK')),
        findsWidgets,
      );

      expect(_settlement('breakdown'), findsOneWidget);
      expect(find.byType(EmailReceivedMessage), findsNothing);
      await _tap(tester, _settlement('email-review'));
      final email = tester.widget<EmailReceivedMessage>(
        find.byType(EmailReceivedMessage),
      );
      expect(email.subject, 'Booking cancellation preview-1');
      expect(email.senderAddress, 'organizer@example.invalid');
      expect(email.recipientLabel, 'customer@example.invalid');
      expect(
        tester.widget<EmailPreviewHtml>(find.byType(EmailPreviewHtml)).html,
        '<p>Active template preview-1</p>',
      );
      expect(api.emailInputs.single['tickets'], [4]);
      expect(find.text('Customer email preview').hitTestable(), findsOneWidget);
      expect(api.confirmed, isNull);
      await _tap(tester, find.widgetWithText(TextButton, 'Back'));
      expect(find.byType(EmailReceivedMessage), findsNothing);
      await _tap(tester, find.text('Adjust settlement'));
      final amount = _settlement('amount');
      expect(
        num.parse(tester.widget<TextFormField>(amount).controller!.text),
        4500,
      );
      await tester.ensureVisible(amount);
      await tester.enterText(amount, '1,234');
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Adjust settlement'));
      await _tap(tester, _settlement('check'));
      expect(find.text('Enter a valid number.'), findsOneWidget);
      expect(_settlement('email-review'), findsNothing);
      await tester.ensureVisible(amount);
      await tester.enterText(amount, '0');
      await tester.pumpAndSettle();
      expect(find.byType(EmailReceivedMessage), findsNothing);
      expect(_settlement('email-review'), findsNothing);
      expect(
        find.descendant(of: result, matching: find.text('4500 CZK')),
        findsNothing,
      );

      await _tap(tester, _settlement('check'));
      expect(
        find.descendant(of: result, matching: find.text('Settled')),
        findsOneWidget,
      );
      expect(api.previewInputs.last['balance'], '0');
      await _tap(tester, _settlement('email-review'));
      expect(
        tester
            .widget<EmailReceivedMessage>(find.byType(EmailReceivedMessage))
            .subject,
        'Booking cancellation preview-2',
      );
      await _tap(tester, _settlement('confirm'));
      expect(api.confirmed?['tickets'], [4]);
      expect(api.confirmed?['balance'], '0');
      expect(api.confirmed?.containsKey('fee'), isFalse);
      expect(api.confirmed?.containsKey('note'), isFalse);
      expect(api.fingerprint, 'preview-2');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancellation requires accepting the displayed fallback exchange rate',
    (tester) async {
      final api = _LocalSettlement(useFallback: true, skipEmail: true);
      await _openSettlement(tester, api, width: 1000, scale: 1);
      final review = _settlement('email-review');
      expect(find.byType(EmailReceivedMessage), findsNothing);
      expect(tester.widget<FilledButton>(review).onPressed, isNull);
      expect(find.textContaining('12/14/2026'), findsWidgets);
      await _tap(tester, find.byType(CheckboxListTile));
      await _tap(tester, review);
      expect(find.textContaining('No email will be sent'), findsOneWidget);
      await _tap(tester, _settlement('confirm'));
      expect(api.confirmed?['acceptFallback'], true);
      expect(find.textContaining('Share the payment details'), findsOneWidget);
      expect(api.fingerprint, 'preview-2');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancellation without policy uses the shared review for orders and items',
    (tester) async {
      bool? confirmed;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  for (final full in [true, false])
                    TextButton(
                      onPressed: () async => confirmed =
                          await CancellationDialog.reviewWithoutPolicy(
                            context,
                            fullOrder: full,
                            items: const [Text('8P9H6V2R5P')],
                          ),
                      child: Text(full ? 'Open order' : 'Open item'),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      final review = _settlement('without-policy');
      await _tap(tester, find.text('Open order'));
      expect(review, findsOneWidget);
      expect(find.textContaining('policy'), findsNothing);
      expect(
        find.text('You can handle any refund in Payments.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('A cancellation notice is sent'),
        findsOneWidget,
      );
      expect(find.text('Cancel the entire order'), findsOneWidget);
      expect(find.text('8P9H6V2R5P'), findsOneWidget);
      expect(_settlement('breakdown'), findsNothing);
      expect(confirmed, isNull);
      await _tap(tester, find.widgetWithText(TextButton, 'Cancel'));
      expect(confirmed, isFalse);
      await _tap(tester, find.text('Open item'));
      expect(review, findsOneWidget);
      expect(find.text('Partial cancellation'), findsOneWidget);
      expect(find.textContaining('policy'), findsNothing);
      expect(
        find.text('You can handle any refund in Payments.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('A cancellation notice is sent'),
        findsNothing,
      );
      await _tap(
        tester,
        find.widgetWithText(FilledButton, 'Cancel selected places'),
      );
      expect(confirmed, isTrue);
    },
  );

  testWidgets('Unpublished fixing shows the formula before conversion', (
    tester,
  ) async {
    final api = _LocalSettlement(useFallback: true, unpublishedFixing: true);
    await _openSettlement(tester, api, width: 360, scale: 1.5);
    expect(
      find.text('The CNB fixing is awaiting publication.'),
      findsOneWidget,
    );
    expect(find.text('Pending calculation'), findsNothing);
    expect(_settlement('edit-balance'), findsNothing);
    final formula = _settlement('formula');
    final conversion = _settlement('fx');
    expect(
      tester.getTopLeft(formula).dy,
      lessThan(tester.getTopLeft(conversion).dy),
    );
    expect(find.text('Cancel without settlement'), findsOneWidget);
    final gate = api.fixingGate = Completer<void>();
    final recheck = _settlement('fx-recheck');
    await tester.ensureVisible(recheck);
    await tester.tap(recheck);
    await tester.pump();
    gate.completeError(const FunctionException(status: 503));
    await tester.pumpAndSettle();
    expect(
      find.text('The CNB fixing is awaiting publication.'),
      findsOneWidget,
    );
    expect(find.textContaining('Try again later.'), findsOneWidget);
    expect(find.textContaining('Could not verify the fixing.'), findsNothing);
    expect(formula, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Previous CNB fixing is applied automatically until publication',
    (tester) async {
      final api = _LocalSettlement(useFallback: true, unpublishedFixing: true)
        ..loadPreviousFixing = true;
      await _openSettlement(tester, api, width: 900, scale: 1, tickets: [4]);
      expect(
        find.textContaining('Until today’s fixing is published'),
        findsOneWidget,
      );
      expect(find.text('180 EUR × 24.7 = 4446 CZK'), findsOneWidget);
      expect(find.text('Save cancellation draft'), findsNothing);
      expect(find.text('Cancel without settlement'), findsNothing);
      expect(find.byType(CheckboxListTile), findsNothing);
      expect(
        tester.widget<FilledButton>(_settlement('email-review')).onPressed,
        isNotNull,
      );
      final recheck = _settlement('fx-recheck');
      await tester.ensureVisible(recheck);
      final gate = api.fixingGate = Completer<void>();
      await tester.tap(recheck);
      await tester.pump();
      expect(find.text('180 EUR × 24.7 = 4446 CZK'), findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('180 EUR × 25 = 4500 CZK'), findsOneWidget);
      expect(
        find.textContaining('Until today’s fixing is published'),
        findsNothing,
      );
      expect(
        find.textContaining('The CNB fixing is verified.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('CNB transport failure keeps the last calculated preview', (
    tester,
  ) async {
    final api = _LocalSettlement(useFallback: true)
      ..previousFixing = true
      ..fixingFailure = TimeoutException('Test lookup timeout');
    await _openSettlement(tester, api, width: 900, scale: 1);
    expect(api.fixingRequests, 0);
    expect(_settlement('formula'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_settlement('email-review')).onPressed,
      isNotNull,
    );
    expect(api.previews, 1);
    expect(api.emailInputs, isEmpty);
  });

  testWidgets('A confirmed settlement shows its saved CNB fixing', (
    tester,
  ) async {
    final api = _LocalSettlement(useFallback: true)
      ..previousFixing = true
      ..frozenFixing = true;
    await _openSettlement(
      tester,
      api,
      width: 900,
      scale: 1,
      caseId: 'confirmed',
    );
    expect(api.fixingRequests, 0);
    expect(
      find.textContaining('fixing saved when the settlement was confirmed'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Until today’s fixing is published'),
      findsNothing,
    );
    expect(_settlement('fx-recheck'), findsNothing);
  });

  testWidgets('CNB recheck keeps a partial cancellation preview visible', (
    tester,
  ) async {
    final api = _LocalSettlement(useFallback: true);
    await _openSettlement(tester, api, width: 900, scale: 1, tickets: [4]);
    expect(find.text('Partial cancellation'), findsOneWidget);
    expect(
      find.text('The other places on this order remain valid.'),
      findsOneWidget,
    );
    final formula = _settlement('fx-base-0');
    final before = tester.widget<Text>(formula).data;
    final recheck = _settlement('fx-recheck');
    await tester.ensureVisible(recheck);
    await tester.pumpAndSettle();
    final offset = tester.getTopLeft(formula);
    final gate = api.fixingGate = Completer<void>();
    await tester.tap(recheck);
    await tester.pump();
    expect(tester.widget<Text>(formula).data, before);
    expect(tester.getTopLeft(formula), offset);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('Checking the CNB fixing…'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_settlement('email-review')).onPressed,
      isNull,
    );
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(formula).data, '180 EUR × 25 = 4500 CZK');
    expect(api.previews, 3);
    expect(api.emailInputs, isEmpty);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(
      tester.widget<FilledButton>(_settlement('email-review')).onPressed,
      isNotNull,
    );
  });

  testWidgets(
    'manual cancellation exchange rate requires a new preview and updates the payment formula',
    (tester) async {
      final api = _LocalSettlement(useFallback: true);
      await _openSettlement(tester, api, width: 360, scale: 1.5);
      final formula = _settlement('fx-base-0');
      final original = tester.widget<Text>(formula).data;
      expect(find.text('Fallback CNB rate'), findsOneWidget);
      expect(find.text('CNB_API'), findsNothing);
      await _tap(tester, _settlement('fx-edit'));
      final input = _settlement('fx-rate');
      expect(tester.widget<TextFormField>(input).controller!.text, '24.7');
      await tester.ensureVisible(input);
      await tester.enterText(input, '20,0');
      expect(tester.widget<Text>(formula).data, original);
      expect(api.previews, 2);
      await _tap(tester, _settlement('fx-discard'));
      expect(tester.widget<Text>(formula).data, original);
      expect(api.previews, 2);

      await _tap(tester, _settlement('fx-edit'));
      await tester.enterText(input, '20,0');
      await _tap(tester, _settlement('fx-apply'));
      expect(input, findsNothing);
      expect(tester.widget<Text>(formula).data, '180 EUR × 20.0 = 3600 CZK');
      expect(api.previewInputs.last['manualFxRate'], '20.0');
      expect(api.emailInputs, isEmpty);
      expect(find.byType(CheckboxListTile), findsNothing);
      await _confirmSettlement(tester);
      expect(api.emailInputs.single['fingerprint'], 'preview-3');
      expect(api.confirmed?['manualFxRate'], '20.0');
      expect(api.confirmed?.containsKey('balance'), isFalse);
      expect(api.confirmed?.containsKey('fee'), isFalse);
      expect(api.confirmed?.containsKey('acceptFallback'), isFalse);
      expect(api.fingerprint, 'preview-3');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'refund date is editable and confirmation uses the email preview date',
    (tester) async {
      final api = _LocalSettlement(paid: 5000);
      await _openSettlement(tester, api, width: 900, scale: 1);
      await _tap(tester, _settlement('refund-date'));
      await _tap(tester, find.text('8'));
      await _tap(tester, find.widgetWithText(TextButton, 'OK'));
      expect(api.previewInputs.last['refundDueOn'], '2027-01-08');
      await _tap(tester, _settlement('refund-date-reset'));
      expect(api.previewInputs.last.containsKey('refundDueOn'), isTrue);
      expect(api.previewInputs.last['refundDueOn'], isNull);
      await _tap(tester, _settlement('refund-date'));
      await _tap(tester, find.text('9'));
      await _tap(tester, find.widgetWithText(TextButton, 'OK'));
      await _tap(tester, _settlement('email-review'));
      expect(
        tester
            .widget<EmailReceivedMessage>(find.byType(EmailReceivedMessage))
            .html,
        contains('Refund due 2027-01-09'),
      );
      expect(api.confirmed, isNull);
      await _tap(tester, _settlement('confirm'));
      expect(api.confirmed?['refundDueOn'], '2027-01-09');
      expect(api.fingerprint, api.emailInputs.last['fingerprint']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancellation review can be saved without cancelling the order', (
    tester,
  ) async {
    final api = _LocalSettlement(requiresReview: true);
    await _openSettlement(tester, api, width: 900, scale: 1, tickets: [4]);
    expect(_settlement('rule'), findsOneWidget);
    expect(find.text('Cancel without settlement'), findsOneWidget);
    expect(
      find.textContaining('Payments → Open cancellation draft'),
      findsNothing,
    );
    expect(find.text('Enter amount'), findsOneWidget);
    await _tap(tester, _settlement('email-review'));
    expect(
      find.textContaining('cancels only the selected places'),
      findsOneWidget,
    );
    expect(find.textContaining('Payments → Finish settlement'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, 'Back'));
    await _tap(tester, find.text('Save cancellation draft'));
    expect(api.savedReviewFingerprint, 'preview-1');
    expect(api.confirmed, isNull);
  });

  testWidgets(
    'order cancellation resumes a matching draft and settles before confirmation',
    (tester) async {
      final api = _LocalSettlement(requiresReview: true)
        ..liveContext = {
          'configured': true,
          'canCancel': true,
          'canAdjust': true,
          'reasons': {'withdrawal': 'bands'},
          'reviewDraft': {
            'effectiveAt': '2026-12-15T10:00:00.000Z',
            'reason': 'withdrawal',
            'note': 'Reviewed with customer',
            'tickets': [4],
          },
        };
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => CancellationDialog.reviewOrder(
                  context,
                  api: api,
                  order: 7848,
                  ticketIds: [4],
                  items: const [],
                  canContinue: () => true,
                  cancelWithoutPolicy: () async =>
                      fail('Unexpected cancellation'),
                ),
                child: const Text('Cancel order'),
              ),
            ),
          ),
        ),
      );
      await _tap(tester, find.text('Cancel order'));
      expect(api.previews, 0);
      await _tap(tester, find.text('Open cancellation draft'));
      expect(api.previewInputs.single['note'], 'Reviewed with customer');
      await _tap(tester, _settlement('settle'));
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.enterText(_settlement('amount'), '150');
      await tester.pumpAndSettle();
      await _tap(tester, _settlement('check'));
      expect(api.confirmed, isNull);
      expect(api.savedReviewFingerprint, isNull);
      await _confirmSettlement(tester);
      expect(api.confirmed?['balance'], '150');
      expect(api.confirmed?['tickets'], [4]);
      expect(api.confirmed, isNot(contains('defer')));
      expect(api.fingerprint, 'preview-2');
    },
  );

  testWidgets(
    'model-only cancellation proceeds to email without an amount override',
    (tester) async {
      final api = _LocalSettlement(requiresReview: true, paid: 0);
      await _openSettlement(
        tester,
        api,
        width: 900,
        scale: 1,
        simulationOnly: true,
      );
      expect(find.text('Simulation only'), findsOneWidget);
      expect(_settlement('settle'), findsNothing);
      expect(_settlement('adjust'), findsNothing);
      await _tap(tester, find.text('Continue to email'));
      expect(find.textContaining('handled separately'), findsWidgets);
      expect(find.textContaining('Finish settlement'), findsNothing);
      expect(api.confirmed, isNull);
      await _tap(tester, _settlement('confirm'));
      expect(api.confirmed?['defer'], isTrue);
      expect(api.confirmed, isNot(contains('fee')));
      expect(api.confirmed, isNot(contains('balance')));
    },
  );

  testWidgets('manual settlement stays unavailable without adjustment rights', (
    tester,
  ) async {
    final api = _LocalSettlement(requiresReview: true);
    await _openSettlement(tester, api, width: 900, scale: 1, canAdjust: false);
    expect(_settlement('settle'), findsNothing);
    expect(_settlement('amount'), findsNothing);
    expect(find.text('Save cancellation draft'), findsOneWidget);
  });

  testWidgets('form policy can opt out of the visible event default', (
    tester,
  ) async {
    final api = _FormPolicies();
    await _load(tester, api, occasion: 12, form: 521, width: 360);
    expect(_action('context-current'), findsOneWidget);
    expect(find.textContaining('Silvestrovská pouť'), findsWidgets);
    expect(
      find.textContaining('Settings → Advanced Settings → Cancellation policy'),
      findsOneWidget,
    );
    expect(_action('mode-inherit'), findsOneWidget);
    expect(_action('mode-own'), findsOneWidget);
    await _tap(tester, _action('mode-disabled'));
    await _tap(tester, _action('reviewPublish'));
    await _tap(tester, _action('publish'));
    final published = api.publications[1]!;
    expect(published['profileId'], api.saved[1]!['profile']);
    expect(published['occasionId'], 12);
    expect(published['formIds'], [521]);
    expect(published['scope'], 'disabled');
    expect(tester.takeException(), isNull);
  });

  testWidgets('form policy can inherit directly from its organizer', (
    tester,
  ) async {
    final api = _FormPolicies();
    api.saved[1]!['organizer'] = null;
    api.saved[1]!['organizerRules'] = null;
    await _load(tester, api, occasion: 12, form: 521, width: 360);
    expect(_action('mode-inherit'), findsOneWidget);
    final missingDefault = find.text(
      'The organization has not set a default cancellation policy.',
    );
    expect(missingDefault, findsOneWidget);
    await _tap(tester, _action('mode-inheritOrganizer'));
    await _tap(tester, _action('reviewPublish'));
    await _tap(tester, _action('publish'));
    final published = api.publications[1]!;
    expect(published['scope'], 'inherit');
    expect(published['inheritFrom'], 'unit');
    expect(published['occasionId'], 12);
    expect(published['formIds'], [521]);
    expect(missingDefault, findsNWidgets(2));
    expect(find.text('For new orders'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('missing organizer default links to its editor and refreshes', (
    tester,
  ) async {
    final api = _FormPolicies();
    final data = api.saved[1]!;
    final organizer = data['organizer'];
    data['organizer'] = null;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CancellationPolicyDialog(
            unit: 1,
            occasion: 12,
            form: 521,
            api: api,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _tap(tester, _action('openOrganizerSettings'));
    final organizerDialog = find.byWidgetPredicate(
      (widget) =>
          widget is CancellationPolicyDialog &&
          widget.unit == 1 &&
          widget.occasion == null,
    );
    expect(organizerDialog, findsOneWidget);

    data['organizer'] = organizer;
    await _tap(
      tester,
      find.descendant(of: organizerDialog, matching: find.byIcon(Icons.close)),
    );

    expect(_action('openOrganizerSettings'), findsNothing);
    expect(find.textContaining('Podmínky pořadatele'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('inclusive bands reject shared days and two open ends but preserve finite limits', () {
    final draft = PolicyDraft(travelPolicy()['rules']);
    final [early, far, near, late] = draft.bands;
    expect(draft.gaps, isEmpty);
    expect(early.overlap(far), isNull);
    expect(far.overlap(near), isNull);
    expect(near.overlap(late), isNull);
    far.from = '30';
    expect(far.overlap(near), 30);
    expect(near.overlap(far), 30);
    far.from = '32';
    expect((draft.gaps.single.lower, draft.gaps.single.upper), (31, 31));
    far.to = null;
    expect(early.overlap(far), 61);
    far.to = '';
    expect(far.validBounds, isFalse);
    for (final limit in [9999, 99999]) {
      early.to = limit.toString();
      expect(early.toJson('CZK')['to'], limit);
    }

    final scope = PolicyDraft(travelPolicy()['rules']);
    scope.setScope('disabledForms');
    scope.formIds.clear();
    expect(scope.limited, isTrue);
    scope.formIds.add(9192);
    scope.setScope('unit');
    expect(scope.toJson(newPolicyProfile)['formIds'], isEmpty);
  });

  testWidgets(
    'earlier booking dialog fits desktop content and restores the editor',
    (tester) async {
      final api = _LocalPolicies();
      final data = api.saved[1]!;
      final rules = data['effectiveRules'] as CancellationData;
      rules['scope'] = 'occasion';
      rules['occasionId'] = 12;
      rules['formIds'] = <int>[];
      data['forms'] = [];
      tester.view.physicalSize = const Size(1440, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CancellationPolicyDialog(unit: 1, api: api)),
        ),
      );
      await tester.pumpAndSettle();
      final editor = find.byType(CancellationPolicyEditor);
      final original = tester.getSize(editor);
      expect(original.width, 960);
      await _tap(tester, _action('backfill'));
      expect(find.text('Event · #12'), findsOneWidget);
      expect(find.text('Assign terms to earlier bookings'), findsOneWidget);
      expect(tester.getSize(editor).width, 660);
      expect(tester.getSize(editor).height, lessThan(original.height));
      await _tap(tester, _action('back'));
      expect(tester.getSize(editor), original);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('earlier bookings require evidence and a current preview', (
    tester,
  ) async {
    final api = _LocalPolicies()..staleBackfill = true;
    await _load(tester, api);
    await _tap(tester, _action('backfill'));
    final apply = _action('backfillApply');
    expect(apply, findsNothing);
    expect(
      find.text('Form · Silvestrovská pouť · Silvestrovská pouť do Medjugorje'),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(_action('backfillPreview')).onPressed,
      isNull,
    );
    await _tap(tester, _action('backfillFrom'));
    await _tap(tester, find.text('OK'));
    api.previewGate = Completer<void>();
    await tester.tap(_action('backfillPreview'));
    await tester.pump();
    expect(find.text('Loading preview…'), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(_action('backfillFrom')).onPressed,
      isNull,
    );
    expect(apply, findsNothing);
    api.previewGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Bookings to update'), findsOneWidget);
    expect(find.textContaining('until the preview'), findsOneWidget);
    expect(_action('backfillPreview'), findsNothing);
    expect(find.text('Of these, requiring manual review'), findsOneWidget);
    expect(find.text('Skipped bookings'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tester.enterText(_action('backfillEvidence'), '  ');
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tester.enterText(_action('backfillEvidence'), '  Clause 5  ');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    expect(api.applied, 0);
    await tester.pumpAndSettle();
    await _tap(tester, apply);
    expect(api.applied, 0);
    expect(apply, findsNothing);
    expect(find.textContaining('The bookings have changed'), findsOneWidget);
    api.staleBackfill = false;
    await _tap(tester, _action('backfillPreview'));
    await _tap(tester, apply);
    expect(api.applied, 1);
    expect(find.text('Bookings updated'), findsOneWidget);
    expect(apply, findsNothing);
  });

  testWidgets(
    'empty earlier booking preview stays editable at 320px with large text',
    (tester) async {
      final api = _LocalPolicies()..emptyBackfill = true;
      await _load(tester, api, width: 320, scale: 1.65);
      await _tap(tester, _action('backfill'));
      await _tap(tester, _action('backfillFrom'));
      await _tap(tester, find.text('OK'));
      await _tap(tester, _action('backfillPreview'));
      expect(find.textContaining('No bookings qualify'), findsOneWidget);
      expect(_action('backfillApply'), findsNothing);
      expect(_action('backfillEvidence'), findsNothing);
      expect(
        tester.widget<OutlinedButton>(_action('backfillFrom')).onPressed,
        isNotNull,
      );
      api.emptyBackfill = false;
      await _tap(tester, _action('backfillPreview'));
      await tester.enterText(_action('backfillEvidence'), 'Clause 5');
      await tester.pumpAndSettle();
      await _tap(tester, _action('backfillApply'));
      expect(find.text('Terms assigned'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'effective, scheduled and draft policies stay distinct at 320px with large text',
    (tester) async {
      final api = _LocalPolicies();
      final data = api.saved[1]!;
      final rules = data['rules'] as CancellationData;
      final future = {
        ...rules,
        'name': 'Future season',
        'terms': 'Future terms',
      };
      data.addAll({
        'version': 2,
        'profileVersion': 2,
        'rules': future,
        'effectiveAt': '2040-01-01T00:00:00Z',
        'scheduled': [
          {
            'version': 2,
            'rules': future,
            'effectiveAt': '2040-01-01T00:00:00Z',
          },
        ],
        'draftVersion': 3,
        'draftRules': {
          ...rules,
          'name': 'Draft season',
          'terms': 'Draft terms',
        },
        'draftEffectiveAt': '2040-02-01T00:00:00Z',
      });
      await _load(tester, api, width: 320, scale: 1.4);
      expect(find.textContaining('Silvestrovská pravidla'), findsWidgets);
      expect(find.textContaining('Draft season'), findsNothing);
      expect(find.byType(TextFormField), findsNothing);
      for (final text in [
        'Simulation only',
        '61 days or more',
        '31-60 days',
        '15-30 days',
        '20 %',
        '50 %',
        '100 %',
      ]) {
        expect(find.textContaining(text), findsWidgets);
      }
      expect(find.textContaining('9999'), findsNothing);
      expect(_action('backfill'), findsOneWidget);
      await _tap(tester, _action('viewScheduled'));
      expect(_action('backfill'), findsNothing);
      expect(find.textContaining('Future season'), findsWidgets);
      await _tap(tester, _action('viewDraft'));
      expect(find.textContaining('Draft season'), findsWidgets);
      expect(_action('backfill'), findsNothing);
      await _tap(tester, _action('reviewPublish'));
      expect(find.textContaining('Future terms → Draft terms'), findsOneWidget);
      await _tap(tester, _action('back'));
      await _tap(tester, _action('viewEffective'));
      expect(find.textContaining('Draft season'), findsNothing);
      await _tap(tester, _action('viewDraft'));
      await _tap(tester, _action('editRates'));
      await _tap(tester, find.byKey(const ValueKey('policy-band-0')));
      expect(find.byKey(const ValueKey('policy-day-slider')), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'To (days)'), findsNothing);
      await _tap(tester, _action('cancel'));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'form navigation and unpaid simulation use the current event metadata',
    (tester) async {
      final api = _LocalPolicies();
      CancellationData? opened;
      Future<void> open(CancellationData form) async {
        opened = form;
      }

      await _load(tester, api, onOpenForm: open);
      await _tap(tester, find.text('Open form editor'));
      expect(opened?['formLink'], 'medjugorje');
      final form = api.saved[1]!['forms'][0];
      form['formLink'] = 'winter-pilgrimage';
      form['startsAt'] = '2027-01-02T18:30:00Z';
      opened = null;
      await _tap(tester, find.text('Open form editor'));
      expect(find.textContaining('2027'), findsWidgets);
      expect(opened?['formLink'], 'winter-pilgrimage');
      expect(opened?['occasionLink'], 'pout');
      await _tap(tester, _action('simulate'));
      await _field(tester, 'Payments received (CZK)', '0');
      await _tap(tester, _action('check'));
      expect(api.simulationStart, DateTime.utc(2027, 1, 2, 18, 30));
      expect(api.simulationRules?['simulationOnly'], isTrue);
      expect(find.textContaining('2250'), findsWidgets);
      expect(find.textContaining('Model payment due'), findsWidgets);
      expect(api.publications, isEmpty);
    },
  );

  testWidgets(
    'a changed rate survives offline retry and reopening before confirmed reassignment',
    (tester) async {
      final api = _LocalPolicies()..failLoad = true;
      await _load(tester, api, width: 390);
      api.failLoad = false;
      await _tap(tester, _action('retry'));
      await _tap(tester, _action('editRates'));
      final range = find.byKey(const ValueKey('policy-day-range'));
      expect(
        tester.widget<RangeSlider>(range).values,
        const RangeValues(31, 60),
      );
      tester.widget<RangeSlider>(range).onChanged!(const RangeValues(30, 60));
      await tester.pumpAndSettle();
      expect(find.textContaining('Day 30'), findsAtLeastNWidgets(2));
      await _field(tester, 'From (days)', '31');
      expect(find.textContaining('Day 30'), findsNothing);
      expect(tester.widget<RangeSlider>(range).values.start, 31);
      final percent = find.byKey(const ValueKey('policy-percent-slider'));
      await tester.ensureVisible(percent);
      final track = tester.getRect(percent);
      await tester.tapAt(Offset(track.center.dx, track.center.dy));
      await tester.pumpAndSettle();
      final draggedRate = tester.widget<Slider>(percent).value;
      expect(draggedRate, greaterThan(20));
      expect(
        find.widgetWithText(TextFormField, draggedRate.round().toString()),
        findsOneWidget,
      );
      await tester.dragFrom(track.center, const Offset(45, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(percent).value, greaterThan(draggedRate));
      await _field(tester, 'Rate or amount', '25');
      expect(tester.widget<Slider>(percent).value, 25);
      await _tap(tester, _action('done'));
      api.failSave = true;
      await _tap(tester, _action('saveDraft'));
      expect(api.saved[1]!['draftVersion'], 0);
      api.failSave = false;
      await _tap(tester, _action('saveDraft'));
      final saved = api.saved[1]!;
      expect(saved['draftRules']['bands'][2]['value'], 25);
      expect(saved['effectiveRules']['bands'][2]['value'], 20);
      expect(saved['draftRules']['bands'][3]['to'], isNull);
      await _load(tester, api);
      await _tap(tester, _action('viewDraft'));
      api.conflict = true;
      await _tap(tester, _action('reviewPublish'));
      expect(find.textContaining('Winter trip'), findsWidgets);
      expect(find.textContaining('20 % → 25 %'), findsOneWidget);
      expect(api.publications, isEmpty);
      expect(tester.widget<FilledButton>(_action('publish')).onPressed, isNull);
      await _tap(tester, _action('confirmAssignment'));
      await _tap(tester, _action('publish'));
      expect(api.publications[1]?['assignmentConfirmation'], 'approved-impact');
      expect(api.publications[1]?['bands'][2]['value'], 25);
      expect(api.publications[1]?['simulationOnly'], isTrue);
    },
  );

  testWidgets(
    'a concurrent draft is compared before retrying with the latest revision',
    (tester) async {
      final api = _LocalPolicies();
      await _load(tester, api);
      await _tap(tester, _action('editDetails'));
      await _field(tester, 'Terms version or link', 'My trip');
      await _tap(tester, _action('done'));
      final previous = api.saved[1]!;
      api.saved[1] = {
        ...previous,
        'draftVersion': 4,
        'draftRules': {
          ...previous['rules'] as CancellationData,
          'terms': 'Their trip',
        },
      };
      await _tap(tester, _action('saveDraft'));
      expect(api.saved[1]!['draftVersion'], 4);
      await _tap(tester, _action('compare'));
      expect(find.textContaining('Their trip → My trip'), findsOneWidget);
      await _tap(tester, _action('keepMine'));
      await _tap(tester, _action('saveDraft'));
      expect(api.saved[1]!['draftVersion'], 5);
      expect(api.saved[1]!['draftRules']['terms'], 'My trip');
      expect(api.publications, isEmpty);
    },
  );

  testWidgets(
    'a second unit creates a net workshop policy with a fixed fee per person and a free open band',
    (tester) async {
      final api = _LocalPolicies();
      await _load(tester, api, unit: 2, width: 390);
      await _tap(tester, _action('create'));
      await _field(tester, 'Policy name', 'Ceramics workshop');
      await _tap(tester, _action('done'));
      await _tap(tester, _action('editScope'));
      await _tap(tester, find.text('Disabled for the whole unit'));
      await _tap(tester, find.text('All forms in this unit').last);
      await _tap(tester, _action('done'));
      await _tap(tester, _action('editRates'));
      await _tap(tester, find.text('Fill gap'));
      await _tap(tester, find.text('Split band'));
      await _field(tester, 'Split at day', '7');
      await _tap(tester, find.text('Split'));
      final method = find.byKey(const ValueKey(('method', 'review')));
      await _tap(tester, method);
      await _tap(tester, find.text('No fee').last);
      await _tap(tester, find.byKey(const ValueKey('policy-band-1')));
      await _tap(tester, method);
      await _tap(tester, find.text('Fixed amount').last);
      await _field(tester, 'Rate or amount', '15');
      await _tap(tester, find.byKey(const ValueKey(('currency', 'CZK'))));
      await _tap(tester, find.text('EUR').last);
      await _tap(tester, _action('done'));
      await _tap(tester, _action('reviewPublish'));
      await _tap(tester, _action('publish'));
      final workshop = api.publications[2]!;
      expect(workshop['scope'], 'unit');
      expect(workshop['basis'], 'net');
      final [late, early] = policyRows(workshop['bands']);
      expect(
        (
          late['from'],
          late['to'],
          late['method'],
          late['value'],
          late['currency'],
          late['per'],
        ),
        (0, 6, 'fixed', 15, 'EUR', 'ticket'),
      );
      expect((early['from'], early['to'], early['method']), (7, null, 'zero'));
      expect(api.saved[1]!['rules']['name'], 'Silvestrovská pravidla');
    },
  );

  test('renaming a custom reason preserves its identifier and detects duplicate labels', () {
    final policy = PolicyDraft({
      'reasons': {'illness': 'zero', 'injury': 'review'},
      'reasonLabels': {'illness': 'Illness', 'injury': 'Injury'},
    });
    final reason = policy.reasons.first;
    reason.label = 'Injury';
    expect(policy.duplicate(reason), isTrue);
    reason.label = 'Hospital stay';
    final encoded = policy.toJson(newPolicyProfile);
    expect(encoded['reasons']['illness'], 'zero');
    expect(encoded['reasonLabels']['illness'], 'Hospital stay');
  });
}
