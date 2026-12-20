import 'dart:async';
import 'dart:js_interop';

import 'package:fstapp/app_config.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/theme_preference/theme_preference_web.dart';
import 'package:fstapp/services/webmail_request_web.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web/web.dart' as web;

bool openWebmail(
  int organization, {
  bool admin = false,
  String? userId,
  String? colorMode,
  int? newsletterUnit,
  int? newsletterForm,
}) {
  if (!AppConfig.webmailEnabled ||
      organization != AppConfig.backendActivationCanonicalOrganizationId) {
    return false;
  }
  final auth = Supabase.instance.client.auth;
  final owner = auth.currentUser?.id;
  final sessionId = webmailSessionId(auth.currentSession);
  if (owner == null ||
      sessionId == null ||
      (userId != null && userId != owner)) {
    return false;
  }

  // Open synchronously from the click. Only this WindowProxy can request tokens.
  const webmailOrigin = AppConfig.webmailOrigin;
  final preferences = createThemePreferenceStore();
  final url = Uri.parse('$webmailOrigin/').replace(
    queryParameters: {
      'festapp': '1',
      'theme': ?colorMode,
      if (newsletterUnit != null) ...{
        'view': 'newsletters',
        'organization': '$organization',
        'unit': '$newsletterUnit',
        if (newsletterForm != null) 'form': '$newsletterForm',
      } else if (admin)
        'view': 'admin',
    },
  );
  final popup = web.window.open(url.toString(), '_blank');
  if (popup == null) return false;

  late final StreamSubscription<web.MessageEvent> requests;
  late final StreamSubscription<AuthState> changes;
  late final Timer timer;
  var stopped = false;

  bool sameSession() =>
      !stopped &&
      auth.currentUser?.id == owner &&
      webmailSessionId(auth.currentSession) == sessionId;

  void stop() {
    if (stopped) return;
    stopped = true;
    timer.cancel();
    requests.cancel();
    changes.cancel();
  }

  requests = web.window.onMessage.listen((event) async {
    if (stopped) return;
    final nonce = webmailRequestNonce(event, popup, webmailOrigin);
    if (nonce == null) return;

    // Match AuthService's freshness rule, including GoTrue's expiry margin.
    // Leave time to send a negative response before the child's 6s timeout.
    final current = auth.currentSession;
    if (sameSession() && current != null && current.isExpired) {
      try {
        await AuthService.refreshSession().timeout(const Duration(seconds: 5));
      } catch (_) {
        // Only a fresh session in the original Auth store can be returned.
      }
    }
    if (popup.closed) return stop();
    final session = auth.currentSession;
    popup.postMessage(
      {
        'type': 'festapp-mail:token',
        'nonce': nonce,
        if (sameSession() &&
            session != null &&
            session.expiresAt != null &&
            !session.isExpired)
          'accessToken': session.accessToken,
        'colorMode': preferences.read() ?? colorMode,
      }.jsify(),
      webmailOrigin.toJS,
    );
    if (!sameSession()) stop();
  });
  timer = Timer.periodic(const Duration(seconds: 5), (_) {
    if (popup.closed || !sameSession()) stop();
  });
  changes = auth.onAuthStateChange.listen((state) {
    if (state.event == AuthChangeEvent.signedOut || !sameSession()) stop();
  }, onError: (Object _) => stop());
  return true;
}
