import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:fstapp/components/organization/views/mobile_webmail_page.dart';

import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/services/connectivity_service.dart';
import 'package:fstapp/services/offline_mail.dart';
import 'package:fstapp/services/webmail_browser.dart';
import 'package:fstapp/services/webmail_color_mode.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class WebmailMenuEntry extends StatefulWidget {
  const WebmailMenuEntry({
    super.key,
    required this.organization,
    required this.userId,
  });

  static bool get isSupported => kIsWeb || mobilePlatform != null;

  static String? get mobilePlatform => kIsWeb
      ? null
      : switch (defaultTargetPlatform) {
          TargetPlatform.iOS => 'ios',
          TargetPlatform.android => 'android',
          _ => null,
        };

  final int organization;
  final String userId;

  @override
  State<WebmailMenuEntry> createState() => _WebmailMenuEntryState();
}

class _WebmailMenuEntryState extends State<WebmailMenuEntry>
    with WidgetsBindingObserver {
  final _auth = Supabase.instance.client.auth;
  late final StreamSubscription<AuthState> _subscription;
  int _revision = 0;
  String? _allowedUser;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ConnectivityService.isOfflineNotifier.addListener(_check);
    // Supabase replays the latest session on subscription.
    _subscription = _auth.onAuthStateChange.listen(
      (_) => _check(),
      onError: (Object _) => _hide(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  void _hide() {
    _revision++;
    if (mounted && _allowedUser != null) setState(() => _allowedUser = null);
  }

  Future<void> _check() async {
    final userId = _auth.currentSession?.user.id;
    if (userId != _allowedUser) _hide();
    if (userId != widget.userId ||
        widget.organization !=
            AppConfig.backendActivationCanonicalOrganizationId) {
      return;
    }
    final revision = ++_revision;
    var allowed = false;
    final platform = WebmailMenuEntry.mobilePlatform;
    final mail = platform == null
        ? null
        : OfflineMail(widget.organization, widget.userId, platform);
    try {
      allowed = mail == null
          ? await DbOrganizations.hasWebmailMailbox(widget.organization)
          : await mail.refresh();
    } catch (_) {
      try {
        allowed = mail != null && await mail.hasLocalAccess();
      } catch (_) {
        // Unavailable storage cannot establish an offline grant.
      }
    }
    if (mounted && revision == _revision && _auth.currentUser?.id == userId) {
      setState(() => _allowedUser = allowed ? userId : null);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ConnectivityService.isOfflineNotifier.removeListener(_check);
    _subscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final userId = _allowedUser;
    if (userId != widget.userId ||
        userId != _auth.currentUser?.id ||
        widget.organization != AppConfig.organization) {
      return const SizedBox.shrink();
    }
    final copy =
        organizationWebmailCopy[context.locale.languageCode] ??
        organizationWebmailCopy['cs']!;
    return ListTile(
      leading: Icon(Icons.mail_outline, color: Theme.of(context).primaryColor),
      title: Text(copy['title']!),
      onTap: () {
        if (_auth.currentUser?.id != widget.userId ||
            widget.organization != AppConfig.organization) {
          return;
        }
        final navigator = Navigator.of(context, rootNavigator: true);
        final platform = WebmailMenuEntry.mobilePlatform;
        if (platform == null) {
          openWebmail(
            widget.organization,
            userId: widget.userId,
            colorMode: webmailColorMode(context),
          );
        }
        Navigator.pop(context);
        if (platform != null) {
          final organization = widget.organization;
          final userId = widget.userId;
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => MobileWebmailPage(
                organization: organization,
                platform: platform,
                userId: userId,
                copy: copy,
              ),
            ),
          );
        }
      },
    );
  }
}
