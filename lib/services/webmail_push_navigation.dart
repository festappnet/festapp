import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/components/organization/views/mobile_webmail_page.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/services/notification_navigation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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

  static void open(WebmailPushDestination destination) {
    if (!AppConfig.webmailEnabled ||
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
