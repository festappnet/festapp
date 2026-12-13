// Standalone Node regression. Compile with dart compile js -O4.
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:fstapp/services/webmail_request_web.dart';
import 'package:web/web.dart' as web;

const webmailOrigin = 'https://mail.absolventskyvelehrad.cz';

@JS('Proxy.revocable')
external _Revocable _proxy(JSObject target, JSObject handler);

extension type _Revocable(JSObject _) implements JSObject {
  external JSObject get proxy;
  external void revoke();
}

void main() {
  // A revoked Proxy rejects all property reads but still supports ===.
  final handle = _proxy(JSObject(), JSObject());
  final proxy = handle.proxy;
  final fakeWindow = JSObject();
  globalContext['window'] = fakeWindow;
  fakeWindow['open'] = ((JSString url, JSString name) => proxy).toJS;
  late JSFunction deliver;
  fakeWindow['addEventListener'] =
      ((JSString name, JSFunction callback, JSAny? options) {
        deliver = callback;
      }).toJS;

  const nonce = '12345678-1234-4234-8234-123456789abc';
  final popup = web.window.open(webmailOrigin, '_blank');
  if (popup == null) throw StateError('Popup blocked');
  handle.revoke();
  String? accepted;
  web.window.onMessage.listen((event) async {
    accepted = webmailRequestNonce(event, popup, webmailOrigin);
  });

  String? request(
    JSObject? source, {
    String origin = webmailOrigin,
    String type = 'festapp-mail:token-request',
    String id = nonce,
  }) {
    final event = JSObject()
      ..['source'] = source
      ..['origin'] = origin.toJS
      ..['data'] = {'type': type, 'nonce': id}.jsify();
    deliver.callAsFunction(fakeWindow, event);
    return accepted;
  }

  if (request(proxy) != nonce ||
      request(JSObject()) != null ||
      request(null) != null ||
      request(proxy, origin: 'https://mail.festapp.net.invalid') != null ||
      request(proxy, type: 'other') != null ||
      request(proxy, id: 'invalid') != null) {
    throw StateError('Unexpected Webmail popup authorization result');
  }
}
