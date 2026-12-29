import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'webhook_strings.dart';

typedef WebhookRpc = Future<Map<String, dynamic>> Function(
  String operation,
  Map<String, dynamic> params,
);

class WebhookCommand {
  final String operation;
  final Map<String, dynamic> params;
  WebhookCommand(this.operation, Map<String, dynamic> input)
    : params = Map.unmodifiable({'p_command': const Uuid().v4(), ...input});
}

enum WebhookReadFailure { forbidden, unavailable }

class WebhookService {
  final WebhookRpc? rpc;
  const WebhookService({this.rpc});
  Future<Map<String, dynamic>> call(
    String operation,
    Map<String, dynamic> params,
  ) async => rpc != null
      ? await rpc!(operation, params)
      : Map<String, dynamic>.from(
          await Supabase.instance.client.rpc(operation, params: params) as Map,
        );
  Future<Map<String, dynamic>> load(int occasion) =>
      call('get_event_webhooks', {'p_occasion': occasion});
  Future<Map<String, dynamic>> activity(
    int occasion,
    String id, [
    Map? before,
  ]) => call('get_event_webhook_activity', {
    'p_occasion': occasion,
    'p_id': id,
    'p_before': ?before,
  });
  Future<Map<String, dynamic>> execute(WebhookCommand command) =>
      call(command.operation, command.params);

  static Future<WebhookReadFailure?> read(
    Future<void> Function() operation,
  ) async {
    try {
      await operation();
      return null;
    } catch (error) {
      return error is PostgrestException && error.code == '42501'
          ? WebhookReadFailure.forbidden
          : WebhookReadFailure.unavailable;
    }
  }

  /// A database rejection is final. Transport and gateway failures may hide a
  /// committed command, so only those keep its identity for a retry.
  static bool rejected(Object error) =>
      error is PostgrestException &&
      RegExp(r'^(?!00|08|57)[0-9A-Z]{5}$').hasMatch(error.code ?? '');

  static String failureMessage(Object error) =>
      switch (error is PostgrestException ? error.code : null) {
        '54000' => WebhookStrings.limitReached,
        '55000' => WebhookStrings.unavailable,
        '22023' => WebhookStrings.invalid,
        _ => WebhookStrings.actionFailed,
      };

  static bool validUrl(String value) {
    if (value.length > 2048 ||
        RegExp(r'[^\x21-\x7e]').hasMatch(value) ||
        value.contains('\\')) {
      return false;
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        RegExp(r'[@%]').hasMatch(uri.authority)) {
      return false;
    }
    final host = uri.host.toLowerCase();
    final labels = host.split('.');
    return labels.length >= 2 &&
        labels.every(
          (label) =>
              RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
        ) &&
        !RegExp(r'^(?:[0-9]+|0x[0-9a-f]+)$').hasMatch(labels.last) &&
        !['localhost', 'local', 'internal'].contains(labels.last);
  }
}

/// The catalog includes historical display names even when a compatible
/// worker is offline. Only supported IDs can enter a new subscription.
class WebhookCatalog {
  final Map<String, Map> _definitions;
  final List<String>? supported;
  final Set<String> defaults;

  WebhookCatalog._(this._definitions, this.supported, this.defaults);

  factory WebhookCatalog.fromSettings(Map settings) {
    final catalog = settings['eventCatalog'] as List?;
    final supported = settings['supportedEventTypes'] as List?;
    if (catalog == null) {
      // Compatibility with both the original payment-only endpoint and the
      // earlier typed endpoint, which supplied IDs without display names.
      const payment = 'net.festapp.order.payment_received.v1';
      return WebhookCatalog._(
        {
          payment: {'en': WebhookStrings.value('payment')},
          'net.festapp.order.created.v1': {
            'en': WebhookStrings.value('orderCreated'),
          },
        },
        supported?.whereType<String>().toList(),
        {if (supported == null || supported.contains(payment)) payment},
      );
    }
    final definitions = <String, Map>{};
    final defaults = <String>{};
    for (final item in catalog.whereType<Map>()) {
      final id = item['id'];
      if (id is! String || id.isEmpty || definitions.containsKey(id)) continue;
      definitions[id] = item['labels'] as Map? ?? {};
      if (item['defaultSelected'] == true && supported?.contains(id) == true) {
        defaults.add(id);
      }
    }
    return WebhookCatalog._(
      definitions,
      definitions.keys.where((id) => supported?.contains(id) == true).toList(),
      defaults,
    );
  }

  String label(String id, String language) {
    final labels = _definitions[id];
    for (final value in [labels?[language], labels?['en']]) {
      if (value is String && value.trim().isNotEmpty) return value;
    }
    return id;
  }
}
