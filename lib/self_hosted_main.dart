import 'dart:js_interop';

import 'package:fstapp/main.dart' as app;
import 'package:fstapp/services/backend_activation_service.dart';

@JS('__festappInstance')
external _Instance? get _instance;

extension type _Instance(JSObject _) implements JSObject {
  external String get anonKey;
  external int get organization;
}

Future<void> main() async {
  final instance = _instance;
  if (instance == null ||
      instance.anonKey.isEmpty ||
      instance.organization < 1) {
    throw StateError('Missing Festapp instance configuration');
  }
  final backend = ResolvedBackend(
    supabaseUrl: Uri.base.origin,
    anonKey: instance.anonKey,
    organizationId: instance.organization,
    profileSha256: '',
    isCanonical: true,
  );
  await app.startApplication(
    initialize: () => app.initializeEverything(backend: backend),
  );
}
