import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/services/connectivity_service.dart';
import 'package:fstapp/services/webmail_push_navigation.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class WebmailPushDismissal {
  static const _channel = MethodChannel('festapp/webmail-notifications');
  static AppLifecycleListener? _lifecycle;
  static StreamSubscription<AuthState>? _auth;
  static bool _pending = false;
  static bool _running = false;

  static void attach() {
    if (_lifecycle != null ||
        kIsWeb ||
        !AppConfig.webmailEnabled ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.android)) {
      return;
    }
    _lifecycle = AppLifecycleListener(onResume: _schedule);
    _auth = Supabase.instance.client.auth.onAuthStateChange.listen((_) {
      _schedule();
    });
    ConnectivityService.isOfflineNotifier.addListener(_schedule);
    _schedule();
  }

  static void detach() {
    _lifecycle?.dispose();
    _lifecycle = null;
    unawaited(_auth?.cancel());
    _auth = null;
    ConnectivityService.isOfflineNotifier.removeListener(_schedule);
    _pending = false;
  }

  static bool get _canRun =>
      _lifecycle != null &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      !ConnectivityService.isOfflineNotifier.value;

  static void _schedule() {
    if (!_canRun) return;
    _pending = true;
    if (!_running) unawaited(_drain());
  }

  static Future<void> _drain() async {
    _running = true;
    try {
      while (_pending && _canRun) {
        _pending = false;
        try {
          await _reconcile();
        } on Exception {
          // Offline, older servers and unavailable native APIs leave the tray
          // untouched. The next resume, session change or reconnect can retry.
        }
      }
    } finally {
      _running = false;
    }
  }

  static Future<void> _reconcile() async {
    final client = Supabase.instance.client;
    final session = client.auth.currentSession;
    final sessionId = webmailSessionId(session);
    if (session == null || sessionId == null) return;
    bool sameSession() =>
        _canRun && webmailSessionId(client.auth.currentSession) == sessionId;

    final organization = AppConfig.backendActivationCanonicalOrganizationId;
    final devices = await _channel.invokeListMethod<Object?>('delivered');
    if (!sameSession() || devices == null) return;
    await reconcile(
      delivered: devices,
      organization: organization,
      recipient: session.user.id,
      isCurrent: sameSession,
      readItems: (items) => client
          .rpc<Object?>(
            'webmail',
            params: {
              'p_action': 'read_push_items',
              'p_data': {'organization': organization, 'items': items},
            },
          )
          .timeout(const Duration(seconds: 10)),
      dismiss: (items) => _channel.invokeMethod<void>('dismiss', items),
    );
  }

  @visibleForTesting
  static Future<void> reconcile({
    required List<Object?> delivered,
    required int organization,
    required String recipient,
    required bool Function() isCurrent,
    required Future<Object?> Function(List<Map<String, String>>) readItems,
    required Future<void> Function(List<Map<String, Object>>) dismiss,
  }) async {
    final notifications = <(String, String), List<Map<String, Object>>>{};
    for (final entry in delivered.whereType<Map>()) {
      final identifier = entry['identifier'];
      final target = WebmailPushDestination.parse({
        'kind': entry['kind'],
        'organization': entry['organization'],
        'recipient': entry['recipient'],
        'mailbox': entry['mailbox'],
        'message': entry['message'],
      });
      if (identifier is! String ||
          identifier.isEmpty ||
          target == null ||
          target.organization != organization ||
          target.recipient != recipient) {
        continue;
      }
      (notifications[(target.mailbox, target.message)] ??= []).add({
        'identifier': identifier,
        'kind': 'webmail_incoming',
        'organization': organization,
        'recipient': recipient,
        'mailbox': target.mailbox,
        'message': target.message,
      });
    }
    final keys = notifications.keys.toList(growable: false);
    for (var start = 0; start < keys.length && isCurrent(); start += 64) {
      final requested = keys.skip(start).take(64).toSet();
      final result = await readItems([
        for (final (mailbox, message) in requested)
          {'mailbox': mailbox, 'message': message},
      ]);
      if (!isCurrent() || result is! List) return;
      final read = <(String, String)>{};
      for (final entry in result.whereType<Map>()) {
        final mailbox = entry['mailbox'];
        final message = entry['message'];
        if (mailbox is String &&
            message is String &&
            requested.contains((mailbox, message))) {
          read.add((mailbox, message));
        }
      }
      if (read.isNotEmpty) {
        await dismiss([for (final key in read) ...notifications[key]!]);
      }
    }
  }
}
