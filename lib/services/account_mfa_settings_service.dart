import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/backend_activation_service.dart';
import 'package:fstapp/services/google_auth_service.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'account_webauthn_browser_stub.dart'
    if (dart.library.js_interop) 'account_webauthn_browser_web.dart';

class TotpSetup {
  const TotpSetup({
    required this.session,
    required this.receipt,
    required this.factorId,
    required this.uri,
    required this.secret,
    required this.recovery,
  });

  final Session session;
  final String receipt;
  final String factorId;
  final String uri;
  final String secret;
  final bool recovery;
}

typedef PendingPasskeyReplacement = ({
  Session session,
  List<Factor> factors,
});

typedef AccountProofOptions = ({
  bool hasPasskey,
  bool canVerifyPasskey,
  bool canVerifyFactors,
  bool hasPassword,
  bool passkeyRequired,
});

class AccountMfaSettingsService {
  static ResolvedBackend? _backend;

  static void configure(ResolvedBackend backend) => _backend = backend;

  static bool get supportsChannel =>
      _backend != null &&
      (kIsWeb ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  static bool get supportsWebAuthnVerification =>
      supportsChannel && supportsWebAuthn;

  static const _nativePasskeys = MethodChannel('festapp/passkey');
  static bool get _usesNativePasskeys =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  static Future<bool> _supportsPasskeySignIn() async {
    if (!supportsChannel) return false;
    if (!_usesNativePasskeys) return supportsWebAuthn;
    try {
      return await _nativePasskeys.invokeMethod<bool>('isAvailable') == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<Map<String, Object?>> _takePasskeyAssertion(
    Map<String, Object?> options,
  ) async {
    if (!_usesNativePasskeys) return takeWebAuthnAssertion(options);
    try {
      final answer = await _nativePasskeys.invokeMethod<String>(
        'getCredential',
        jsonEncode({...options, 'userVerification': 'required'}),
      );
      if (answer == null) throw const AuthException('passkey_response_invalid');
      final credential = jsonDecode(answer);
      if (credential is! Map ||
          credential['id'] is! String ||
          credential['response'] is! Map) {
        throw const AuthException('passkey_response_invalid');
      }
      return Map<String, Object?>.from(credential);
    } on PlatformException catch (error) {
      const knownCodes = {
        'passkey_cancelled',
        'passkey_interrupted',
        'passkey_no_credential',
        'passkey_provider_unavailable',
        'passkey_provider_security',
        'passkey_response_invalid',
        'passkey_timed_out',
      };
      throw AuthException(
        knownCodes.contains(error.code) ? error.code : 'passkey_provider_failed',
      );
    } on FormatException {
      throw const AuthException('passkey_response_invalid');
    }
  }


  AccountMfaSettingsService(
    ResolvedBackend backend,
    this._client,
    this._http,
    this._clientId, {
    required String origin,
  }) : _endpoint = Uri.parse(backend.supabaseUrl),
       _anonKey = backend.anonKey,
       _origin = origin,
       _organization = backend.organizationId,
       _actor = _client.auth.currentUser?.id,
       _callback = Uri.parse(origin).resolve('/app/google-auth');

  static AccountMfaSettingsService open() => AccountMfaSettingsService(
    _backend!,
    Supabase.instance.client,
    http.Client(),
    GoogleAuthService.clientId,
    origin: kIsWeb ? Uri.base.origin : Uri.parse(AppConfig.webLink).origin,
  );

  final SupabaseClient _client;
  final http.Client _http;
  final Uri _endpoint;
  final String _anonKey;
  final String _origin;
  final String _clientId;
  final int _organization;
  final String? _actor;
  final Uri _callback;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _http.close();
  }

  Session _session([Session? expected]) {
    final current = _client.auth.currentSession;
    if (_disposed ||
        current == null ||
        current.user.id != _actor ||
        AppConfig.organization != _organization ||
        (expected != null && expected.accessToken != current.accessToken)) {
      throw const AuthException('invalid_session');
    }
    return current;
  }

  void _requireRequestScope(Session? session, bool anonymous) {
    // Passkey exchanges use an anonymous transport even when the caller
    // must keep its pending local session unchanged.
    if (!anonymous || session != null) {
      _session(session);
    } else if (_disposed ||
        _actor != null ||
        _client.auth.currentSession != null ||
        AppConfig.organization != _organization) {
      throw const AuthException('invalid_session');
    }
  }

  Future<Map<String, dynamic>> _request(
    String operation, {
    Map<String, Object?>? data,
    Session? session,
    Map<String, String>? query,
    bool provider = false,
    bool anonymous = false,
  }) async {
    _requireRequestScope(session, anonymous);
    final path = _endpoint.resolve(
      '/auth/v1/${provider ? '' : 'festapp/mfa/'}$operation',
    );
    final uri = query == null ? path : path.replace(queryParameters: query);
    final request = http.Request(data == null ? 'GET' : 'POST', uri)
      ..followRedirects = false
      ..headers.addAll({
        if (!kIsWeb) 'Origin': _origin,
        if (!anonymous && session != null)
          'Authorization': 'Bearer ${session.accessToken}',
        if (!anonymous && session != null) 'apikey': _anonKey,
        if (data != null) 'Content-Type': 'application/json',
      });
    if (data != null) request.body = jsonEncode(data);
    final response = await _http
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 12));
    _requireRequestScope(session, anonymous);
    final result = jsonDecode(response.body);
    if (result is! Map) throw const AuthException('invalid_mfa_response');
    if (response.statusCode != 200) {
      throw AuthException(result['code']?.toString() ?? 'mfa_operation_failed');
    }
    return Map<String, dynamic>.from(result);
  }

  Future<Map<String, dynamic>> _channel({bool anonymous = false, Session? session}) => _request(
    'channel',
    anonymous: anonymous,
    session: session,
    query: {
      'client_id': _clientId,
      'organization': '$_organization',
      'redirect_uri': _callback.toString(),
    },
  );

  Future<
    ({
      Set<String> registrationMethods,
      List<Factor> factors,
      bool registrationLoaded,
      AccountProofOptions? proof,
    })
  >
  load({bool recovery = false}) async {
    final session = _session();
    final user = await _client.auth
        .getUser(session.accessToken)
        .timeout(const Duration(seconds: 12));
    _session(session);
    if (user.user?.id != _actor) throw const AuthException('invalid_session');
    final factors = (user.user!.factors ?? [])
        .where((factor) => factor.status == FactorStatus.verified)
        .toList();
    final registrationMethods = <String>{};
    AccountProofOptions? proof;
    if (!recovery) {
      try {
        final state = await _client.rpc(
          'get_my_account_security_v1',
          params: {'p_organization': _organization},
        );
        _session(session);
        proof = (
          hasPasskey: state['hasPasskey'] as bool,
          hasPassword: state['hasPassword'] as bool,
          canVerifyFactors: state['canVerifyFactors'] as bool,
          passkeyRequired: state['passkeyRequired'] as bool,
          canVerifyPasskey: false,
        );
      } catch (_) {
        _session(session);
      }
    }
    var registrationLoaded = false;
    try {
      final channel = await _channel(session: session);
      for (final method in [
        'totp',
        if (supportsWebAuthnCreation) 'webauthn',
        if (supportsWebAuthnCreation && proof != null) 'passkey',
      ]) {
        final flags = channel['methods']?[method];
        if (flags?['offer'] == true && flags?['registration'] == true) {
          registrationMethods.add(method);
        }
      }
      final key = channel['methods']?['passkey'];
      if (proof != null && proof.hasPasskey &&
          key?['offer'] == true && key?['signIn'] == true &&
          await _supportsPasskeySignIn()) {
        proof = (
          hasPasskey: true,
          hasPassword: proof.hasPassword,
          canVerifyFactors: proof.canVerifyFactors,
          passkeyRequired: proof.passkeyRequired,
          canVerifyPasskey: true,
        );
      }
      registrationLoaded = true;
    } catch (_) {
      _session(session);
      registrationMethods.clear();
    }
    _session(session);
    return (
      registrationMethods: registrationMethods,
      factors: factors,
      registrationLoaded: registrationLoaded,
      proof: proof,
    );
  }

  static Future<bool> passkeyEnrollmentAvailable() async {
    if (!supportsChannel || !supportsWebAuthnCreation) return false;
    final service = open();
    try {
      final channel = await service._channel(session: service._session());
      final passkey = channel['methods']?['passkey'];
      return passkey?['offer'] == true &&
          passkey?['registration'] == true &&
          passkey?['signIn'] == true;
    } catch (_) {
      return false;
    } finally {
      service.dispose();
    }
  }

  static Future<bool> passkeySignInAvailable({
    bool forCurrentSession = false,
  }) async {
    if (!await _supportsPasskeySignIn()) return false;
    final service = open();
    try {
      final channel = forCurrentSession
          ? await service._channel(session: service._session())
          : await service._channel(anonymous: true);
      return channel['methods']?['passkey']?['offer'] == true &&
          channel['methods']?['passkey']?['signIn'] == true;
    } catch (_) {
      return false;
    } finally {
      service.dispose();
    }
  }

  Future<String> provePasskeySignIn({
    required String codeChallenge,
    required bool Function() isActive,
    Session? replacingSession,
  }) async {
    bool active() =>
        isActive() &&
        AppConfig.organization == _organization &&
        _client.auth.currentSession?.accessToken == replacingSession?.accessToken;
    if (!await _supportsPasskeySignIn() || !active()) {
      throw const AuthException('passkey_operation_unavailable');
    }
    final signIn = 'festapp/passkey/sign-in';
    final options = await _request(
      '$signIn/options',
      provider: true,
      anonymous: true,
      session: replacingSession,
      data: {
        'clientId': _clientId,
        'organization': _organization,
        'redirectUri': _callback.toString(),
        'codeChallenge': codeChallenge,
      },
    );
    if (!active()) throw const AuthException('invalid_session');
    final credential = await _takePasskeyAssertion(
      Map<String, Object?>.from(options['options'] as Map),
    );
    if (!active()) throw const AuthException('invalid_session');
    final verification = await _request(
      '$signIn/verify',
      provider: true,
      anonymous: true,
      session: replacingSession,
      data: {'challengeId': options['challenge_id'], 'credential': credential},
    );
    final code = _handoffCode(verification, 'passkey_code');
    if (!active()) throw const AuthException('invalid_session');
    return code;
  }

  Future<Session> signInWithPasskey({
    required bool Function() isActive,
    Session? replacingSession,
  }) async {
    bool canInstall() =>
        isActive() &&
        AppConfig.organization == _organization &&
        _client.auth.currentSession?.accessToken == replacingSession?.accessToken;
    final proof = _pkce();
    final code = await provePasskeySignIn(
      codeChallenge: proof.challenge, isActive: isActive,
      replacingSession: replacingSession,
    );
    final signIn = 'festapp/passkey/sign-in';
    final result = await _request(
      '$signIn/exchange',
      provider: true,
      anonymous: true,
      session: replacingSession,
      data: {
        'clientId': _clientId,
        'organization': _organization,
        'code': code,
        'codeVerifier': proof.verifier,
      },
    );
    final userId = result['userId'];
    final tokens = result['session'];
    if (!canInstall() ||
        result['organization'] != _organization ||
        userId is! String ||
        (replacingSession != null && userId != replacingSession.user.id) ||
        tokens is! Map) {
      throw const AuthException('invalid_session');
    }
    final installed = (await _client.auth.setSession(
      tokens['refresh_token'] as String,
      accessToken: tokens['access_token'] as String,
    )).session;
    if (installed?.user.id != userId ||
        _client.auth.currentSession?.accessToken != installed?.accessToken ||
        AppConfig.organization != _organization) {
      throw const AuthException('invalid_session');
    }
    if (!isActive()) {
      await _client.auth.signOut(scope: SignOutScope.local);
      throw const AuthException('invalid_session');
    }
    return installed!;
  }

  Future<Session> _fresh() async {
    final session = _session();
    final decision = await _client.rpc(
      'get_account_assurance_v1',
      params: {'p_organization': _organization, 'p_account_security': true},
    );
    _session(session);
    if (decision == 'allowed') return session;
    if (decision == 'proof_required' || decision == 'mfa_required') {
      throw const AuthException('proof_required');
    }
    throw const AuthException('invalid_session');
  }

  Future<void> reauthenticateWithPasskey() async {
    final original = _session();
    final channel = await _channel(session: original);
    final key = channel['methods']?['passkey'];
    if (key?['offer'] != true || key?['signIn'] != true) {
      throw const AuthException('passkey_operation_unavailable');
    }
    final installed = await signInWithPasskey(
      replacingSession: original,
      isActive: () => !_disposed,
    );
    _session(installed);
    await _fresh();
    _session(installed);
    if (!await AuthService.authorizePrivateCache()) {
      throw const AuthException('invalid_session');
    }
    _session(installed);
  }

  Future<void> reauthenticateWithPassword(String password) async {
    final session = _session();
    final email = session.user.email;
    if (email == null) throw const AuthException('proof_required');
    final result = await _client.auth.signInWithPassword(
      email: email,
      password: password,
    );
    if (result.user?.id != _actor) throw const AuthException('invalid_session');
    await _fresh();
    await AuthService.authorizePrivateCache();
  }

  Future<void> reauthenticateWithTotp(String factorId, String code) async {
    final session = _session();
    final result = await _client.auth.mfa.challengeAndVerify(
      factorId: factorId,
      code: code,
    );
    if (_session().accessToken != result.accessToken ||
        session.user.id != _actor) {
      throw const AuthException('invalid_session');
    }
    await _fresh();
    await AuthService.authorizePrivateCache();
  }

  Future<void> reauthenticateWithWebAuthn(Factor factor) async {
    final session = await verifyWebAuthnFactor(factor, _session());
    await _fresh();
    await AuthService.authorizePrivateCache();
    _session(session);
  }

  Future<({Session session, String receipt})> _registrationReceipt(
    String method, {
    String? recoveryCode,
    Session? pendingEnrollment,
    bool replacePasskey = false,
  }) async {
    final recovery = recoveryCode != null;
    if (recoveryCode != null &&
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(recoveryCode)) {
      throw const AuthException('invalid_recovery_code');
    }
    final session = pendingEnrollment != null
        ? _session(pendingEnrollment)
        : recovery ? _session() : await _fresh();
    final proof = _pkce();
    final start = await _request(
      'registration/start',
      session: session,
      data: {
        'clientId': _clientId,
        'organization': _organization,
        'redirectUri': _callback.toString(),
        'method': method,
        'codeChallenge': proof.challenge,
        'inPlace': true,
        if (replacePasskey) 'replacePasskey': true,
        if (recovery) 'recoveryCode': recoveryCode,
      },
    );
    final code = _handoffCode(start, 'mfa_code');
    final claim = await _request(
      'registration/claim',
      session: session,
      data: {
        'organization': _organization,
        'code': code,
        'codeVerifier': proof.verifier,
        'method': method,
        if (recovery) 'recovery': true,
      },
    );
    final receipt = claim['id'] as String;
    if (claim['method'] != method) {
      throw const AuthException('invalid_mfa_handoff');
    }
    return (session: session, receipt: receipt);
  }

  ({String verifier, String challenge}) _pkce() {
    final random = Random.secure();
    final verifier = base64UrlEncode(
      List.generate(32, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    final challenge = base64UrlEncode(
      sha256.convert(utf8.encode(verifier)).bytes,
    ).replaceAll('=', '');
    return (verifier: verifier, challenge: challenge);
  }

  String _handoffCode(Map<String, dynamic> result, String parameter) {
    final callback = Uri.tryParse(result['callback']?.toString() ?? '');
    final code = callback?.queryParameters[parameter];
    if (callback == null ||
        code == null ||
        callback.queryParametersAll.length != 1 ||
        callback.queryParametersAll[parameter]!.length != 1 ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(code) ||
        callback
                .replace(query: '')
                .toString()
                .replaceFirst(RegExp(r'\?$'), '') !=
            _callback.toString()) {
      throw const AuthException('invalid_auth_handoff');
    }
    return code;
  }

  Future<TotpSetup> enrollTotp({String? recoveryCode}) async {
    final recovery = recoveryCode != null;
    final registration = await _registrationReceipt(
      'totp',
      recoveryCode: recoveryCode,
    );
    final factor = await _request(
      'totp/enroll',
      session: registration.session,
      data: {'receipt': registration.receipt, if (recovery) 'recovery': true},
    );
    return TotpSetup(
      session: registration.session,
      receipt: registration.receipt,
      factorId: factor['id'] as String,
      uri: factor['totp']['uri'] as String,
      secret: factor['totp']['secret'] as String,
      recovery: recovery,
    );
  }

  Future<void> enrollWebAuthn({String? recoveryCode}) async {
    if (!supportsWebAuthnCreation) {
      throw const AuthException('invalid_webauthn_challenge');
    }
    final registration = await _registrationReceipt(
      'webauthn',
      recoveryCode: recoveryCode,
    );
    final session = registration.session;
    final scope = <String, Object?>{
      'receipt': registration.receipt,
      if (recoveryCode != null) 'recovery': true,
    };
    final factor = await _request(
      'webauthn/enroll',
      session: session,
      data: scope,
    );
    scope['factorId'] = factor['id'];
    final challenge = await _request(
      'webauthn/challenge',
      session: session,
      data: scope,
    );
    final options = _webAuthnChallenge(challenge, 'create');
    final credential = await createWebAuthnCredential(options);
    final verified = await _request(
      'webauthn/verify',
      session: session,
      data: {
        ...scope,
        'challengeId': challenge['id'],
        'credential': credential,
      },
    );
    final installed = await _installProof(session, verified);
    await _checkEnrollmentSession(installed, recovery: recoveryCode != null);
  }

  Future<void> enrollPasskey({
    Session? pendingEnrollment,
    bool Function()? isActive,
  }) async {
    return _enrollPasskey(pendingEnrollment: pendingEnrollment, isActive: isActive);
  }

  Future<PendingPasskeyReplacement?> replacePasskey() async {
    await reauthenticateWithPasskey();
    final primary = _session();
    // GoTrue requires AAL2 for credential management when the account
    // has an independent verified factor. Read it on the new session.
    final user = await _client.auth
        .getUser(primary.accessToken)
        .timeout(const Duration(seconds: 12));
    _session(primary);
    if (user.user?.id != _actor) throw const AuthException('invalid_session');
    final factors = (user.user!.factors ?? [])
        .where((factor) => factor.status == FactorStatus.verified)
        .toList(growable: false);
    if (factors.isNotEmpty) return (session: primary, factors: factors);
    await _enrollPasskey(replace: true);
    return null;
  }

  Future<void> finishPasskeyReplacement(
    PendingPasskeyReplacement pending,
    String factorId, {
    String? code,
  }) async {
    final primary = _session(pending.session);
    final factor = pending.factors.singleWhere((f) => f.id == factorId);
    if (factor.factorType == FactorType.totp && code != null) {
      await reauthenticateWithTotp(factor.id, code);
    } else if (factor.factorType == FactorType.webauthn &&
        supportsWebAuthnVerification && code == null) {
      await reauthenticateWithWebAuthn(factor);
    } else {
      throw const AuthException('passkey_operation_unavailable');
    }

    // MFA rotates the token. Bind the continuation to the same session ID;
    // the broker independently enforces the live primary proof.
    Map claims(Session session) {
      final payload = session.accessToken.split('.')[1];
      return jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(payload)))) as Map;
    }
    final before = claims(primary);
    final after = claims(_session());
    if (before['session_id'] is! String || before['session_id'] == '' ||
        before['session_id'] != after['session_id'] ||
        before['sub'] != _actor || after['sub'] != _actor ||
        after['aal'] != 'aal2') {
      throw const AuthException('invalid_session');
    }
    await _enrollPasskey(replace: true);
  }

  Future<void> _enrollPasskey({
    Session? pendingEnrollment,
    bool Function()? isActive,
    bool replace = false,
  }) async {
    if (!supportsWebAuthnCreation) {
      throw const AuthException('invalid_webauthn_challenge');
    }
    final registration = await _registrationReceipt(
      'passkey', pendingEnrollment: pendingEnrollment, replacePasskey: replace,
    );
    final session = registration.session;
    final scope = {'receipt': registration.receipt};
    final options = await _request(
      'festapp/passkey/registration/options',
      provider: true,
      session: session,
      data: scope,
    );
    final creation = Map<String, Object?>.from(options['options'] as Map);
    final user = Map<String, Object?>.from(creation['user'] as Map);
    String accountLabel(String value) =>
        '${AppConfig.appName} · ${AppConfig.removeUserPrefix(value)}';
    final credential = await createWebAuthnCredential({
      ...creation,
      'user': {
        ...user,
        'name': accountLabel(user['name'] as String),
        'displayName': accountLabel(user['displayName'] as String),
      },
    });
    if (isActive?.call() == false) {
      throw const AuthException('invalid_session');
    }
    await _request(
      'festapp/passkey/registration/verify',
      provider: true,
      session: session,
      data: {
        ...scope,
        'challengeId': options['challenge_id'],
        'credential': credential,
      },
    );
  }

  Future<void> verifyTotp(TotpSetup setup, String code) async {
    final result = await _request(
      'totp/verify',
      session: setup.session,
      data: {
        'receipt': setup.receipt,
        'factorId': setup.factorId,
        'code': code,
        if (setup.recovery) 'recovery': true,
      },
    );
    final verifiedSession = await _installProof(setup.session, result);
    await _checkEnrollmentSession(verifiedSession, recovery: setup.recovery);
  }

  Future<void> _checkEnrollmentSession(
    Session session, {
    required bool recovery,
  }) async {
    _session(session);
    if (recovery) {
      final decision = await _client.rpc(
        'get_account_assurance_v1',
        params: {'p_organization': _organization},
      );
      if (decision != 'account_recovery') {
        throw const AuthException('invalid_session');
      }
    } else if (!await AuthService.authorizePrivateCache()) {
      throw const AuthException('invalid_session');
    }
    _session(session);
  }

  Future<Session> verifyWebAuthnFactor(Factor factor, Session session) async {
    final path = 'factors/${Uri.encodeComponent(factor.id)}';
    final challenge = await _request(
      '$path/challenge',
      session: session,
      data: {},
      provider: true,
    );
    final assertion = await takeWebAuthnAssertion(
      _webAuthnChallenge(challenge, 'request'),
    );
    final verified = await _request(
      '$path/verify',
      session: session,
      provider: true,
      data: {
        'challenge_id': challenge['id'],
        'webauthn': {'type': 'request', 'credential_response': assertion},
      },
    );
    return _installProof(session, verified);
  }

  Map<String, Object?> _webAuthnChallenge(
    Map<String, dynamic> challenge,
    String type,
  ) {
    final webauthn = challenge['webauthn'];
    final options =
        webauthn is Map &&
            webauthn['type'] == type &&
            webauthn['credential_options'] is Map
        ? webauthn['credential_options']['publicKey']
        : null;
    if (options is! Map) {
      throw const AuthException('invalid_webauthn_challenge');
    }
    return Map<String, Object?>.from(options);
  }

  Future<Session> _installProof(
    Session previous,
    Map<String, dynamic> result,
  ) async {
    _session(previous);
    final installed = await _client.auth.setSession(
      result['refresh_token'] as String,
      accessToken: result['access_token'] as String,
    );
    final verifiedSession = installed.session;
    if (verifiedSession == null || installed.user?.id != _actor) {
      throw const AuthException('invalid_session');
    }
    return _session(verifiedSession);
  }

  Future<bool> remove(Factor factor, {required bool confirmDisable}) async {
    final session = await _fresh();
    final result = await _request(
      'factors/remove',
      session: session,
      data: {'factorId': factor.id, 'confirmDisable': confirmDisable},
    );
    if (result['removed'] != true) {
      throw const AuthException('mfa_operation_failed');
    }
    return result['revokesSession'] == true;
  }
}
