import 'package:shared_preferences/shared_preferences.dart';

Future<String?> readPasskeyPreference(String key) async =>
    (await SharedPreferences.getInstance()).getString(key);

Future<void> writePasskeyPreference(String key, String value) async {
  await (await SharedPreferences.getInstance()).setString(key, value);
}

bool get supportsWebAuthn => false;

Future<Map<String, Object?>> takeWebAuthnAssertion(
  Map<String, Object?> options,
) => throw UnsupportedError('WebAuthn requires a supported browser.');

bool get supportsWebAuthnCreation => false;

Future<Map<String, Object?>> createWebAuthnCredential(
  Map<String, Object?> options,
) => throw UnsupportedError('WebAuthn requires a supported browser.');
