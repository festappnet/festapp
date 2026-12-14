import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

// Compare the session as well as the user, including after logout and re-login.
// JWT verification and authorization remain on the server.
String? webmailSessionId(Session? session) {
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
