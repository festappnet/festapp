// Optional client proof driven by the disposable GoTrue integration.
import 'dart:convert';
import 'dart:io';

import 'package:supabase/supabase.dart';

Future<void> main() async {
  final fixture = jsonDecode(
    Platform.environment['FESTAPP_ALIAS_TEST_FIXTURE']!,
  ) as Map<String, dynamic>;
  final origin = Uri.parse(fixture['url'] as String);
  if (!origin.isLoopback) throw StateError('Test requires a loopback gateway');

  final client = SupabaseClient(
    origin.toString(),
    fixture['key'] as String,
    authOptions: const AuthClientOptions(autoRefreshToken: false),
  );
  try {
    for (final email in (fixture['emails'] as List).cast<String>()) {
      final result = await client.auth.signInWithPassword(
        email: email,
        password: fixture['password'] as String,
      );
      if (result.user?.id != fixture['user'] || result.session == null) {
        throw StateError('Password grant did not return the existing identity');
      }
    }
  } finally {
    await client.dispose();
  }
}

extension on Uri {
  bool get isLoopback =>
      scheme == 'http' && (host == 'localhost' || host == '127.0.0.1');
}
