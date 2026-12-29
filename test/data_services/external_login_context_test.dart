import 'dart:async';
import 'package:fstapp/services/google_auth_service.dart';
import 'package:crypto/crypto.dart';
import 'package:fstapp/services/account_mfa_settings_service.dart';
import 'package:fstapp/services/backend_activation_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/testing.dart';

import 'package:festapp_core/program.dart' as occasion_time;

import '../support/fixtures/root_supabase_fixture.dart';
import '../support/fixtures/local_app_storage_fixture.dart';
import '../support/fixtures/rights_context_fixture.dart';

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/data_services/offline_data_service.dart';
import 'package:fstapp/components/users/user_info_model.dart';
import 'package:fstapp/services/storage_helper.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Android Google callback waits for browser launch and rejects stale returns', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    addTearDown(storage.deleteAll);
    addTearDown(() => GoogleAuthService.state.value =
        const GoogleLoginState(GoogleLoginStatus.idle));

    final launchEntered = Completer<void>();
    final launchFinished = Completer<bool>();
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(launcher, (call) {
      expect(call.method, 'launch');
      launchEntered.complete();
      return launchFinished.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(launcher, null));

    final origin = Uri.parse(AppConfig.webLink).origin;
    final clientId = '${AppConfig.organization}:android:$origin';
    const attempt = '00000000-0000-4000-8000-000000000001';
    const attemptKey = 'festapp-google-attempt-v1';
    late Map<String, dynamic> startBody;
    final claims = <Map<String, dynamic>>[];
    final fixture = await RootSupabaseFixture.open((request) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['clientId'], clientId);
      expect(request.headers['origin'], origin);
      final Map<String, Object> response;
      switch (request.url.path) {
        case '/functions/v1/google-auth-start':
          expect(body.containsKey('browserReturn'), isFalse);
          expect(body['nativeAndroid'], isTrue);
          startBody = body;
          response = {
            'attempt': attempt,
            'url': 'https://fixture.invalid/functions/v1/google-auth-start',
          };
        case '/functions/v1/google-auth-complete':
          claims.add(body);
          response = {'status': 'needs_account_proof', 'continuation': 'fixture'};
        default:
          throw StateError('Unexpected fixture request: ${request.url.path}');
      }
      return http.Response(jsonEncode(response), 200,
          headers: {'content-type': 'application/json'});
    });
    addTearDown(fixture.dispose);

    final started = GoogleAuthService.start(returnPath: '/program');
    await launchEntered.future;
    final browserReturn = Uri.parse('$origin/app/web-google-auth?google_code=fixture');
    expect(GoogleAuthService.captureCallback(browserReturn), isFalse);
    final stale = Uri.parse('$origin/app/google-auth?google_error=provider_cancelled'
        '&google_attempt=00000000-0000-4000-8000-000000000002');
    expect(GoogleAuthService.captureCallback(stale), isTrue);
    final earlyFinish = GoogleAuthService.finishPending();
    launchFinished.complete(true);
    await started;
    await earlyFinish;
    expect(GoogleAuthService.state.value.error, 'attempt_expired');
    expect(await storage.read(key: attemptKey), isNotNull);
    expect(claims, isEmpty);

    final pending = jsonDecode((await storage.read(key: attemptKey))!) as Map;
    final callback = Uri.parse('$origin/app/google-auth?google_code=fixture'
        '&google_attempt=$attempt');
    expect(GoogleAuthService.captureCallback(callback), isTrue);
    await GoogleAuthService.finishPending();
    expect(GoogleAuthService.state.value.status, GoogleLoginStatus.needsAccountProof);
    expect(await storage.read(key: attemptKey), isNull);
    expect(claims.single, containsPair('attempt', attempt));
    expect(claims.single, containsPair('code', 'fixture'));
    expect(claims.single, containsPair('returnPath', '/program'));
    expect(claims.single, containsPair('operation', 'claim'));
    expect(claims.single, containsPair('verifier', pending['verifier']));
    expect(startBody['challenge'], base64UrlEncode(
      sha256.convert(utf8.encode(pending['verifier'] as String)).bytes,
    ).replaceAll('=', ''));

    expect(GoogleAuthService.captureCallback(callback), isTrue);
    await GoogleAuthService.finishPending();
    expect(claims, hasLength(1));
  });

  test('Android Google uses the account picker without opening a browser', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    addTearDown(storage.deleteAll);
    addTearDown(() => GoogleAuthService.state.value =
        const GoogleLoginState(GoogleLoginStatus.idle));

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const nativeGoogle = MethodChannel('festapp/google-sign-in');
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    const nativeAttempt = '00000000-0000-4000-8000-000000000033';
    final origin = Uri.parse(AppConfig.webLink).origin;
    final nonce = 'n' * 43;
    var pickerCalls = 0;
    var browserCalls = 0;
    messenger.setMockMethodCallHandler(launcher, (call) async {
      expect(call.method, 'launch');
      expect(call.arguments['url'], 'https://fixture.invalid/functions/v1/google-auth-start');
      browserCalls++;
      return true;
    });
    messenger.setMockMethodCallHandler(nativeGoogle, (call) async {
      expect(call.method, 'getIdToken');
      expect(call.arguments, {'serverClientId': 'fixture-client', 'nonce': nonce});
      expect(GoogleAuthService.state.value.status, GoogleLoginStatus.openingGoogle);
      pickerCalls++;
      if (pickerCalls == 1) throw PlatformException(code: 'provider_cancelled');
      if (pickerCalls == 3) throw PlatformException(code: 'provider_unavailable');
      final oldReturn = Uri.parse(
        '$origin/app/google-auth?google_code=old&google_attempt=$nativeAttempt',
      );
      expect(GoogleAuthService.captureCallback(oldReturn), isTrue);
      expect(GoogleAuthService.hasCallback, isFalse);
      return 'fixture-id-token';
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeGoogle, null);
      messenger.setMockMethodCallHandler(launcher, null);
    });

    final requests = <Map<String, dynamic>>[];
    final fixture = await RootSupabaseFixture.open((request) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['clientId'], '${AppConfig.organization}:android:$origin');
      expect(request.headers['origin'], origin);
      requests.add(body);
      final isStart = request.url.path.endsWith('/google-auth-start');
      return http.Response(
        jsonEncode(isStart
            ? body['nativeAndroid'] == true
                ? {'attempt': nativeAttempt, 'serverClientId': 'fixture-client', 'nonce': nonce}
                : {
                    'attempt': '00000000-0000-4000-8000-000000000034',
                    'url': 'https://fixture.invalid/functions/v1/google-auth-start',
                  }
            : {'status': 'needs_account_proof', 'continuation': 'fixture'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(fixture.dispose);
    await storage.write(key: 'festapp-google-attempt-v1', value: 'old');

    await GoogleAuthService.start(returnPath: '/program');
    expect(GoogleAuthService.state.value.status, GoogleLoginStatus.cancelled);
    expect(requests, hasLength(1));
    expect(requests.single['nativeAndroid'], isTrue);

    await GoogleAuthService.start(returnPath: '/program');
    expect(GoogleAuthService.state.value.status, GoogleLoginStatus.needsAccountProof);
    expect(pickerCalls, 2);
    expect(browserCalls, 0);
    expect(requests, hasLength(3));
    final claim = requests.last;
    expect(claim['operation'], 'native_claim');
    expect(claim['attempt'], nativeAttempt);
    expect(claim['idToken'], 'fixture-id-token');
    final challenge = base64UrlEncode(
      sha256.convert(utf8.encode(claim['verifier'] as String)).bytes,
    ).replaceAll('=', '');
    expect(requests[1]['challenge'], challenge);
    expect(await storage.read(key: 'festapp-google-attempt-v1'), isNull);

    await GoogleAuthService.start(returnPath: '/program');
    expect(pickerCalls, 3);
    expect(browserCalls, 1);
    expect(requests, hasLength(5));
    expect(requests[3]['nativeAndroid'], isTrue);
    expect(requests[4].containsKey('nativeAndroid'), isFalse);
    expect(requests[3]['challenge'], isNot(requests[4]['challenge']));
    final pending = jsonDecode((await storage.read(key: 'festapp-google-attempt-v1'))!) as Map;
    expect(pending['attempt'], '00000000-0000-4000-8000-000000000034');
  });

  test('external login loads authenticated app config before reporting completion', () async {
    const userId = '00000000-0000-4000-8000-000000000001';
    const factorId = '00000000-0000-4000-8000-000000000002';
    const challengeId = '00000000-0000-4000-8000-000000000003';
    final requests = <String>[];
    occasion_time.OccasionTimeContext.initializeTimeZones();
    final state = RightsContextFixture();
    addTearDown(state.dispose);
    final storage = await LocalAppStorageFixture.open();
    addTearDown(storage.dispose);
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(() => const FlutterSecureStorage().deleteAll());
    PackageInfo.setMockInitialValues(
      appName: 'test',
      packageName: 'test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    String tokenPart(Map<String, Object> claims) =>
        base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '');
    String tokenFor(String proof) {
      final header = tokenPart({'alg': 'HS256', 'typ': 'JWT'});
      final claims = tokenPart({
        'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        'sub': userId,
        'proof': proof,
      });
      return '$header.$claims.Zml4dHVyZQ';
    }

    final token = tokenFor('first');
    final verifiedToken = tokenFor('totp');
    final user = {
      'id': userId,
      'aud': 'authenticated',
      'role': 'authenticated',
      'email': 'person@example.com',
      'created_at': '2026-01-01T00:00:00Z',
      'app_metadata': {},
      'user_metadata': {},
    };
    Map<String, dynamic> session(String accessToken) => {
      'access_token': accessToken,
      'refresh_token': 'fixture-refresh',
      'token_type': 'bearer',
      'expires_in': 3600,
      'user': user,
    };
    var requiresTotp = false;
    var requiresPasskey = false;
    var securityProofRequired = false;
    var recoveryHeld = false;
    var passwordToken = token;
    final fixture = await RootSupabaseFixture.open((request) async {
      requests.add(request.url.path);
      http.Response reply(Object payload) => http.Response(
        jsonEncode(payload),
        200,
        request: request,
        headers: {'content-type': 'application/json'},
      );
      if (request.url.path == '/auth/v1/token') {
        return reply(session(passwordToken));
      }
      if (request.url.path == '/auth/v1/user') {
        return reply({
          ...user,
          'factors': [
            {
              'id': factorId,
              'status': 'verified',
              'factor_type': 'totp',
              'created_at': '2026-01-01T00:00:00Z',
              'updated_at': '2026-01-01T00:00:00Z',
            },
          ],
        });
      }
      if (request.url.path == '/auth/v1/factors/$factorId/challenge') {
        return reply({
          'id': challengeId,
          'type': 'totp',
          'expires_at': 4102444800,
        });
      }
      if (request.url.path == '/auth/v1/factors/$factorId/verify') {
        expect(jsonDecode(request.body), {
          'challenge_id': challengeId,
          'code': '012345',
        });
        return reply(session(verifiedToken));
      }
      if (request.url.path == '/rest/v1/user_info') {
        return http.Response(
          jsonEncode([
            {'id': userId},
          ]),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/rest/v1/rpc/get_my_account_security_v1') {
        expect(jsonDecode(request.body)['p_organization'], 8);
        return reply({
          'hasPasskey': true, 'hasPassword': false,
          'passkeyRequired': false, 'canVerifyFactors': true,
        });
      }
      if (request.url.path == '/rest/v1/rpc/get_account_assurance_v1') {
        final params = jsonDecode(request.body) as Map;
        expect(params['p_organization'], AppConfig.organization);
        if (recoveryHeld) return reply('account_recovery');
        if (requiresPasskey) return reply('passkey_required');
        if (params['p_account_security'] == true && securityProofRequired) {
          return reply('proof_required');
        }
        return reply(
          requiresTotp &&
                  request.headers['authorization'] != 'Bearer $verifiedToken'
              ? 'mfa_required'
              : 'allowed',
        );
      }
      if (request.url.path ==
          '/rest/v1/rpc/get_mfa_recovery_registration_actor_v1') {
        final params = jsonDecode(request.body) as Map;
        expect(params['p_organization'], AppConfig.organization);
        return reply({'decision': 'allowed'});
      }
      if (request.url.path.startsWith('/rest/v1/rpc/get_app_config_')) {
        expect(
          request.headers['authorization'],
          'Bearer ${requiresTotp ? verifiedToken : token}',
        );
        return http.Response(
          jsonEncode({
            'code': 200,
            'user_info': {
              'id': userId,
              'units': [
                {'id': 980, 'title': 'First'},
                {'id': 981, 'title': 'Second'},
              ],
            },
            'organization': {'title': 'Authenticated organization'},
          }),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        '{}',
        200,
        request: request,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(fixture.dispose);
    {
      RightsService.occasionLinkModelNotifier.value = null;
      await AuthService.completeExternalLogin({
        'organization': AppConfig.organization,
        'userId': userId,
        'session': {'refresh_token': 'fixture-refresh'},
      });
      expect(
        requests.where(
          (path) => path.startsWith('/rest/v1/rpc/get_app_config_'),
        ),
        isNotEmpty,
      );
      final assurance = requests.indexOf(
        '/rest/v1/rpc/get_account_assurance_v1',
      );
      expect(assurance, isNonNegative);
      expect(assurance, lessThan(requests.indexOf('/rest/v1/user_info')));
      expect(
        assurance,
        lessThan(
          requests.indexWhere(
            (path) => path.startsWith('/rest/v1/rpc/get_app_config_'),
          ),
        ),
      );
      expect(RightsService.currentUser()?.id, userId);
      expect(RightsService.currentUser()?.units?.map((unit) => unit.id), [
        980,
        981,
      ]);
      expect(
        RightsService.occasionLinkModel?.organization?.title,
        'Authenticated organization',
      );
    }
    await OfflineDataService.saveUserInfo(
      UserInfoModel(id: userId, name: 'First account'),
    );
    await StorageHelper.set(
      UserInfoModel.userInfoOffline,
      jsonEncode({
        'id': 'different-account',
        'name': 'Historical global cache',
      }),
    );
    expect((await OfflineDataService.getUserInfo())?.name, 'First account');
    expect(AuthService.privateCacheOwner, '${AppConfig.organization}/$userId');

    requiresPasskey = true;
    requests.clear();
    try {
      await AuthService.login(
        AppConfig.getUserPrefix('person@example.invalid'),
        'fixture-password',
      );
      fail('A required passkey cannot be replaced by an enrolled TOTP factor');
    } on AccountVerificationRequired catch (pending) {
      expect(pending.verification.passkeyRequired, isTrue);
      expect(pending.verification.factors, isEmpty);
      expect(requests, isNot(contains('/auth/v1/user')));
      expect(AuthService.privateCacheOwner, isNull);
    }

    requiresPasskey = false;
    requiresTotp = true;
    requests.clear();
    try {
      await AuthService.login(
        AppConfig.getUserPrefix('person@example.invalid'),
        'fixture-password',
      );
      fail('First-factor sign-in must require an enrolled factor');
    } on AccountVerificationRequired catch (pending) {
      expect(
        requests.any((path) => path.startsWith('/rest/v1/rpc/get_app_config_')),
        isFalse,
      );
      expect(pending.verification.factors.single.id, factorId);
      expect(AuthService.privateCacheOwner, isNull);
      expect(await OfflineDataService.getUserInfo(), isNull);
      await AuthService.restoreOfflineAssurance();
      expect(AuthService.privateCacheOwner, isNull);
      await AuthService.verifyAccountLogin(
        pending.verification,
        factorId,
        '012345',
      );
      expect(
        AuthService.privateCacheOwner,
        '${AppConfig.organization}/$userId',
      );
      expect((await OfflineDataService.getUserInfo())?.name, 'First account');
      expect(RightsService.currentUser()?.id, userId);
    }

    passwordToken = tokenFor('refreshed-without-server-decision');
    await Supabase.instance.client.auth.setSession('fixture-refresh');
    await AuthService.restoreOfflineAssurance();
    expect(AuthService.privateCacheOwner, isNull);
    expect(await OfflineDataService.getUserInfo(), isNull);

    passwordToken = verifiedToken;
    final client = Supabase.instance.client;
    await client.auth.setSession('fixture-refresh');
    final steps = <String>[];
    String? codeChallenge;
    final originalOrganization = AppConfig.organization;
    addTearDown(() => AppConfig.organization = originalOrganization);
    AppConfig.organization = 8;
    var offer = true;
    var registration = true;
    final supportCode = 's' * 43;
    final recoveryToken = tokenFor('held-password-proof');
    final broker = MockClient((request) async {
      final step = request.url.path.split('/').last;
      steps.add(step);
      final payload = request.body.isEmpty
          ? {}
          : jsonDecode(request.body) as Map;
      final result = switch (step) {
        'channel' => {
          'methods': {
            'totp': {'offer': offer, 'registration': registration},
            'passkey': {'offer': true, 'signIn': false},
          },
        },
        'start' => {
          'callback':
              'https://app.fixture.invalid/app/google-auth?mfa_code=${'c' * 43}',
        },
        'claim' => {'id': 'fixture-receipt', 'method': 'totp'},
        'enroll' => {
          'id': factorId,
          'totp': {
            'uri': 'otpauth://totp/Fixture?secret=FIXTURE',
            'secret': 'FIXTURE',
          },
        },
        'verify' => {
          'access_token': verifiedToken,
          'refresh_token': 'fixture-refresh',
        },
        'remove' => {'removed': true, 'revokesSession': true},
        _ => throw StateError('Unexpected broker operation'),
      };
      if (step != 'channel') {
        expect(
          request.headers['authorization'],
          'Bearer ${recoveryHeld ? recoveryToken : verifiedToken}',
        );
      }
      if (step == 'start') {
        expect(payload['inPlace'], true);
        expect(payload['recoveryCode'], recoveryHeld ? supportCode : isNull);
        expect(
          payload['redirectUri'],
          'https://app.fixture.invalid/app/google-auth',
        );
        codeChallenge = payload['codeChallenge'] as String;
      }
      if (step == 'claim') {
        final digest = sha256.convert(
          utf8.encode(payload['codeVerifier'] as String),
        );
        expect(
          base64UrlEncode(digest.bytes).replaceAll('=', ''),
          codeChallenge,
        );
      }
      if (['claim', 'enroll', 'verify'].contains(step)) {
        expect(payload['recovery'], recoveryHeld ? true : isNull);
      }
      if (step == 'verify') expect(payload['code'], '012345');
      if (step == 'remove') expect(payload['confirmDisable'], true);
      return http.Response(jsonEncode(result), 200);
    });
    final settings = AccountMfaSettingsService(
      ResolvedBackend(
        supabaseUrl: 'https://fixture.invalid',
        anonKey: 'synthetic-fixture',
        organizationId: AppConfig.organization,
        profileSha256: '',
        isCanonical: true,
      ),
      client,
      broker,
      'fixture-native',
      origin: 'https://app.fixture.invalid',
    );
    addTearDown(settings.dispose);
    final inventory = await settings.load();
    expect(inventory.registrationMethods, {'totp'});
    expect(inventory.factors.single.id, factorId);
    expect(inventory.proof!.hasPasskey, isTrue);
    expect(inventory.proof!.canVerifyPasskey, isFalse);
    expect(inventory.proof!.hasPassword, isFalse);
    expect((await settings.load()).registrationMethods, {'totp'});
    registration = false;
    final disabled = await settings.load();
    expect(disabled.registrationMethods, isEmpty);
    expect(disabled.factors.single.id, factorId);
    offer = false;
    registration = true;
    expect((await settings.load()).registrationMethods, isEmpty);
    offer = true;
    steps.clear();
    await settings.load();
    securityProofRequired = true;
    await expectLater(
      settings.enrollTotp(),
      throwsA(
        isA<AuthException>().having(
          (error) => error.message,
          'message',
          'proof_required',
        ),
      ),
    );
    expect(steps, ['channel']);
    securityProofRequired = false;
    final setup = await settings.enrollTotp();
    expect(steps, ['channel', 'start', 'claim', 'enroll']);
    expect(setup.secret, 'FIXTURE');

    passwordToken = tokenFor('changed-settings-session');
    await client.auth.setSession('fixture-refresh');
    await expectLater(
      settings.verifyTotp(setup, '012345'),
      throwsA(
        isA<AuthException>().having(
          (error) => error.message,
          'message',
          'invalid_session',
        ),
      ),
    );
    expect(steps.last, 'enroll');
    passwordToken = verifiedToken;
    await client.auth.setSession('fixture-refresh');
    await settings.verifyTotp(setup, '012345');
    expect(
      await settings.remove(inventory.factors.single, confirmDisable: true),
      isTrue,
    );
    expect(steps.sublist(steps.length - 2), ['verify', 'remove']);

    recoveryHeld = true;
    passwordToken = recoveryToken;
    await client.auth.setSession('fixture-refresh');
    final held = await AuthService.pendingAccountVerification();
    expect(held?.recovery, isTrue);
    expect(held?.canReplaceFactor, isTrue);
    expect(AuthService.privateCacheOwner, isNull);
    AuthService.requireCurrentVerification(held!);
    final replacement = await settings.enrollTotp(recoveryCode: supportCode);
    expect(replacement.recovery, isTrue);
    await settings.verifyTotp(replacement, '012345');
    await AuthService.cancelAccountVerification(held);
    expect(client.auth.currentSession?.accessToken, verifiedToken);
    expect(AuthService.privateCacheOwner, isNull);
    expect(steps.sublist(steps.length - 4), [
      'start',
      'claim',
      'enroll',
      'verify',
    ]);
  });

  test('native passkey retry after a wrong service installs only the verified session', () async {
    const userId = '00000000-0000-4000-8000-000000000001';
    const refreshToken = 'fixture-native-refresh';
    final claims = base64Url.encode(utf8.encode(jsonEncode({
      'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
      'sub': userId,
    }))).replaceAll('=', '');
    const header = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9';
    final accessToken = '$header.$claims.Zml4dHVyZQ';
    var sessionReads = 0;
    final backend = ResolvedBackend(
      supabaseUrl: 'https://auth.fixture.invalid',
      anonKey: 'fixture-only',
      organizationId: AppConfig.organization,
      profileSha256: '',
      isCanonical: true,
    );
    AccountMfaSettingsService.configure(backend);
    final client = SupabaseClient(
      backend.supabaseUrl,
      backend.anonKey,
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        switch (request.url.path) {
          case '/auth/v1/user':
            sessionReads++;
            expect(request.headers['Authorization'], 'Bearer $accessToken');
            return http.Response(
              jsonEncode({
                'id': userId,
                'aud': 'authenticated',
                'created_at': '2026-01-01T00:00:00Z',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          case '/auth/v1/logout':
            return http.Response('', 204);
          default:
            throw StateError('Unexpected auth request');
        }
      }),
    );
    addTearDown(client.dispose);
    const channel = MethodChannel('festapp/passkey');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    final prompts = <Map>[];
    String? nativeError;
    var switchOrganization = false;
    final restrictions = [{'type': 'public-key', 'id': 'BAUG'}];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isAvailable') return true;
      expect(call.method, 'getCredential');
      prompts.add(jsonDecode(call.arguments as String) as Map);
      if (nativeError case final error?) {
        throw PlatformException(code: error, message: 'Provider detail');
      }
      if (switchOrganization) AppConfig.organization++;
      final id = prompts.length.isOdd ? 'AQID' : 'BAUG';
      return jsonEncode({
        'id': id, 'rawId': id, 'type': 'public-key',
        'response': {'userHandle': 'YWN0b3I'},
      });
    });
    final steps = <String>[];
    late String redirectUri;
    final code = List.filled(43, 'c').join();
    final broker = MockClient((request) async {
      final step = request.url.pathSegments.last;
      steps.add(step);
      if (step == 'channel') {
        return http.Response('{"methods":{"passkey":{"offer":true,"signIn":true}}}', 200);
      }
      final body = jsonDecode(request.body) as Map;
      expect(body, isNot(contains('email')));
      if (step == 'options') {
        redirectUri = body['redirectUri'] as String;
        return http.Response(jsonEncode({
          'challenge_id': 'challenge-${steps.length}',
          'options': {
            'rpId': 'fixture.invalid',
            'challenge': 'fresh-${steps.length}',
            if (steps.length == 3) 'allowCredentials': restrictions,
          },
        }), 200);
      }
      if (step == 'verify') {
        expect(body['challengeId'], 'challenge-${steps.length - 1}');
        expect(body['credential']['rawId'], steps.length == 2 ? 'AQID' : 'BAUG');
        if (steps.length == 2) {
          return http.Response('{"code":"passkey_verification_failed"}', 403);
        }
        return http.Response(jsonEncode({'callback': '$redirectUri?passkey_code=$code'}), 200);
      }
      expect(step, 'exchange');
      expect(body['code'], code);
      return http.Response(jsonEncode({
        'userId': userId,
        'organization': backend.organizationId,
        'session': {
          'access_token': accessToken,
          'refresh_token': refreshToken,
        },
      }), 200);
    });
    final service = AccountMfaSettingsService(
      backend, client, broker, 'fixture-native', origin: 'https://app.fixture.invalid',
    );
    addTearDown(service.dispose);
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      steps.clear();
      prompts.clear();
      sessionReads = 0;
      await expectLater(
        service.signInWithPasskey(isActive: () => true),
        throwsA(isA<AuthException>().having(
          (e) => e.message, 'message', 'passkey_verification_failed',
        )),
      );
      expect(client.auth.currentSession, isNull);
      expect(sessionReads, 0);
      final session = await service.signInWithPasskey(isActive: () => true);
      expect(session.user.id, userId);
      expect(sessionReads, 1);
      expect(steps, ['options', 'verify', 'options', 'verify', 'exchange']);
      expect(prompts.first['allowCredentials'], isNull);
      expect(prompts.last['allowCredentials'], restrictions);
      expect(prompts.map((prompt) => prompt['userVerification']), ['required', 'required']);
      final bound = AccountMfaSettingsService(
        backend, client, broker, 'fixture-native', origin: 'https://app.fixture.invalid',
      );
      steps.clear();
      switchOrganization = true;
      try {
        await expectLater(
          bound.reauthenticateWithPasskey(),
          throwsA(isA<AuthException>().having(
            (error) => error.message, 'message', 'invalid_session',
          )),
        );
        expect(steps, ['channel', 'options']);
        expect(client.auth.currentSession?.accessToken, session.accessToken);
      } finally {
        AppConfig.organization = backend.organizationId;
        switchOrganization = false;
      }
      await client.auth.signOut(scope: SignOutScope.local);
      for (final (platformCode, visibleCode) in [
        ('passkey_cancelled', 'passkey_cancelled'),
        ('passkey_interrupted', 'passkey_interrupted'),
        ('passkey_timed_out', 'passkey_timed_out'),
        ('passkey_provider_security', 'passkey_provider_security'),
        ('provider_private_detail', 'passkey_provider_failed'),
      ]) {
        steps.clear();
        nativeError = platformCode;
        await expectLater(
          service.signInWithPasskey(isActive: () => true),
          throwsA(isA<AuthException>().having(
            (error) => error.message, 'message', visibleCode,
          )),
        );
        expect(steps, ['options'], reason: 'native failure must not submit an assertion');
      }
      nativeError = null;
    }
  });
}
