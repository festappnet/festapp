import 'package:fstapp/components/users/access_invitation_destination.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:app_links/app_links.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'account_webauthn_browser_stub.dart'
    if (dart.library.js_interop) 'account_webauthn_browser_web.dart';
import 'google_auth_browser_stub.dart'
    if (dart.library.js_interop) 'google_auth_browser_web.dart';

enum GoogleLoginStatus {
  idle,
  openingGoogle,
  completing,
  needsAccountProof,
  needsProfile,
  needsMfa,
  authenticated,
  cancelled,
  retryableError
}

class GoogleLoginState {
  final GoogleLoginStatus status;
  final Map<String, dynamic> result;
  final String? error;
  const GoogleLoginState(this.status, {this.result = const {}, this.error});

  bool get requiresPasskey => error == 'passkey_required';
}

class GoogleAuthService {
  static final state =
      ValueNotifier(const GoogleLoginState(GoogleLoginStatus.idle));
  static const _storage = FlutterSecureStorage();
  static const _androidGoogle = MethodChannel('festapp/google-sign-in');
  static const _key = 'festapp-google-attempt-v1';
  static const nativeCallbackPath = '/app/google-auth';
  static const browserCallbackPath = '/app/web-google-auth';

  static bool isCallbackPath(String path) =>
      path == nativeCallbackPath || path == browserCallbackPath;
  static Map<String, dynamic>? _pending;
  static Uri? _callback;
  static Future<void>? _flight;
  static StreamSubscription<Uri>? _links;
  static bool navigationClaimed = false;
  static String? _lastCallback;
  static AppLifecycleListener? _lifecycle;
  static GoogleLoginState? _openingBrowser;
  static bool _nativeAttemptActive = false;
  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static String get _origin =>
      kIsWeb ? Uri.base.origin : Uri.parse(AppConfig.webLink).origin;
  static String get _platform => kIsWeb
      ? 'flutter-web'
      : defaultTargetPlatform == TargetPlatform.android
          ? 'android'
          : 'ios';
  static String get clientId => '${AppConfig.organization}:$_platform:$_origin';
  static String _secret() =>
      base64UrlEncode(List.generate(32, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
  static String _hash(String value) =>
      base64UrlEncode(sha256.convert(utf8.encode(value)).bytes)
          .replaceAll('=', '');
  static Future<void> initializeLinks() async {
    if (kIsWeb) {
      _callback = consumeGoogleBrowserCallback();
      _lastCallback = _callback?.toString();
      return;
    }
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    _lifecycle ??= AppLifecycleListener(onResume: () {
      final opening = _openingBrowser;
      if (opening == null || !identical(state.value, opening)) return;
      Future<void>.delayed(const Duration(seconds: 1), () {
        if (!hasCallback && identical(state.value, opening)) {
          state.value = const GoogleLoginState(GoogleLoginStatus.cancelled,
              error: 'provider_cancelled');
        }
      });
    });
    final links = AppLinks();
    final initial = await links.getInitialLink();
    if (initial != null) captureCallback(initial);
    _links ??= links.uriLinkStream.listen((uri) {
      if (uri.toString() == _lastCallback || !captureCallback(uri)) {
        return;
      }
      final route = RouterService.router.current.name;
      if (route != LoginRoute.name && route != SignupRoute.name) {
        RouterService.router.pushPath('/login');
      }
    });
    try {
      final cached = await _storage.read(key: _key);
      if (cached != null && !hasCallback && _flight == null) {
        final data = jsonDecode(cached);
        if (data is! Map ||
            data['expires'] is! int ||
            data['expires'] <= DateTime.now().millisecondsSinceEpoch) {
          await _storage.delete(key: _key);
        }
      }
    } on FormatException {
      if (!hasCallback && _flight == null) await _storage.delete(key: _key);
    }
  }

  static bool captureCallback(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.origin != Uri.parse(AppConfig.webLink).origin ||
        uri.path != nativeCallbackPath ||
        (!uri.queryParameters.containsKey('google_code') &&
            !uri.queryParameters.containsKey('google_error'))) {
      return false;
    }
    if (_nativeAttemptActive || _lastCallback == uri.toString()) {
      return true;
    }
    _lastCallback = uri.toString();
    _callback = uri;
    state.value = const GoogleLoginState(GoogleLoginStatus.completing);
    return true;
  }

  static bool get hasCallback => _callback != null;
  static Future<Map<String, dynamic>> _request(
      String endpoint, Map<String, dynamic> body) async {
    late FunctionResponse response;
    try {
      response = await Supabase.instance.client.functions.invoke(
          'google-auth-$endpoint',
          body: {
            ...body,
            'organization': AppConfig.organization,
            'clientId': clientId
          },
          headers: kIsWeb ? null : {'Origin': _origin});
    } on FunctionException catch (error) {
      final details = error.details;
      throw AuthException(details is Map
          ? details['error']?.toString() ?? 'auth_temporarily_unavailable'
          : 'auth_temporarily_unavailable');
    }
    final data = Map<String, dynamic>.from(response.data as Map);
    if (data['error'] != null) throw AuthException(data['error'].toString());
    return data;
  }

  static Future<Map<String, dynamic>> identityStatus() =>
      _request('start', {'operation': 'identity_status'});
  static Future<bool> capability() async {
    try {
      return (await _request(
              'start', {'operation': 'capability'}))['enabled'] ==
          true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> start(
      {String intent = 'login', String? returnPath}) async {
    if (_flight != null) return _flight;
    navigationClaimed = false;
    _openingBrowser = null;
    state.value = const GoogleLoginState(GoogleLoginStatus.openingGoogle);
    final uri = RouterService.getCurrentBrowserUri();
    final intended = returnPath ??
        (uri.path == '/login' ? uri.queryParameters['redirect'] : null) ??
        '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
    _flight =
        _start(intent, safeReturnPath(intended)).catchError((Object error) {
      _error(error);
    }).whenComplete(() => _flight = null);
    return _flight;
  }

  static Future<void> _start(
    String intent,
    String returnPath, {
    bool preferNative = true,
  }) async {
    final verifier = _secret();
    final supportsNative = preferNative && _isAndroid && intent == 'login';
    final response = await _request('start', {
      'challenge': _hash(verifier),
      'intent': intent,
      if (kIsWeb) 'browserReturn': true,
      if (supportsNative) 'nativeAndroid': true,
    });
    final pending = <String, dynamic>{
      'returnPath': returnPath,
      'attempt': response['attempt'] as String,
      'verifier': verifier,
      'expires':
          DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch,
    };
    if (supportsNative && response.containsKey('nonce')) {
      // A browser callback already captured while the request was in flight
      // still belongs to the previous attempt. Finish it before starting again.
      if (_callback != null) return;
      if (!await _startAndroid(pending, response)) {
        // The browser gets its own attempt and verifier. Retrying through
        // another transport is allowed only if the device has no native provider.
        await _start(intent, returnPath, preferNative: false);
      }
      return;
    }
    final destination = Uri.parse(response['url'] as String);
    if (destination.scheme != 'https' ||
        destination.path != '/functions/v1/google-auth-start' ||
        destination.origin !=
            Supabase.instance.client.rest.url.split('/rest/v1').first) {
      throw const AuthException('invalid_provider_proof');
    }
    _pending = pending;
    final encoded = jsonEncode(pending);
    if (kIsWeb) {
      writeGoogleBrowserAttempt(encoded);
    } else {
      await _storage.write(key: _key, value: encoded);
    }
    _openingBrowser = state.value;
    final opened = await launchUrl(destination,
        mode: LaunchMode.externalApplication, webOnlyWindowName: '_self');
    if (!opened) throw const AuthException('auth_temporarily_unavailable');
  }

  static Future<bool> _startAndroid(
    Map<String, dynamic> pending,
    Map<String, dynamic> response,
  ) async {
    _nativeAttemptActive = true;
    _pending = null;
    try {
      await _storage.delete(key: _key);
      final String? idToken;
      try {
        idToken = await _androidGoogle.invokeMethod<String>('getIdToken', {
          'serverClientId': response['serverClientId'],
          'nonce': response['nonce'],
        });
      } on MissingPluginException {
        return false;
      } on PlatformException catch (error) {
        if (error.code == 'provider_unavailable') return false;
        throw AuthException(switch (error.code) {
          'provider_cancelled' => 'provider_cancelled',
          'attempt_expired' => 'attempt_expired',
          'invalid_provider_proof' => 'invalid_provider_proof',
          _ => 'auth_temporarily_unavailable',
        });
      }
      if (idToken == null || idToken.isEmpty) {
        throw const AuthException('invalid_provider_proof');
      }
      state.value = const GoogleLoginState(GoogleLoginStatus.completing);
      _pending = pending;
      await _accept(await _request('complete', {
        'operation': 'native_claim',
        'attempt': pending['attempt'],
        'verifier': pending['verifier'],
        'idToken': idToken,
      }));
      return true;
    } finally {
      _nativeAttemptActive = false;
    }
  }

  static Future<void> finishPending() async {
    if (_callback == null) return;
    // The OS can deliver the app link before the launcher call has returned.
    await _flight;
    final callback = _callback;
    if (callback == null || _flight != null) return;
    _callback = null;
    state.value = const GoogleLoginState(GoogleLoginStatus.completing);
    _flight = _finish(callback).catchError((Object error) {
      _error(error);
    }).whenComplete(() => _flight = null);
    await _flight;
  }

  static Future<void> _finish(Uri callback) async {
    final encoded =
        kIsWeb ? readGoogleBrowserAttempt() : await _storage.read(key: _key);
    final error = callback.queryParameters['google_error'];
    final pending = encoded == null
        ? null
        : Map<String, dynamic>.from(jsonDecode(encoded) as Map);
    final attempt = callback.queryParameters['google_attempt'];
    if (pending == null ||
        pending['expires'] <= DateTime.now().millisecondsSinceEpoch ||
        (pending['attempt'] != attempt &&
            !(kIsWeb && attempt == null && error == 'provider_cancelled'))) {
      throw const AuthException('attempt_expired');
    }
    if (kIsWeb) {
      clearGoogleBrowserAttempt();
    } else {
      await _storage.delete(key: _key);
    }
    if (error != null) {
      throw AuthException(error == 'provider_cancelled'
          ? 'provider_cancelled'
          : 'invalid_provider_proof');
    }
    _pending = pending;
    await _accept(await _request('complete', {
      ..._pending!,
      'operation': 'claim',
      'code': callback.queryParameters['google_code']
    }));
  }

  static Future<void> advance(
      String operation, Map<String, dynamic> data) async {
    if (_flight != null) return _flight;
    _flight = _advance(operation, data).catchError((Object error) {
      _error(error);
    }).whenComplete(() => _flight = null);
    await _flight;
  }

  static Future<void> verifyWebAuthn() async {
    final pending = state.value;
    final options = pending.result['webAuthnOptions'];
    if (!supportsWebAuthn ||
        pending.result['mfaMethod'] != 'webauthn' ||
        options is! Map<String, dynamic>) {
      return;
    }
    try {
      final assertion = await takeWebAuthnAssertion(options);
      if (identical(state.value, pending)) {
        await advance('mfa_verify', {'mfaAssertion': assertion});
      }
    } catch (error) {
      if (identical(state.value, pending)) _error(error);
    }
  }

  static Future<void> _advance(
      String operation, Map<String, dynamic> data) async {
    if (_pending == null ||
        _pending!['expires'] <= DateTime.now().millisecondsSinceEpoch) {
      throw const AuthException('attempt_expired');
    }
    final previous = state.value;
    state.value =
        GoogleLoginState(GoogleLoginStatus.completing, result: previous.result);
    await _accept(await _request('complete', {
      ..._pending!,
      'operation': operation,
      ...data,
      if (operation == 'prove_existing') 'supportsWebAuthn': supportsWebAuthn,
    }));
  }

  static Future<void> _accept(Map<String, dynamic> result) async {
    if (result['status'] == 'authenticated' || result['status'] == 'unlinked') {
      if (result['status'] == 'authenticated') {
        try {
          await AuthService.completeExternalLogin(result);
        } on AccountVerificationRequired catch (error) {
          if (error.verification.passkeyEnrollmentRequired) {
            await AuthService.cancelAccountVerification(error.verification);
            throw const AuthException('passkey_enrollment_required');
          }
          if (!error.verification.passkeyRequired) rethrow;
          await AuthService.cancelAccountVerification(error.verification);
          throw const AuthException('passkey_required');
        }
      }
      final returnPath = _pending?['returnPath'];
      _pending = null;
      state.value = GoogleLoginState(GoogleLoginStatus.authenticated,
          result: {...result, 'returnPath': returnPath});
      return;
    }
    _pending!['continuation'] = result['continuation'];
    state.value = GoogleLoginState(
        result['status'] == 'needs_mfa'
            ? GoogleLoginStatus.needsMfa
            : result['status'] == 'needs_profile'
                ? GoogleLoginStatus.needsProfile
                : GoogleLoginStatus.needsAccountProof,
        result: result);
  }

  static void resetCompletedNavigation() {
    if (state.value.status == GoogleLoginStatus.authenticated) {
      navigationClaimed = false;
      state.value = const GoogleLoginState(GoogleLoginStatus.idle);
    }
  }

  static void showAccountProof() {
    state.value = GoogleLoginState(GoogleLoginStatus.needsAccountProof,
        result: {...state.value.result, 'status': 'needs_account_proof'});
  }

  static void finishPasskeyHandoff(GoogleLoginState pending, bool authenticated) {
    if (!identical(state.value, pending) || !pending.requiresPasskey) return;
    state.value = authenticated
        ? GoogleLoginState(GoogleLoginStatus.authenticated, result: pending.result)
        : const GoogleLoginState(GoogleLoginStatus.idle);
  }

  static Uri passkeySignInUrl(String? returnPath) =>
      Uri.parse(AppConfig.webLink).resolve('/login').replace(
        queryParameters: {
          'passkey': '1',
          if (returnPath != null) 'redirect': safeReturnPath(returnPath),
        },
      );

  static String safeReturnPath(String value) {
    final invitationToken = AccessInvitationDestination.token(value);
    if (invitationToken != null) {
      return AccessInvitationDestination.location(invitationToken);
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        isCallbackPath(uri.path) ||
        uri.hasScheme ||
        uri.hasAuthority ||
        uri.hasFragment ||
        !RegExp(r'^/(?!/)[A-Za-z0-9/_-]*$').hasMatch(uri.path) ||
        value.split('?').first.contains('..') ||
        RegExp(r'[\x00-\x20\\]').hasMatch(value) ||
        uri.queryParameters.keys.any((key) => const {
              'secret',
              'token',
              'access_token',
              'refresh_token'
            }.contains(key.toLowerCase()))) return '/';
    return uri.toString();
  }

  static bool get isContinuation =>
      state.value.status == GoogleLoginStatus.openingGoogle ||
      state.value.status == GoogleLoginStatus.completing ||
      state.value.status == GoogleLoginStatus.authenticated ||
      state.value.status == GoogleLoginStatus.needsAccountProof ||
      state.value.status == GoogleLoginStatus.needsProfile ||
      state.value.status == GoogleLoginStatus.needsMfa ||
      state.value.requiresPasskey ||
      (state.value.status == GoogleLoginStatus.retryableError &&
          state.value.result.isNotEmpty);
  static void _error(Object error) {
    final code =
        error is AuthException ? error.message : 'auth_temporarily_unavailable';
    if (code == 'passkey_enrollment_required') {
      _pending = null;
      state.value = GoogleLoginState(GoogleLoginStatus.retryableError, error: code);
      return;
    }
    if (code == 'passkey_required') {
      final returnPath = _pending?['returnPath'];
      _pending = null;
      state.value = GoogleLoginState(GoogleLoginStatus.retryableError,
          result: {'returnPath': returnPath}, error: code);
      return;
    }
    state.value = GoogleLoginState(
        code == 'provider_cancelled'
            ? GoogleLoginStatus.cancelled
            : GoogleLoginStatus.retryableError,
        result: state.value.result,
        error: code);
  }
}
