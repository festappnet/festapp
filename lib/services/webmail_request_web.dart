import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

const webmailOrigin = 'https://mail.festapp.net';
final _nonce = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// Check the exact popup before reading any request fields. Dart equality can
/// probe runtime properties forbidden on a cross-origin WindowProxy.
String? webmailRequestNonce(web.MessageEvent event, web.Window popup) {
  if (event.origin != webmailOrigin ||
      !event.source.strictEquals(popup).toDart) {
    return null;
  }
  final data = event.data;
  if (data == null || !data.isA<JSObject>()) return null;
  final object = data as JSObject;
  if (object['type'] != 'festapp-mail:token-request'.toJS) return null;
  final rawNonce = object['nonce'];
  if (rawNonce == null || !rawNonce.isA<JSString>()) return null;
  final nonce = (rawNonce as JSString).toDart;
  return _nonce.hasMatch(nonce) ? nonce : null;
}
