import 'dart:convert';

import 'account_webauthn_browser_stub.dart'
    if (dart.library.js_interop) 'account_webauthn_browser_web.dart';

/// A local chooser hint only. The broker still verifies the full assertion.
/// Flutter web and the public web login share the same origin and storage key.
class PasskeyPreference {
  PasskeyPreference({
    required int organization,
    required Uri endpoint,
    required String origin,
  }) : _key = 'festapp.passkey.v1:$organization:${endpoint.origin}:$origin';

  final String _key;

  static bool _valid(Object? rpId, Object? id) =>
      rpId is String &&
      rpId.isNotEmpty &&
      id is String &&
      id.length <= 1364 &&
      id.length % 4 != 1 &&
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id);

  Future<({String rpId, String id, bool? compatible})?> read() async {
    try {
      final stored = await readPasskeyPreference(_key);
      if (stored == null) return null;
      final value = jsonDecode(stored);
      if (value is Map && _valid(value['rpId'], value['id'])) {
        return (
          rpId: value['rpId'] as String,
          id: value['id'] as String,
          compatible: value['compatible'] as bool?,
        );
      }
    } catch (_) {
      // Private browsing or a malformed preference must not block sign-in.
    }
    return null;
  }

  Future<void> remember(Object? rpId, Object? rawId, {bool? compatible}) async {
    if (!_valid(rpId, rawId)) return;
    try {
      final previous = await read();
      final same = previous?.id == rawId && previous?.rpId == rpId;
      if (compatible == false && !same) return;
      await writePasskeyPreference(
        _key,
        jsonEncode({
          'rpId': rpId,
          'id': rawId,
          'compatible': compatible ?? (same ? previous?.compatible : null),
        }),
      );
    } catch (_) {
      // Successful sign-in does not depend on device storage.
    }
  }

  Future<Map<String, Object?>?> narrow(
    Map<String, Object?> options, {
    required String? selectedId,
  }) async {
    final allowed = options['allowCredentials'];
    if (allowed != null && (allowed is! List || allowed.isNotEmpty)) {
      return options;
    }
    final last = await read();
    if (last == null ||
        last.id != selectedId ||
        last.compatible == false ||
        last.rpId != options['rpId']) {
      return null;
    }
    return {
      ...options,
      'allowCredentials': [
        {'type': 'public-key', 'id': last.id},
      ],
    };
  }
}
