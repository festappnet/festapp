import 'dart:async';

import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/_shared/person_fields_strings.dart';
import 'package:fstapp/components/users/user_strings.dart';
import 'package:fstapp/components/users/widgets/account_mfa_settings.dart';
import 'package:fstapp/services/account_mfa_settings_service.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/users/occasion_user_model.dart';
import 'package:fstapp/components/users/profile_commands.dart';
import 'package:fstapp/data_services/client_sync/client_command_transport.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show Factor, FactorType, FactorStatus, AuthException;

typedef _Methods = ({
  Set<String> registrationMethods,
  List<Factor> factors,
  bool registrationLoaded,
  AccountProofOptions? proof,
});

const _noProof = (
  hasPasskey: false,
  canVerifyPasskey: false,
  hasPassword: false,
  passkeyRequired: false,
  canVerifyFactors: false,
);
const _keyProof = (
  hasPasskey: true,
  canVerifyPasskey: true,
  hasPassword: false,
  passkeyRequired: false,
  canVerifyFactors: true,
);

class _AccountMethods implements AccountMfaSettingsService {
  final first = Completer<_Methods>();
  var loads = 0;
  var verifications = 0;
  _Methods? next;

  @override
  Future<void> reauthenticateWithPasskey() async {
    if (++verifications == 1) throw const AuthException('passkey_cancelled');
  }

  @override
  Future<_Methods> load({bool recovery = false}) async => ++loads == 1
      ? await first.future
      : next ??
            (
              proof: _noProof,
              registrationMethods: <String>{},
              factors: <Factor>[],
              registrationLoaded: true,
            );

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Widget security(_AccountMethods methods, {bool proofOnly = false}) =>
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: AccountSecuritySettings(
            accountEmail: null,
            openMethods: () => methods,
            proofOnly: proofOnly,
          ),
        ),
      );
  final factor = Factor(
    id: 'existing',
    friendlyName: 'Existing app',
    factorType: FactorType.totp,
    status: FactorStatus.verified,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
  testWidgets(
    'stale TOTP offer disappears and existing factor remains manageable',
    (tester) async {
      final methods = _AccountMethods();
      methods.first.complete((
        registrationMethods: {'totp'},
        factors: [factor],
        registrationLoaded: true,
        proof: _keyProof,
      ));
      methods.next = (
        registrationMethods: <String>{},
        factors: [factor],
        registrationLoaded: true,
        proof: _keyProof,
      );
      await tester.pumpWidget(security(methods));
      await tester.pumpAndSettle();
      final add = find.text(UserStrings.accountSecurity('addTotp'));
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(add, findsNothing);
      expect(find.text('Existing app'), findsOneWidget);
      expect(
        find.text(UserStrings.accountSecurity('registrationChanged')),
        findsOneWidget,
      );
      expect(methods.loads, 2);
    },
  );
  testWidgets(
    'passkey precedes TOTP and cancellation leaves both options available',
    (tester) async {
      final methods = _AccountMethods();
      methods.first.complete((
        registrationMethods: <String>{},
        factors: [factor],
        registrationLoaded: true,
        proof: _keyProof,
      ));
      await tester.pumpWidget(security(methods, proofOnly: true));
      await tester.pumpAndSettle();
      final key = find.text(UserStrings.accountSecurity('verifyWithPasskey'));
      expect(
        tester.getTopLeft(key).dy,
        lessThan(tester.getTopLeft(find.byType(TextField)).dy),
      );
      await tester.tap(key);
      await tester.pumpAndSettle();
      expect(
        find.text(UserStrings.passkeySignInError('passkey_cancelled')),
        findsOneWidget,
      );
      expect(key, findsOneWidget);
      expect(methods.verifications, 1);
    },
  );
  testWidgets('no password prompt for an account without a usable proof', (
    tester,
  ) async {
    final methods = _AccountMethods();
    methods.first.complete((
      registrationMethods: <String>{},
      factors: <Factor>[],
      registrationLoaded: true,
      proof: _noProof,
    ));
    await tester.pumpWidget(security(methods, proofOnly: true));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(
      find.text(UserStrings.accountSecurity('passkeyRequiredOpenBrowser')),
      findsOneWidget,
    );
  });
  testWidgets(
    'account security keeps password recovery visible through verification method failures',
    (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final methods = _AccountMethods();
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: AccountSecuritySettings(
              accountEmail: 'jana@example.invalid',
              openMethods: () => methods,
            ),
          ),
        ),
      );
      expect(find.text(CommonStrings.loading), findsOneWidget);
      final password = find.text(UserStrings.changePassword);
      expect(password, findsOneWidget);

      methods.first.complete((
        proof: _noProof,
        registrationMethods: <String>{},
        factors: <Factor>[],
        registrationLoaded: false,
      ));
      await tester.pumpAndSettle();
      expect(
        find.text(UserStrings.accountSecurity('methodsLoadFailed')),
        findsOneWidget,
      );
      await tester.tap(find.text(CommonStrings.retry));
      await tester.pumpAndSettle();
      expect(methods.loads, 2);
      expect(
        find.text(UserStrings.accountSecurity('noMethods')),
        findsOneWidget,
      );

      await tester.tap(password);
      await tester.pumpAndSettle();
      expect(
        find.text(UserStrings.resetPasswordProceedConfirm),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(FilledButton, CommonStrings.send),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'account security aligns headings and spaces enrollment actions on narrow screens',
    (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final methods = _AccountMethods();
      methods.first.complete((
        proof: _noProof,
        registrationMethods: {'totp', 'webauthn', 'passkey'},
        factors: <Factor>[],
        registrationLoaded: true,
      ));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => DependencyMaterialBridge.builder(
            context,
            MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.3)),
              child: child!,
            ),
          ),
          home: Scaffold(
            body: AccountSecuritySettings(
              accountEmail: 'jana@example.invalid',
              openMethods: () => methods,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final title = find.text(UserStrings.accountSecurity('title'));
      final heading = find.text(
        UserStrings.accountSecurity('additionalVerification'),
      );
      expect(tester.getTopLeft(title).dx, tester.getTopLeft(heading).dx);

      final buttons = [
        for (final method in ['addTotp', 'addKey', 'addPasskey'])
          find.widgetWithText(
            OutlinedButton,
            UserStrings.accountSecurity(method),
          ),
      ];
      final bounds = buttons.map(tester.getRect).toList();
      expect(bounds[0].width, bounds[2].width);
      expect(bounds[1].top - bounds[0].bottom, greaterThanOrEqualTo(8));
      expect(bounds[2].top - bounds[1].bottom, greaterThanOrEqualTo(8));
      expect(buttons.last.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('profile save carries target and optimistic version', () async {
    late String functionName;
    late Map<String, dynamic> parameters;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport(
        (name, params) async {
          functionName = name;
          parameters = params;
          return {
            'mutation': {
              'commandId': params['p_command_id'],
              'receiptId': params['p_command_id'],
              'commitId': null,
              'replayed': false,
              'occurredAt': '2026-10-15T10:00:00Z'
            },
            'status': 'applied',
            'code': 200,
            'data': {'version': 6, 'profile': <String, dynamic>{}},
            'sync': {'replacements': <Object>[]},
          };
        },
        maxAttempts: 1,
      ),
    );
    final profile = OccasionUserModel(
      occasion: 7,
      user: '00000000-0000-0000-0000-000000000001',
      data: {'name': 'Ada'},
      services: <String, dynamic>{},
      aggregateVersion: 5,
    );

    final result = await commands.save(profile);

    expect(functionName, 'manage_member_access');
    expect((parameters['p_request'] as Map)['userId'], profile.user);
    expect((parameters['p_request'] as Map)['expectedVersion'], 5);
    expect(result.version, 6);
  });

  test('profile create uses the dedicated atomic command', () async {
    late String functionName;
    late Map<String, dynamic> parameters;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport(
        (name, params) async {
          functionName = name;
          parameters = params;
          return {
            'mutation': {
              'commandId': params['p_command_id'],
              'receiptId': params['p_command_id'],
              'commitId': null,
              'replayed': false,
              'occurredAt': '2026-10-15T10:00:00Z'
            },
            'status': 'applied',
            'code': 200,
            'data': {
              'version': 1,
              'userId': '00000000-0000-0000-0000-000000000002',
            },
            'sync': {'replacements': <Object>[]},
          };
        },
        maxAttempts: 1,
      ),
    );

    final result = await commands.create(OccasionUserModel(
      occasion: 7,
      data: {'email': 'ada@example.test'},
      services: <String, dynamic>{},
    ));

    expect(functionName, 'manage_member_access');
    expect(result.userId, '00000000-0000-0000-0000-000000000002');
  });

  test('invalid new email is a friendly field error before any RPC', () async {
    var calls = 0;
    final commands = SupabaseProfileCommands.withTransport(ClientCommandTransport(
      (name, params) async { calls++; return null; }, maxAttempts: 1));
    for (final email in [null, '', 'unfinished', 'j ana@example.invalid']) {
      try {
        await commands.create(OccasionUserModel(occasion: 7, data: {'email': email}));
        fail('Invalid email was accepted');
      } on AppError catch (error) {
        expect(error.code, 400);
        expect(ExceptionHandler.toFriendlyMessage(error), PersonFieldsStrings.emailInvalid);
      }
    }
    expect(calls, 0);
  });

  test('canonical invalid-email rejection remains a friendly field error', () async {
    final commands = SupabaseProfileCommands.withTransport(ClientCommandTransport(
      (name, params) async => {
        'mutation': {'commandId': params['p_command_id'], 'receiptId': params['p_command_id'],
          'commitId': null, 'replayed': false, 'occurredAt': '2026-11-09T10:00:00Z'},
        'status': 'rejected', 'code': 400,
        'data': {'version': 0, 'message': 'INVALID_USER_EMAIL'},
        'sync': {'replacements': <Object>[]},
      }, maxAttempts: 1));
    await expectLater(commands.create(OccasionUserModel(occasion: 7,
      data: {'email': 'jana@example.invalid'})), throwsA(isA<AppError>()
        .having((error) => ExceptionHandler.toFriendlyMessage(error), 'friendly message', PersonFieldsStrings.emailInvalid)));
  });

  test('profile delete carries the loaded aggregate version', () async {
    late Map<String, dynamic> parameters;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport(
        (name, params) async {
          parameters = params;
          return {
            'mutation': {
              'commandId': params['p_command_id'],
              'receiptId': params['p_command_id'],
              'commitId': null,
              'replayed': false,
              'occurredAt': '2026-10-15T10:00:00Z'
            },
            'status': 'applied',
            'code': 200,
            'data': {'version': 8, 'profile': null},
            'sync': {'replacements': <Object>[]},
          };
        },
        maxAttempts: 1,
      ),
    );
    await commands.delete(OccasionUserModel(
      occasion: 7,
      user: '00000000-0000-0000-0000-000000000001',
      aggregateVersion: 8,
    ));
    expect(parameters['p_expected_version'], 8);
  });

  test('profile import uses the receipt-backed aggregate command', () async {
    late String functionName;
    late Map<String, dynamic> parameters;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport(
        (name, params) async {
          functionName = name;
          parameters = params;
          return {
            'mutation': {
              'commandId': params['p_command_id'],
              'receiptId': params['p_command_id'],
              'commitId': null,
              'replayed': false,
              'occurredAt': '2026-10-15T10:00:00Z'
            },
            'status': 'applied',
            'code': 200,
            'data': {'created': 1, 'updated': 0, 'deleted': 0},
            'sync': {'replacements': <Object>[]},
          };
        },
        maxAttempts: 1,
      ),
    );

    await commands.importProfiles(7, [
      {
        'data': {'email': 'ada@example.test'},
      }
    ], const []);

    expect(functionName, 'import_profiles_client_sync_v1');
    expect(parameters['p_occasion'], 7);
    expect(parameters['p_rows'], hasLength(1));
  });

  test('ticket profile import uses its dedicated command', () async {
    late String functionName;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport((name, params) async {
        functionName = name;
        return {
          'mutation': {
            'commandId': params['p_command_id'],
            'receiptId': params['p_command_id'],
            'commitId': null,
            'replayed': false,
            'occurredAt': '2026-10-15T10:00:00Z'
          },
          'status': 'applied',
          'code': 200,
          'data': {
            'code': 200,
            'data': {'inserted': <Object>[]},
          },
          'sync': {'replacements': <Object>[]},
        };
      }, maxAttempts: 1),
    );

    final result = await commands.importFromTickets(7);
    expect(functionName, 'import_users_from_tickets_client_sync_v1');
    expect(result['code'], 200);
  });

  test('membership ensure uses its dedicated command', () async {
    late String functionName;
    final commands = SupabaseProfileCommands.withTransport(
      ClientCommandTransport((name, params) async {
        functionName = name;
        return {
          'mutation': {
            'commandId': params['p_command_id'],
            'receiptId': params['p_command_id'],
            'commitId': null,
            'replayed': false,
            'occurredAt': '2026-10-15T10:00:00Z'
          },
          'status': 'applied',
          'code': 200,
          'data': {'userId': '00000000-0000-0000-0000-000000000001'},
          'sync': {'replacements': <Object>[]},
        };
      }, maxAttempts: 1),
    );
    await commands.ensureMembership(
      7,
      '00000000-0000-0000-0000-000000000001',
    );
    expect(functionName, 'add_user_to_occasion_client_sync_v1');
  });
}
