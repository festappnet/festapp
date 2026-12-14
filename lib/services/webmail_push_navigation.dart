import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/components/organization/views/mobile_webmail_page.dart';
import 'package:fstapp/router_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class WebmailPushDestination {
  const WebmailPushDestination(
    this.organization,
    this.recipient,
    this.mailbox,
    this.message, {
    required this.reply,
  });

  final int organization;
  final String recipient;
  final String mailbox;
  final String message;
  final bool reply;

  static final _id = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

  static WebmailPushDestination? parse(
    Map<String, dynamic> data, {
    String? actionId,
  }) {
    final organization = data['organization'];
    final recipient = data['recipient'];
    final mailbox = data['mailbox'];
    final message = data['message'];
    if (data['kind'] != 'webmail_incoming' ||
        organization is! int ||
        organization <= 0 ||
        recipient is! String ||
        !_id.hasMatch(recipient) ||
        mailbox is! String ||
        !_id.hasMatch(mailbox) ||
        message is! String ||
        !_id.hasMatch(message)) {
      return null;
    }
    return WebmailPushDestination(
      organization,
      recipient,
      mailbox,
      message,
      reply: actionId == 'webmail_reply',
    );
  }
}

class WebmailPushNavigation {
  static ({WebmailPushDestination destination, DateTime expires})? _pending;
  static bool _attached = false;
  static StreamSubscription<AuthState>? _auth;

  static void attach() {
    if (kIsWeb ||
        !AppConfig.webmailEnabled ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.android)) {
      return;
    }
    _attached = true;
    _auth ??= Supabase.instance.client.auth.onAuthStateChange.listen((_) {
      unawaited(_open());
    });
    unawaited(_open());
  }

  static void detach() {
    _attached = false;
    unawaited(_auth?.cancel());
    _auth = null;
    _pending = null;
  }

  static void capture(Map<String, dynamic> data, {String? actionId}) {
    final destination = WebmailPushDestination.parse(data, actionId: actionId);
    if (destination == null ||
        !AppConfig.webmailEnabled ||
        destination.organization !=
            AppConfig.backendActivationCanonicalOrganizationId) {
      return;
    }
    _pending = (
      destination: destination,
      expires: DateTime.now().add(const Duration(minutes: 2)),
    );
    unawaited(_open());
  }

  static Future<void> _open() async {
    final pending = _pending;
    if (pending == null || !_attached) return;
    if (DateTime.now().isAfter(pending.expires)) {
      _pending = null;
      return;
    }
    final auth = Supabase.instance.client.auth;
    final userId = auth.currentSession?.user.id;
    if (userId == null) return;
    if (userId != pending.destination.recipient) {
      _pending = null;
      return;
    }
    final navigator = RouterService.router.navigatorKey.currentState;
    if (navigator == null) return;
    final platform = switch (defaultTargetPlatform) {
      TargetPlatform.iOS => 'ios',
      TargetPlatform.android => 'android',
      _ => null,
    };
    _pending = null;
    if (platform == null ||
        kIsWeb ||
        !await RetainedDraftGuard.instance.confirmPath(
          RouterService.router,
          Uri(path: '/mail'),
        ) ||
        !navigator.mounted ||
        auth.currentSession?.user.id != userId) {
      return;
    }

    final destination = pending.destination;
    final copy =
        organizationWebmailCopy[navigator.context.locale.languageCode] ??
        organizationWebmailCopy['cs']!;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/mail'),
          builder: (_) => MobileWebmailPage(
            organization: destination.organization,
            platform: platform,
            userId: userId,
            copy: copy,
            mailboxId: destination.mailbox,
            messageId: destination.message,
            reply: destination.reply,
          ),
        ),
      ),
    );
  }
}
