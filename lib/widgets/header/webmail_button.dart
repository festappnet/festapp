import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/services/webmail_browser.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class WebmailButton extends StatefulWidget {
  const WebmailButton({
    super.key,
    required this.organization,
    required this.color,
  });

  final int organization;
  final Color color;

  @override
  State<WebmailButton> createState() => _WebmailButtonState();
}

class _WebmailButtonState extends State<WebmailButton>
    with WidgetsBindingObserver {
  final _auth = Supabase.instance.client.auth;
  late final StreamSubscription<AuthState> _subscription;
  int _revision = 0;
  String? _allowedUser;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    if (userId == null) return;
    final revision = ++_revision;
    var allowed = false;
    try {
      allowed = await DbOrganizations.hasWebmailMailbox(widget.organization);
    } catch (_) {
      // A missing feature, expired session or failed lookup hides the link.
    }
    if (mounted && revision == _revision && _auth.currentUser?.id == userId) {
      setState(() => _allowedUser = allowed ? userId : null);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final userId = _allowedUser;
    if (userId == null || userId != _auth.currentUser?.id) {
      return const SizedBox.shrink();
    }
    final copy =
        organizationWebmailCopy[context.locale.languageCode] ??
        organizationWebmailCopy['cs']!;
    return IconButton(
      tooltip: copy['title'],
      icon: Icon(Icons.mail_outline, color: widget.color),
      onPressed: () => openWebmail(widget.organization, userId: userId),
    );
  }
}
