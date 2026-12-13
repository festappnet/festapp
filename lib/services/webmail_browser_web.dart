import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:fstapp/app_config.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/webmail_request_web.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web/web.dart' as web;

// Compare the session as well as the user, including after logout and re-login.
// JWT verification and authorization remain on the server.
String? _sessionId(Session? session) {
  if (session == null) return null;
  try {
    final payload = session.accessToken.split('.')[1];
    final claims = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(payload))),
    );
    final id = claims['session_id'];
    if (claims['sub'] == session.user.id && id is String && id.isNotEmpty) {
      return id;
    }
  } catch (_) {
    return null;
  }
  return null;
}

void openWebmail(int organization, {bool admin = false, String? userId}) {
  if (!AppConfig.webmailEnabled ||
      organization != AppConfig.backendActivationCanonicalOrganizationId) {
    return;
  }
  final auth = Supabase.instance.client.auth;
  final owner = auth.currentUser?.id;
  final sessionId = _sessionId(auth.currentSession);
  if (owner == null ||
      sessionId == null ||
      (userId != null && userId != owner)) {
    return;
  }

  // Open synchronously from the click. Only this WindowProxy can request tokens.
  const webmailOrigin = AppConfig.webmailOrigin;
  final url = Uri.parse('$webmailOrigin/').replace(
    queryParameters: {
      'festapp': '1',
      if (admin) 'view': 'admin',
    },
  );
  final popup = web.window.open(url.toString(), '_blank');
  if (popup == null) return;

  late final StreamSubscription<web.MessageEvent> requests;
  late final StreamSubscription<AuthState> changes;
  late final Timer timer;
  var stopped = false;

  bool sameSession() =>
      !stopped &&
      auth.currentUser?.id == owner &&
      _sessionId(auth.currentSession) == sessionId;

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
}
